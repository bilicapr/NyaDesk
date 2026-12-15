use std::sync::atomic::{AtomicU8, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use nyadesk_core::capture::{CaptureTarget, DesktopCapture};
use nyadesk_core::encode::h264::{AccessUnit, H264Encoder, MAX_HEIGHT, MAX_WIDTH};
use nyadesk_core::frame::{Frame, FrameData};
use serde_json::{Value, json};
use tokio::sync::{mpsc, watch};

use crate::CaptureOptions;
use crate::media::{Packet, Queue};

// On reliable QUIC transport we do not force frequent IDR storms; 60s refresh
// plus immediate on-demand recovery IDRs keeps bitrate smooth and FPS high.
const IDR_INTERVAL: Duration = Duration::from_secs(60);

const IDLE_STREAK_THRESHOLD: u32 = 20;
const IDLE_DXGI_TIMEOUT: Duration = Duration::from_millis(50);
const BLACK_FRAME_GRACE: Duration = Duration::from_millis(1500);
const ABR_MIN_BITRATE_BPS: u32 = 400_000;
const ABR_COOLDOWN: Duration = Duration::from_secs(3);
/// Consecutive 1 s samples reporting congestion before ABR steps down. A single
/// sample used to trigger a ×0.75 step, which the next clean second immediately
/// fought with a ×1.15 step (the 4064→3048→3505 log sawtooth).
const ABR_DOWN_STREAK: u32 = 2;
/// After a step-down, recovery is parked this long so ABR cannot bounce back
/// on the first clean second.
const ABR_UP_HOLD: Duration = Duration::from_secs(10);
/// Ceiling ABR may target while a session rides the Cloudflare relay. The relay
/// measured a ~2.2 Mbit/s forwarding ceiling; asking for 8 Mbit/s there only
/// builds a multi-second sender queue (1807 ms of queued RTT on a 187 ms link).
const RELAY_ABR_CEILING_BPS: u32 = 2_500_000;

/// Network congestion telemetry sent by `nyadesk-net` via `session.net_feedback`.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct NetFeedback {
    pub rtt_ms: f64,
    pub write_ms: f64,
    pub video_queue_len: u64,
    /// Cumulative dropped count on the wire; converted to per-interval delta
    /// before feeding [`AbrController::evaluate`].
    pub dropped: u64,
    pub congested: bool,
    /// The session runs over the Cloudflare relay rather than a punched path.
    /// A relayed session has a structural latency floor and a throughput
    /// ceiling the encoder cannot lift, so its queue delay must not be read as
    /// congestion (see [`relay_rtt_congested_ms`]).
    pub relayed: bool,
    pub seq: u64,
}

/// Queue delay that counts as congestion for a relayed path. A relayed session
/// measured 1.8 s of queued RTT while still delivering every frame the relay
/// ceiling allowed, so the 250 ms LAN threshold marked it congested forever and
/// ABR stepped down on every sample.
fn relay_rtt_congested_ms(relayed: bool) -> f64 {
    if relayed { 3000.0 } else { 250.0 }
}

fn compute_net_feedback_sample(
    latest: NetFeedback,
    last_seq: &mut u64,
    last_dropped: &mut u64,
) -> NetFeedback {
    if latest.seq != *last_seq {
        *last_seq = latest.seq;
        let dropped_delta = if latest.dropped >= *last_dropped {
            latest.dropped - *last_dropped
        } else {
            latest.dropped
        };
        *last_dropped = latest.dropped;
        NetFeedback {
            dropped: dropped_delta,
            ..latest
        }
    } else {
        // No new telemetry sample: there is no new congestion evidence, but
        // the session's transport did not change either. Dropping the relayed
        // flag here made the ABR treat an idle relayed session as a direct
        // one, step up by x1.15 every clean second and walk straight past
        // the relay ceiling. Keep the transport flag so an idle sample can
        // never lift a relayed target above RELAY_ABR_CEILING_BPS.
        NetFeedback {
            relayed: latest.relayed,
            ..Default::default()
        }
    }
}

struct AbrController {
    user_max_bitrate_bps: u32,
    current_bitrate_bps: u32,
    clean_secs: u32,
    last_change: Instant,
    /// Consecutive 1 s samples reporting local or network congestion; a
    /// non-congested sample clears it.
    congested_streak: u32,
    /// When the last step-down happened; step-ups wait out [`ABR_UP_HOLD`].
    last_down: Option<Instant>,
}

impl AbrController {
    fn new(user_max_bitrate_bps: u32, now: Instant) -> Self {
        Self {
            user_max_bitrate_bps,
            current_bitrate_bps: user_max_bitrate_bps,
            clean_secs: 0,
            last_change: now,
            congested_streak: 0,
            last_down: None,
        }
    }

    fn reset(&mut self, user_max_bitrate_bps: u32, now: Instant) {
        self.user_max_bitrate_bps = user_max_bitrate_bps;
        self.current_bitrate_bps = user_max_bitrate_bps;
        self.clean_secs = 0;
        self.last_change = now;
        self.congested_streak = 0;
        self.last_down = None;
    }

    #[allow(clippy::too_many_arguments)]
    fn evaluate(
        &mut self,
        now: Instant,
        q_wait_ms: u64,
        q_wait_timeouts: u64,
        total_q_drops: u64,
        tx_kbps: f64,
        enc_ok: u64,
        net: NetFeedback,
    ) -> Option<u32> {
        let local_congested = q_wait_ms > 150 || q_wait_timeouts > 0 || total_q_drops > 0;
        // The usable target differs by path: a relayed session cannot exceed the
        // relay's forwarding ceiling no matter what the user asked for, so ABR
        // must clamp to that ceiling instead of stepping back up into it.
        let ceiling_bps = if net.relayed {
            self.user_max_bitrate_bps.min(RELAY_ABR_CEILING_BPS)
        } else {
            self.user_max_bitrate_bps
        };
        // The session starts at the user's bitrate and only learns it is relayed
        // from the first feedback sample, so pull a too-high target straight down
        // to the ceiling once instead of waiting for congestion to walk it there.
        if self.current_bitrate_bps > ceiling_bps {
            self.current_bitrate_bps = ceiling_bps;
            self.clean_secs = 0;
            self.last_change = now;
            self.congested_streak = 0;
            return Some(ceiling_bps);
        }
        // On a relayed path the dropped counter and the queue length are the
        // relay's throughput ceiling showing up, not demand exceeding capacity:
        // feeding them back made every step-down free room for a step-up, which
        // is the 8000→1200→2131→819 sawtooth. Only real backlog evidence —
        // queue delay and write blocking — may step the target down there.
        let net_congested = if net.relayed {
            net.congested
                || net.video_queue_len >= 3
                || net.write_ms >= 80.0
                || net.rtt_ms >= relay_rtt_congested_ms(true)
        } else {
            net.congested
                || net.dropped > 0
                || net.video_queue_len >= 3
                || net.write_ms >= 80.0
                || net.rtt_ms >= relay_rtt_congested_ms(false)
        };
        if local_congested || net_congested {
            self.clean_secs = 0;
            self.congested_streak = self.congested_streak.saturating_add(1);
            // Require sustained congestion: one 1 s sample is too noisy to
            // justify a ×0.75 cut, and a transient spike would otherwise keep
            // restarting the down/up oscillation.
            if self.congested_streak < ABR_DOWN_STREAK {
                return None;
            }
            if now.saturating_duration_since(self.last_change) < ABR_COOLDOWN {
                return None;
            }
            let floor_bps = ABR_MIN_BITRATE_BPS.min(ceiling_bps);
            let stepped = ((u64::from(self.current_bitrate_bps) * 3) / 4) as u32;
            let next = if tx_kbps < 400.0 {
                stepped.clamp(floor_bps, ceiling_bps)
            } else {
                let observed_bps = (tx_kbps * 850.0).clamp(0.0, u32::MAX as f64) as u32;
                observed_bps.min(stepped).clamp(floor_bps, ceiling_bps)
            };
            if next.saturating_add(self.current_bitrate_bps / 12) < self.current_bitrate_bps {
                self.current_bitrate_bps = next;
                self.last_change = now;
                self.last_down = Some(now);
                self.congested_streak = 0;
                return Some(next);
            }
            return None;
        }

        // Only a non-congested sample breaks the streak.
        self.congested_streak = 0;

        // Allow bitrate recovery both during active motion (3 clean seconds) and
        // on mostly-static desktops (6 clean seconds) so ABR never gets stuck low.
        let clean = q_wait_ms == 0 && q_wait_timeouts == 0 && total_q_drops == 0;
        if clean {
            if now.saturating_duration_since(self.last_change) < ABR_COOLDOWN {
                return None;
            }
            if self.current_bitrate_bps < ceiling_bps {
                // Do not step back up while the step-down is still fresh.
                if self
                    .last_down
                    .is_some_and(|at| now.saturating_duration_since(at) < ABR_UP_HOLD)
                {
                    return None;
                }
                // If the wire still carries far more than the current target,
                // the encoder has not followed the last step (AMF/MF only pick
                // up a new bitrate on their next context rebuild). Never raise
                // the target from that stale observation.
                if tx_kbps * 1000.0 > f64::from(self.current_bitrate_bps) * 1.5 {
                    return None;
                }
                self.clean_secs += 1;
                let required_clean = if enc_ok >= 10 { 3 } else { 6 };
                if self.clean_secs >= required_clean {
                    let mut next = ((u64::from(self.current_bitrate_bps) * 115) / 100)
                        .min(u64::from(ceiling_bps))
                        as u32;
                    if next == self.current_bitrate_bps {
                        next = ceiling_bps;
                    }
                    self.current_bitrate_bps = next;
                    self.clean_secs = 0;
                    self.last_change = now;
                    return Some(next);
                }
            }
        } else if q_wait_ms > 0 {
            self.clean_secs = 0;
        }
        None
    }
}

/// RAII guard raising Windows multimedia timer resolution to 1ms so
/// `std::thread::sleep` paces frames accurately instead of 15.6ms tick jitter.
#[cfg(windows)]
struct HighResTimerGuard(bool);

#[cfg(windows)]
impl HighResTimerGuard {
    fn enable_1ms() -> Self {
        #[link(name = "winmm")]
        unsafe extern "system" {
            fn timeBeginPeriod(uPeriod: u32) -> u32;
        }
        Self(unsafe { timeBeginPeriod(1) } == 0)
    }
}

#[cfg(windows)]
impl Drop for HighResTimerGuard {
    fn drop(&mut self) {
        if self.0 {
            #[link(name = "winmm")]
            unsafe extern "system" {
                fn timeEndPeriod(uPeriod: u32) -> u32;
            }
            let _ = unsafe { timeEndPeriod(1) };
        }
    }
}

pub struct Clock {
    start: Instant,
    seq: AtomicU64,
}

impl Default for Clock {
    fn default() -> Self {
        Self {
            start: Instant::now(),
            seq: AtomicU64::new(0),
        }
    }
}

impl Clock {
    fn stamp_pts(&self, frame: &mut Frame) {
        frame.pts_us = self.start.elapsed().as_micros() as u64;
    }

    fn next_seq(&self) -> u64 {
        self.seq.fetch_add(1, Ordering::Relaxed)
    }
}

const TARGET_D3D11: u8 = 0;
const TARGET_CPU_NV12: u8 = 1;
const TARGET_CPU_I420: u8 = 2;

fn decode_target(val: u8) -> CaptureTarget {
    match val {
        TARGET_CPU_NV12 => CaptureTarget::CpuNv12,
        TARGET_CPU_I420 => CaptureTarget::CpuI420,
        _ => CaptureTarget::D3d11Nv12,
    }
}

/// Latest-frame 1-slot mailbox decoupling Capture and Encode threads so
/// acquisition and GPU/CPU encoding overlap without queuing stale frames.
struct FrameMailbox {
    state: Mutex<MailboxState>,
    frame_ready: Condvar,
    target_mode: AtomicU8,
    cap_ok: AtomicU64,
    cap_timeout: AtomicU64,
    cap_us_sum: AtomicU64,
    cap_us_max: AtomicU64,
    cap_overwritten: AtomicU64,
}

struct MailboxState {
    latest: Option<Frame>,
    recycled: Option<Frame>,
    stopped: bool,
    fatal_error: Option<String>,
    desktop_blocked: bool,
}

impl FrameMailbox {
    fn new() -> Self {
        Self {
            state: Mutex::new(MailboxState {
                latest: None,
                recycled: None,
                stopped: false,
                fatal_error: None,
                desktop_blocked: false,
            }),
            frame_ready: Condvar::new(),
            target_mode: AtomicU8::new(TARGET_D3D11),
            cap_ok: AtomicU64::new(0),
            cap_timeout: AtomicU64::new(0),
            cap_us_sum: AtomicU64::new(0),
            cap_us_max: AtomicU64::new(0),
            cap_overwritten: AtomicU64::new(0),
        }
    }

    fn push_frame(&self, frame: Frame, cap_us: u64) -> Option<Frame> {
        self.cap_ok.fetch_add(1, Ordering::Relaxed);
        self.cap_us_sum.fetch_add(cap_us, Ordering::Relaxed);
        self.cap_us_max.fetch_max(cap_us, Ordering::Relaxed);
        let mut st = self.state.lock().unwrap();
        st.desktop_blocked = false;
        let superseded = st.latest.replace(frame);
        if superseded.is_some() {
            self.cap_overwritten.fetch_add(1, Ordering::Relaxed);
        }
        let recycled = superseded.or_else(|| st.recycled.take());
        self.frame_ready.notify_one();
        recycled
    }

    fn take_recycled(&self) -> Option<Frame> {
        self.state.lock().unwrap().recycled.take()
    }

    fn return_frame(&self, frame: Frame) {
        if !matches!(frame.data, FrameData::D3d11Nv12 { .. }) {
            let mut st = self.state.lock().unwrap();
            st.recycled = Some(frame);
        }
    }

    fn set_desktop_blocked(&self, blocked: bool) {
        self.state.lock().unwrap().desktop_blocked = blocked;
    }

    fn set_fatal(&self, msg: String) {
        let mut st = self.state.lock().unwrap();
        st.fatal_error = Some(msg);
        st.stopped = true;
        self.frame_ready.notify_all();
    }

    fn stop(&self) {
        let mut st = self.state.lock().unwrap();
        st.stopped = true;
        self.frame_ready.notify_all();
    }

    fn wait_take_frame(&self, wait: Duration) -> std::result::Result<Option<Frame>, String> {
        let mut st = self.state.lock().unwrap();
        if let Some(frame) = st.latest.take() {
            return Ok(Some(frame));
        }
        if let Some(err) = st.fatal_error.take() {
            return Err(err);
        }
        if st.stopped {
            return Ok(None);
        }
        let (guard, _) = self
            .frame_ready
            .wait_timeout_while(st, wait, |s| s.latest.is_none() && !s.stopped)
            .unwrap();
        st = guard;
        if let Some(frame) = st.latest.take() {
            return Ok(Some(frame));
        }
        if let Some(err) = st.fatal_error.take() {
            return Err(err);
        }
        Ok(None)
    }
}

fn capture_frame(
    capture: &mut DesktopCapture,
    timeout: Duration,
    opts: CaptureOptions,
    target: CaptureTarget,
) -> Result<Option<Frame>, nyadesk_core::capture::CaptureError> {
    if opts.fixed_canvas {
        capture.next_canvas_frame(timeout, opts.max_width, opts.max_height, target)
    } else {
        capture.next_capture_frame(timeout, opts.max_width, opts.max_height, target)
    }
}

fn spawn_capture_thread(
    id: u64,
    initial_options: CaptureOptions,
    mut live_options: watch::Receiver<CaptureOptions>,
    queue: Arc<Queue>,
    mailbox: Arc<FrameMailbox>,
    clock: Arc<Clock>,
    stats_tx: Option<mpsc::Sender<Value>>,
) -> std::thread::JoinHandle<()> {
    std::thread::Builder::new()
        .name(format!("nyadesk-cap-{id}"))
        .spawn(move || {
            let mut opts = initial_options;
            let mut period = Duration::from_nanos(1_000_000_000 / u64::from(opts.fps.max(1)));
            let mut capture: Option<DesktopCapture> = None;
            let mut accepted_first = false;
            let mut black_since: Option<Instant> = None;
            let mut idle_streak: u32 = 0;
            let mut fatal_errors: u32 = 0;
            let mut blocked_logged = false;
            let mut next_tick = Instant::now();

            while !queue.is_closed() {
                if live_options.has_changed().unwrap_or(false) {
                    let next = *live_options.borrow_and_update();
                    if next.screen != opts.screen {
                        capture = None;
                        accepted_first = false;
                        black_since = None;
                    }
                    opts = next;
                    period = Duration::from_nanos(1_000_000_000 / u64::from(opts.fps.max(1)));
                    idle_streak = 0;
                    next_tick = Instant::now();
                }

                if let Some(cap) = &mut capture {
                    if let Some(old) = mailbox.take_recycled() {
                        cap.recycle_frame(old);
                    }
                }

                if capture.is_none() {
                    match DesktopCapture::new_for_screen(opts.screen) {
                        Ok(c) => {
                            capture = Some(c);
                            fatal_errors = 0;
                        }
                        Err(error) if error.is_transient_desktop_blocked() => {
                            mailbox.set_desktop_blocked(true);
                            if !blocked_logged {
                                tracing::warn!(
                                    session_id = id,
                                    %error,
                                    "desktop temporarily unavailable (UAC/lock screen); waiting to recover"
                                );
                                blocked_logged = true;
                                if let Some(tx) = &stats_tx {
                                    let _ = tx.try_send(json!({
                                        "session_id": id.to_string(),
                                        "action": "desktop_state",
                                        "blocked": true,
                                        "reason": error.to_string(),
                                    }));
                                }
                            }
                            std::thread::sleep(Duration::from_millis(250));
                            next_tick = Instant::now();
                            continue;
                        }
                        Err(error) => {
                            fatal_errors += 1;
                            if fatal_errors == 1 || fatal_errors % 12 == 0 {
                                tracing::warn!(
                                    session_id = id,
                                    %error,
                                    fatal_errors,
                                    "reopening desktop capture"
                                );
                            }
                            if fatal_errors >= 60 {
                                mailbox.set_fatal(format!("desktop capture did not recover: {error}"));
                                return;
                            }
                            std::thread::sleep(Duration::from_millis(200));
                            next_tick = Instant::now();
                            continue;
                        }
                    }
                }

                let grab_timeout = if idle_streak >= IDLE_STREAK_THRESHOLD {
                    IDLE_DXGI_TIMEOUT
                } else {
                    period
                };
                let target = decode_target(mailbox.target_mode.load(Ordering::Relaxed));
                let cap_start = Instant::now();
                let grabbed = capture_frame(capture.as_mut().unwrap(), grab_timeout, opts, target);
                match grabbed {
                    Ok(Some(mut frame)) => {
                        let cap_us = cap_start.elapsed().as_micros() as u64;
                        fatal_errors = 0;
                        idle_streak = 0;
                        if !accepted_first {
                            if !frame_is_visible(&frame) {
                                let started = *black_since.get_or_insert_with(Instant::now);
                                if started.elapsed() < BLACK_FRAME_GRACE {
                                    tracing::debug!("skipping all-black initial DXGI frame");
                                    if let Some(cap) = &mut capture {
                                        cap.recycle_frame(frame);
                                    }
                                    continue;
                                }
                                tracing::info!(
                                    session_id = id,
                                    "accepting dark initial desktop frame after grace timeout"
                                );
                            }
                            accepted_first = true;
                        }
                        clock.stamp_pts(&mut frame);
                        if let Some(recycled) = mailbox.push_frame(frame, cap_us) {
                            if let Some(cap) = &mut capture {
                                cap.recycle_frame(recycled);
                            }
                        }
                        // Only report recovery once a real frame has been delivered:
                        // reopening the pipeline can succeed while the desktop is
                        // still blocked (e.g. a 0x0 texture while the monitor sleeps),
                        // and announcing recovery on open alone would flap the
                        // desktop_state event twice per retry.
                        if blocked_logged {
                            tracing::info!(session_id = id, "desktop capture recovered");
                            blocked_logged = false;
                            mailbox.set_desktop_blocked(false);
                            if let Some(tx) = &stats_tx {
                                let _ = tx.try_send(json!({
                                    "session_id": id.to_string(),
                                    "action": "desktop_state",
                                    "blocked": false,
                                }));
                            }
                        }
                    }
                    Ok(None) => {
                        idle_streak = idle_streak.saturating_add(1);
                        mailbox.cap_timeout.fetch_add(1, Ordering::Relaxed);
                    }
                    Err(error) if error.is_transient_desktop_blocked() => {
                        // Drop only capture pipeline (keep encoder alive across UAC/lock!).
                        capture = None;
                        idle_streak = 0;
                        mailbox.set_desktop_blocked(true);
                        if !blocked_logged {
                            tracing::warn!(
                                session_id = id,
                                %error,
                                "desktop capture blocked (UAC/lock screen); keeping session alive"
                            );
                            blocked_logged = true;
                            if let Some(tx) = &stats_tx {
                                let _ = tx.try_send(json!({
                                    "session_id": id.to_string(),
                                    "action": "desktop_state",
                                    "blocked": true,
                                    "reason": error.to_string(),
                                }));
                            }
                        }
                        std::thread::sleep(Duration::from_millis(200));
                        next_tick = Instant::now();
                        continue;
                    }
                    Err(error) => {
                        capture = None;
                        idle_streak = 0;
                        fatal_errors += 1;
                        if fatal_errors == 1 || fatal_errors % 12 == 0 {
                            tracing::warn!(
                                session_id = id,
                                %error,
                                fatal_errors,
                                "desktop capture failed; retrying"
                            );
                        }
                        if fatal_errors >= 60 {
                            mailbox.set_fatal(format!("desktop capture failed: {error}"));
                            return;
                        }
                        let delay = if fatal_errors <= 10 { 50 } else { 200 };
                        std::thread::sleep(Duration::from_millis(delay));
                        next_tick = Instant::now();
                        continue;
                    }
                }

                // Absolute-deadline frame pacing eliminates cumulative sleep drift.
                next_tick += period;
                let now = Instant::now();
                if next_tick > now {
                    std::thread::sleep(next_tick - now);
                } else if now.saturating_duration_since(next_tick) > period {
                    next_tick = now;
                }
            }
            mailbox.stop();
        })
        .expect("spawn desktop capture thread")
}

pub fn stream(
    id: u64,
    options: CaptureOptions,
    mut live_options: watch::Receiver<CaptureOptions>,
    mut net_feedback_rx: watch::Receiver<NetFeedback>,
    queue: Arc<Queue>,
    clock: Arc<Clock>,
    stats_tx: Option<mpsc::Sender<Value>>,
) -> Result<()> {
    #[cfg(windows)]
    let _timer_guard = HighResTimerGuard::enable_1ms();

    let mailbox = Arc::new(FrameMailbox::new());
    let cap_thread = spawn_capture_thread(
        id,
        options,
        live_options.clone(),
        queue.clone(),
        mailbox.clone(),
        clock.clone(),
        stats_tx.clone(),
    );

    let result = run_encode_loop(
        id,
        options,
        &mut live_options,
        &mut net_feedback_rx,
        &queue,
        &mailbox,
        &clock,
        &stats_tx,
    );

    queue.close();
    mailbox.stop();
    let _ = cap_thread.join();
    result
}

#[allow(clippy::too_many_arguments)]
fn run_encode_loop(
    id: u64,
    options: CaptureOptions,
    live_options: &mut watch::Receiver<CaptureOptions>,
    net_feedback_rx: &mut watch::Receiver<NetFeedback>,
    queue: &Arc<Queue>,
    mailbox: &Arc<FrameMailbox>,
    clock: &Arc<Clock>,
    stats_tx: &Option<mpsc::Sender<Value>>,
) -> Result<()> {
    let mut enc_state = EncoderState::new(options);
    let mut abr = AbrController::new(options.bitrate_bps, Instant::now());
    let mut last_idr: Option<Instant> = None;
    let mut last_frame: Option<Frame> = None;
    let mut latest_net = NetFeedback::default();
    let mut last_net_seq = 0u64;
    let mut last_net_dropped = 0u64;

    // 1-second telemetry counters
    let mut perf_tick = Instant::now();
    let mut enc_ok: u64 = 0;
    let mut enc_skip: u64 = 0;
    let mut enc_idr: u64 = 0;
    let mut enc_us_sum: u64 = 0;
    let mut enc_us_max: u64 = 0;
    let mut enc_bytes: u64 = 0;
    let mut q_wait_us_sum: u64 = 0;
    let mut q_wait_timeouts: u64 = 0;
    let mut last_seq: u64 = 0;

    while !queue.is_closed() {
        if live_options.has_changed().unwrap_or(false) {
            let next = *live_options.borrow_and_update();
            // Only a real change of the user's bitrate cap restarts ABR. An
            // fps / resolution / codec edit must keep the bitrate ABR has
            // already stepped down to, otherwise every such edit snaps the
            // encoder back to the user's ceiling and re-triggers congestion.
            let bitrate_cap_changed = bitrate_cap_changed(&enc_state.options, &next);
            enc_state.apply_options(next);
            if bitrate_cap_changed {
                abr.reset(next.bitrate_bps, Instant::now());
            }
            queue.request_idr();
        }
        if net_feedback_rx.has_changed().unwrap_or(false) {
            latest_net = *net_feedback_rx.borrow_and_update();
        }

        // Smooth backpressure: if 2 encoded frames are already awaiting IPC/QUIC
        // write, wait briefly instead of dropping P-frames into an IDR storm.
        let wait_start = Instant::now();
        let has_space = queue.wait_for_space(Duration::from_millis(50));
        let wait_us = wait_start.elapsed().as_micros() as u64;
        if wait_us > 100 {
            q_wait_us_sum += wait_us;
        }
        if !has_space {
            q_wait_timeouts += 1;
        }

        if perf_tick.elapsed() >= Duration::from_secs(1) {
            let elapsed_s = perf_tick.elapsed().as_secs_f64().max(0.001);
            let qstats = queue.take_stats();
            let cap_ok = mailbox.cap_ok.swap(0, Ordering::Relaxed);
            let cap_timeout = mailbox.cap_timeout.swap(0, Ordering::Relaxed);
            let cap_us_sum = mailbox.cap_us_sum.swap(0, Ordering::Relaxed);
            let cap_us_max = mailbox.cap_us_max.swap(0, Ordering::Relaxed);
            let cap_overwritten = mailbox.cap_overwritten.swap(0, Ordering::Relaxed);
            let cap_ms_avg = if cap_ok > 0 {
                (cap_us_sum as f64 / cap_ok as f64) / 1000.0
            } else {
                0.0
            };
            let enc_ms_avg = if enc_ok > 0 {
                (enc_us_sum as f64 / enc_ok as f64) / 1000.0
            } else {
                0.0
            };
            let ipc_ms_avg = if qstats.tx_frames > 0 {
                (qstats.ipc_write_us_sum as f64 / qstats.tx_frames as f64) / 1000.0
            } else {
                0.0
            };
            let tx_kbps = (qstats.tx_bytes as f64 * 8.0 / 1000.0) / elapsed_s;
            let (enc_hw, enc_codec) = enc_state
                .encoder
                .as_ref()
                .map(|e| (e.is_hardware(), format!("{:?}/{}", e.codec(), e.backend_name())))
                .unwrap_or((false, "none".to_string()));
            let (w, h) = enc_state.dimensions.unwrap_or((0, 0));
            // Bitrate the backend actually opened at: AMF/MF lag the ABR
            // target until the next context rebuild, so this exposes whether
            // a step has landed yet.
            let applied_kbps = enc_state
                .encoder
                .as_ref()
                .map_or(0, |e| e.applied_bitrate_bps() / 1000);
            let total_q_drops = qstats.drop_full + qstats.drop_age + qstats.drop_need_idr;
            let q_wait_ms = q_wait_us_sum / 1000;
            let net_sample =
                compute_net_feedback_sample(latest_net, &mut last_net_seq, &mut last_net_dropped);
            let now = Instant::now();
            if let Some(next_bps) = abr.evaluate(
                now,
                q_wait_ms,
                q_wait_timeouts,
                total_q_drops,
                tx_kbps,
                enc_ok,
                net_sample,
            ) {
                tracing::info!(
                    session_id = id,
                    abr_kbps = next_bps / 1000,
                    target_kbps = abr.user_max_bitrate_bps / 1000,
                    q_wait_ms,
                    q_wait_timeouts,
                    total_q_drops,
                    net_rtt_ms = net_sample.rtt_ms,
                    net_q = net_sample.video_queue_len,
                    net_congested = net_sample.congested,
                    tx_kbps = format!("{:.0}", tx_kbps),
                    "ABR adjusted encoder bitrate"
                );
                enc_state.reconfigure_abr(next_bps);
            }

            tracing::info!(
                session_id = id,
                cap_fps = format!("{:.1}", cap_ok as f64 / elapsed_s),
                cap_idle = cap_timeout,
                cap_skip = cap_overwritten,
                cap_ms = format!("{:.1}/{:.1}", cap_ms_avg, cap_us_max as f64 / 1000.0),
                enc_fps = format!("{:.1}", enc_ok as f64 / elapsed_s),
                enc_skip,
                enc_idr,
                enc_ms = format!("{:.1}/{:.1}", enc_ms_avg, enc_us_max as f64 / 1000.0),
                enc_hw,
                enc_codec = %enc_codec,
                res = format!("{w}x{h}"),
                abr_kbps = abr.current_bitrate_bps / 1000,
                applied_kbps,
                tx_fps = format!("{:.1}", qstats.tx_frames as f64 / elapsed_s),
                tx_kbps = format!("{:.0}", tx_kbps),
                q_wait_ms,
                q_wait_to = q_wait_timeouts,
                q_drop_full = qstats.drop_full,
                q_drop_age = qstats.drop_age,
                q_drop_idr = qstats.drop_need_idr,
                ipc_ms = format!(
                    "{:.1}/{:.1}",
                    ipc_ms_avg,
                    qstats.ipc_write_us_max as f64 / 1000.0
                ),
                "[HOST-PERF]"
            );

            if let Some(tx) = stats_tx {
                let _ = tx.try_send(json!({
                    "session_id": id.to_string(),
                    "action": "host_stats",
                    "cap_fps": (cap_ok as f64 / elapsed_s * 10.0).round() / 10.0,
                    "cap_idle": cap_timeout,
                    "cap_ms_avg": (cap_ms_avg * 10.0).round() / 10.0,
                    "cap_ms_max": ((cap_us_max as f64 / 1000.0) * 10.0).round() / 10.0,
                    "enc_fps": (enc_ok as f64 / elapsed_s * 10.0).round() / 10.0,
                    "enc_skip": enc_skip,
                    "enc_idr": enc_idr,
                    "enc_ms_avg": (enc_ms_avg * 10.0).round() / 10.0,
                    "enc_ms_max": ((enc_us_max as f64 / 1000.0) * 10.0).round() / 10.0,
                    "enc_bytes": enc_bytes,
                    "enc_hw": enc_hw,
                    "enc_codec": enc_codec,
                    "width": w,
                    "height": h,
                    "target_fps": enc_state.options.fps,
                    "target_kbps": enc_state.options.bitrate_bps / 1000,
                    "abr_kbps": abr.current_bitrate_bps / 1000,
                    "applied_kbps": applied_kbps,
                    "tx_fps": (qstats.tx_frames as f64 / elapsed_s * 10.0).round() / 10.0,
                    "tx_kbps": tx_kbps.round(),
                    "q_wait_ms": q_wait_ms,
                    "q_wait_timeout": q_wait_timeouts,
                    "q_drop": total_q_drops,
                    "q_drop_full": qstats.drop_full,
                    "q_drop_age": qstats.drop_age,
                    "q_drop_idr": qstats.drop_need_idr,
                    "q_pending": qstats.pending_len,
                    "ipc_ms_avg": (ipc_ms_avg * 10.0).round() / 10.0,
                    "ipc_ms_max": ((qstats.ipc_write_us_max as f64 / 1000.0) * 10.0).round() / 10.0,
                    "last_seq": last_seq,
                }));
            }

            perf_tick = Instant::now();
            enc_ok = 0;
            enc_skip = 0;
            enc_idr = 0;
            enc_us_sum = 0;
            enc_us_max = 0;
            enc_bytes = 0;
            q_wait_us_sum = 0;
            q_wait_timeouts = 0;
        }

        if !has_space {
            continue;
        }

        // Wait up to 25ms for a fresh captured frame so periodic/on-demand IDRs
        // and telemetry ticks remain responsive even on a static desktop.
        let new_frame = match mailbox.wait_take_frame(Duration::from_millis(25)) {
            Ok(frame) => frame,
            Err(err) => anyhow::bail!("{err}"),
        };
        let changed = new_frame.is_some();
        if let Some(frame) = new_frame {
            if let Some(prev) = last_frame.replace(frame) {
                mailbox.return_frame(prev);
            }
        }

        let periodic_idr = last_idr.is_none_or(|time: Instant| time.elapsed() >= IDR_INTERVAL);
        if let Some(frame) = last_frame.as_mut() {
            if changed || periodic_idr || queue.waiting_for_idr() {
                if !changed {
                    clock.stamp_pts(frame);
                }
                let Some(needs_idr) = queue.begin_encode() else {
                    break;
                };
                let enc_start = Instant::now();
                match enc_state.encode(frame, clock, periodic_idr || needs_idr) {
                    Ok(Some(unit)) => {
                        let enc_us = enc_start.elapsed().as_micros() as u64;
                        enc_ok += 1;
                        enc_us_sum += enc_us;
                        enc_us_max = enc_us_max.max(enc_us);
                        enc_bytes += unit.annex_b.len() as u64;
                        last_seq = unit.seq;
                        if unit.keyframe {
                            enc_idr += 1;
                        }
                        // Inform capture thread of encoder's preferred input format.
                        if let Some(enc) = &enc_state.encoder {
                            let mode = if enc.prefers_d3d11() {
                                TARGET_D3D11
                            } else if enc.prefers_i420() {
                                TARGET_CPU_I420
                            } else {
                                TARGET_CPU_NV12
                            };
                            mailbox.target_mode.store(mode, Ordering::Relaxed);
                        }
                        let recovery_frame = unit.keyframe && unit.has_config;
                        match Packet::new(id, unit, Instant::now()) {
                            Ok(packet) => {
                                if queue.publish(packet, recovery_frame) && recovery_frame {
                                    last_idr = Some(Instant::now());
                                }
                            }
                            Err(error) => {
                                tracing::warn!(%error, "discarding video frame");
                                queue.request_idr();
                            }
                        }
                    }
                    Ok(None) => {
                        enc_skip += 1;
                    }
                    Err(error) => return Err(error),
                }
            }
        }
    }
    Ok(())
}

/// Whether a live options edit changes the user's bitrate cap. Only this
/// should reset ABR; fps / resolution / codec edits keep its history.
fn bitrate_cap_changed(previous: &CaptureOptions, next: &CaptureOptions) -> bool {
    previous.bitrate_bps != next.bitrate_bps
}

struct EncoderState {
    options: CaptureOptions,
    active_bitrate_bps: u32,
    encoder: Option<H264Encoder>,
    dimensions: Option<(u32, u32)>,
}

impl EncoderState {
    fn new(options: CaptureOptions) -> Self {
        Self {
            options,
            active_bitrate_bps: options.bitrate_bps,
            encoder: None,
            dimensions: None,
        }
    }

    fn apply_options(&mut self, next: CaptureOptions) {
        if self.options == next {
            return;
        }
        let codec_changed = self.options.codec != next.codec;
        let fps_changed = self.options.fps != next.fps;
        let bitrate_cap_changed = bitrate_cap_changed(&self.options, &next);
        let rate_changed = fps_changed || bitrate_cap_changed;

        tracing::info!(
            fps = next.fps,
            bitrate_bps = next.bitrate_bps,
            max_width = next.max_width,
            max_height = next.max_height,
            codec = ?next.codec,
            screen = next.screen,
            "applying live capture options"
        );
        self.options = next;
        // `active_bitrate_bps` is the bitrate actually in use: ABR may have
        // stepped it below the user's cap. Only an explicit change of the
        // user's cap resets it; fps / resolution / codec edits keep the
        // downgraded value so ABR memory survives live option changes.
        if bitrate_cap_changed {
            self.active_bitrate_bps = next.bitrate_bps;
        }

        // Only drop the encoder when the codec changes; resolution changes are
        // handled in-place by H264Encoder without re-probing hardware backends.
        if codec_changed {
            self.encoder = None;
            self.dimensions = None;
        } else if rate_changed {
            if let Some(encoder) = &mut self.encoder {
                if encoder
                    .reconfigure(self.active_bitrate_bps, next.fps)
                    .is_err()
                {
                    self.encoder = None;
                }
            }
        }
    }

    fn reconfigure_abr(&mut self, bitrate_bps: u32) {
        if self.active_bitrate_bps == bitrate_bps {
            return;
        }
        self.active_bitrate_bps = bitrate_bps;
        if let Some(encoder) = &mut self.encoder {
            if encoder.reconfigure(bitrate_bps, self.options.fps).is_err() {
                self.encoder = None;
            }
        }
    }

    fn encode(
        &mut self,
        frame: &Frame,
        clock: &Clock,
        force_idr: bool,
    ) -> Result<Option<AccessUnit>> {
        self.dimensions = Some((frame.width, frame.height));
        if self.encoder.is_none() {
            tracing::info!(
                width = frame.width,
                height = frame.height,
                fps = self.options.fps,
                "starting video encoder"
            );
            let encoder = H264Encoder::new_with_size(
                self.active_bitrate_bps,
                self.options.fps,
                self.options.codec,
                Some((frame.width, frame.height)),
            )
            .context("initialize video encoder")?;
            tracing::info!(
                hardware = encoder.is_hardware(),
                backend = encoder.backend_name(),
                codec = ?encoder.codec(),
                "video encoder backend selected"
            );
            self.encoder = Some(encoder);
        }
        let encoder = self.encoder.as_mut().unwrap();
        if force_idr {
            encoder.force_intra_frame();
        }
        let mut unit = encoder.encode(frame).context("encode video access unit")?;
        if let Some(u) = &mut unit {
            u.seq = clock.next_seq();
        }
        Ok(unit)
    }
}

fn encoder_size(w: u32, h: u32, cap_width: u32, cap_height: u32) -> Result<(usize, usize)> {
    ensure!(w > 0 && h > 0, "empty capture dimensions");
    let (w, h) = (u64::from(w), u64::from(h));
    let max_w = u64::from(cap_width.min(MAX_WIDTH).max(2));
    let max_h = u64::from(cap_height.min(MAX_HEIGHT).max(2));
    let (w, h) = if w <= max_w && h <= max_h {
        (w, h)
    } else if w * max_h > h * max_w {
        (max_w, h * max_w / w)
    } else {
        (w * max_h / h, max_h)
    };
    Ok(((w as usize & !1).max(2), (h as usize & !1).max(2)))
}

fn frame_is_visible(frame: &Frame) -> bool {
    let height = frame.height as usize;
    let width = frame.width as usize;
    match &frame.data {
        // Zero-copy D3D11 textures avoid CPU readback; consider them visible
        // immediately after initial DXGI duplication acquisition.
        #[cfg(windows)]
        FrameData::D3d11Nv12 { .. } => true,
        FrameData::Bgra { stride, pixels } => {
            let mut y = 0;
            while y < height {
                let row = y * *stride;
                let mut x = 0;
                while x < width {
                    let i = row + x * 4;
                    if i + 2 < pixels.len()
                        && pixels[i] as u32 + pixels[i + 1] as u32 + pixels[i + 2] as u32 > 24
                    {
                        return true;
                    }
                    x += 16;
                }
                y += 16;
            }
            false
        }
        FrameData::Nv12 {
            y_stride,
            y: luma,
            ..
        } => {
            let mut row = 0;
            while row < height {
                let offset = row * *y_stride;
                let mut x = 0;
                while x < width {
                    if offset + x < luma.len() && luma[offset + x] > 20 {
                        return true;
                    }
                    x += 16;
                }
                row += 16;
            }
            false
        }
        FrameData::I420 { strides, planes } => {
            let mut row = 0;
            while row < height {
                let offset = row * strides[0];
                let mut x = 0;
                while x < width {
                    if offset + x < planes[0].len() && planes[0][offset + x] > 20 {
                        return true;
                    }
                    x += 16;
                }
                row += 16;
            }
            false
        }
    }
}

pub fn self_test(options: CaptureOptions) -> Result<()> {
    #[cfg(windows)]
    let _timer_guard = HighResTimerGuard::enable_1ms();
    const TARGET: u32 = 30;
    let mut capture = DesktopCapture::new_for_screen(options.screen).context("open DXGI display")?;
    let mut enc_state = EncoderState::new(options);
    let clock = Clock::default();
    let period = Duration::from_nanos(1_000_000_000 / u64::from(options.fps.max(1)));
    let start = Instant::now();
    let mut last_frame: Option<Frame> = None;
    let mut frames = 0;
    let mut captures = 0;
    let mut bytes = 0;
    let mut keyframes = 0;
    let mut processing = Duration::ZERO;
    while frames < TARGET && start.elapsed() < Duration::from_secs(45) {
        let began = Instant::now();
        let target = enc_state
            .encoder
            .as_ref()
            .map(|e| {
                if e.prefers_d3d11() {
                    CaptureTarget::D3d11Nv12
                } else if e.prefers_i420() {
                    CaptureTarget::CpuI420
                } else {
                    CaptureTarget::CpuNv12
                }
            })
            .unwrap_or(CaptureTarget::D3d11Nv12);
        if let Some(mut frame) = capture_frame(&mut capture, period, options, target)
            .context("capture desktop")?
        {
            captures += 1;
            clock.stamp_pts(&mut frame);
            if let Some(prev) = last_frame.replace(frame) {
                capture.recycle_frame(prev);
            }
        }
        if let Some(frame) = last_frame.as_mut() {
            clock.stamp_pts(frame);
            if let Some(unit) = enc_state.encode(frame, &clock, false)? {
                frames += 1;
                bytes += unit.annex_b.len();
                keyframes += u32::from(unit.keyframe);
                processing += began.elapsed();
            }
        }
        std::thread::sleep(period.saturating_sub(began.elapsed()));
    }
    println!(
        "self-test: frames={frames} captured={captures} bytes={bytes} keyframes={keyframes} avg_ms={:.2}",
        processing.as_secs_f64() * 1_000.0 / f64::from(frames.max(1)),
    );
    ensure!(
        frames == TARGET && keyframes > 0,
        "self-test expected {TARGET} encoded frames and at least one keyframe"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fits_encoder_without_upscaling_normal_displays() {
        assert_eq!(
            encoder_size(1920, 1080, MAX_WIDTH, MAX_HEIGHT).unwrap(),
            (1920, 1080)
        );
        assert_eq!(
            encoder_size(2560, 1440, MAX_WIDTH, MAX_HEIGHT).unwrap(),
            (2560, 1440)
        );
        assert_eq!(
            encoder_size(7680, 4320, MAX_WIDTH, MAX_HEIGHT).unwrap(),
            (3840, 2160)
        );
        assert_eq!(
            encoder_size(2560, 1600, 1280, 720).unwrap(),
            (1152, 720)
        );
        assert_eq!(
            encoder_size(1280, 720, 1280, 720).unwrap(),
            (1280, 720)
        );
        assert_eq!(
            encoder_size(2560, 3840, MAX_WIDTH, MAX_HEIGHT).unwrap(),
            (1440, 2160)
        );
        assert_eq!(
            encoder_size(1919, 1079, MAX_WIDTH, MAX_HEIGHT).unwrap(),
            (1918, 1078)
        );
        assert!(encoder_size(0, 1080, MAX_WIDTH, MAX_HEIGHT).is_err());
    }

    #[test]
    fn abr_requires_sustained_congestion_and_holds_after_step_down() {
        // Rewritten for the hysteresis model. The old test asserted that one
        // congested sample immediately cut ×0.75; in production the next clean
        // second then raised ×1.15, producing the 4064→3048→3505 sawtooth. ABR
        // now needs two consecutive congested samples, parks step-ups for 10 s
        // after a cut, and refuses to raise while tx is far above the target.
        let t0 = Instant::now();
        let mut abr = AbrController::new(8_000_000, t0);
        let clean_net = NetFeedback::default();

        // One congested sample inside the initial cooldown only arms the streak.
        assert_eq!(
            abr.evaluate(t0 + Duration::from_secs(2), 500, 0, 0, 2700.0, 35, clean_net),
            None
        );
        assert_eq!(abr.congested_streak, 1);

        // A clean sample clears the streak: isolated spikes never step down.
        assert_eq!(
            abr.evaluate(
                t0 + Duration::from_millis(2500),
                0,
                0,
                0,
                2700.0,
                35,
                clean_net
            ),
            None
        );
        assert_eq!(abr.congested_streak, 0);

        // One sample of network congestion alone must not step down either.
        let congested_net = NetFeedback {
            rtt_ms: 120.5,
            write_ms: 95.2,
            video_queue_len: 4,
            dropped: 1,
            congested: true,
            relayed: false,
            seq: 1,
        };
        let mut last_seq = 0u64;
        let mut last_dropped = 0u64;
        let sample1 = compute_net_feedback_sample(congested_net, &mut last_seq, &mut last_dropped);
        assert_eq!(sample1.dropped, 1);
        let t1 = t0 + Duration::from_secs(3);
        assert_eq!(abr.evaluate(t1, 0, 0, 0, 2700.0, 35, sample1), None);
        assert_eq!(abr.congested_streak, 1);

        // The second consecutive congested sample (past the 3 s cooldown) is
        // what finally steps down by 25%; observed tx also caps the target.
        let dropped = abr
            .evaluate(
                t1 + Duration::from_secs(1),
                0,
                0,
                0,
                2700.0,
                35,
                sample1,
            )
            .expect("sustained congestion must step down");
        assert_eq!(dropped, 2_295_000);
        assert_eq!(abr.current_bitrate_bps, 2_295_000);
        assert_eq!(abr.congested_streak, 0);
        let down_at = t1 + Duration::from_secs(1);

        // A cumulative dropped counter that does not advance (delta=0) and a
        // sub-ms write_ms must decode as clean; resets below the previous
        // total must not underflow.
        let clean_cumulative = NetFeedback {
            rtt_ms: 0.0,
            write_ms: 0.4,
            video_queue_len: 0,
            dropped: 1,
            congested: false,
            relayed: false,
            seq: 2,
        };
        let sample2 = compute_net_feedback_sample(clean_cumulative, &mut last_seq, &mut last_dropped);
        assert_eq!(sample2.dropped, 0);
        let reset_fb = NetFeedback {
            dropped: 0,
            seq: 3,
            ..clean_cumulative
        };
        assert_eq!(
            compute_net_feedback_sample(reset_fb, &mut last_seq, &mut last_dropped).dropped,
            0
        );

        // Recovery is parked for 10 s after the cut even on clean samples.
        for s in 1..10u64 {
            assert_eq!(
                abr.evaluate(
                    down_at + Duration::from_secs(s),
                    0,
                    0,
                    0,
                    300.0,
                    30,
                    sample2
                ),
                None
            );
        }
        assert_eq!(abr.current_bitrate_bps, 2_295_000);

        // Hold expires at 10 s; three clean samples then step back up ×1.15.
        let mut up = None;
        for s in 10..13u64 {
            up = abr.evaluate(
                down_at + Duration::from_secs(s),
                0,
                0,
                0,
                800.0,
                30,
                sample2,
            );
        }
        let up = up.expect("should step up after the 10 s hold and 3 clean samples");
        assert_eq!(up, 2_639_250);
        assert!(up > dropped);

        // Step-up is refused while tx is far above the target: the executor has
        // not followed the last bitrate yet (e.g. AMF/MF mid-rebuild).
        let up_at = down_at + Duration::from_secs(12);
        let over_tx = f64::from(abr.current_bitrate_bps) * 2.0 / 1000.0;
        assert_eq!(
            abr.evaluate(
                up_at + Duration::from_secs(4),
                0,
                0,
                0,
                over_tx,
                30,
                sample2
            ),
            None
        );

        // Once tx tracks the target again, three clean samples resume stepping up.
        let mut resumed = None;
        for s in 5..8u64 {
            resumed = abr.evaluate(
                up_at + Duration::from_secs(s),
                0,
                0,
                0,
                800.0,
                30,
                sample2,
            );
        }
        let resumed = resumed.expect("should resume stepping up once tx tracks the target");
        assert!(resumed > up);

        // A user setting below the floor never panics and never steps below it.
        abr.reset(300_000, up_at + Duration::from_secs(8));
        assert_eq!(
            abr.evaluate(
                up_at + Duration::from_secs(12),
                500,
                0,
                0,
                100.0,
                10,
                sample2
            ),
            None
        );
        assert_eq!(
            abr.evaluate(
                up_at + Duration::from_secs(13),
                500,
                1,
                1,
                100.0,
                10,
                sample2
            ),
            None
        );
        assert_eq!(abr.current_bitrate_bps, 300_000);
    }

    #[test]
    fn relayed_session_clamps_to_the_relay_ceiling_and_holds_it() {
        // The relayed session logged 8000→1200→2131→819 kbps. Three things
        // combined: the target started at the 8 Mbit/s user setting even though
        // the relay forwards ~2.2 Mbit/s, every dropped frame counted as
        // congestion, and the 250 ms RTT threshold marked a 1807 ms queued-RTT
        // sample as congested forever.
        let t0 = Instant::now();
        let mut abr = AbrController::new(8_000_000, t0);

        // The first relayed sample pulls the target straight to the ceiling
        // instead of waiting for congestion to walk it down over many seconds.
        let relayed = NetFeedback {
            rtt_ms: 1807.6,
            write_ms: 205.2,
            video_queue_len: 1,
            dropped: 1200,
            congested: false,
            relayed: true,
            seq: 1,
        };
        assert_eq!(abr.evaluate(t0, 0, 0, 0, 1900.0, 55, relayed), Some(RELAY_ABR_CEILING_BPS));

        // Drops keep arriving because the relay is full — that alone must not
        // cut the target further, or the cut frees room for the next step-up.
        let mut last_seq = 1u64;
        let mut last_dropped = 1200u64;
        let mut t = t0;
        for round in 0..20u64 {
            t += Duration::from_secs(1);
            let sample = NetFeedback {
                dropped: 1200 + (round + 1) * 5,
                seq: 2 + round,
                ..relayed
            };
            let delta = compute_net_feedback_sample(sample, &mut last_seq, &mut last_dropped);
            assert!(delta.dropped > 0, "the sample must still carry drop deltas");
            // write_ms 205 and rtt 1807 are both present, but a relayed path
            // judges them against its own thresholds, and 1807 < 3000 is not
            // congestion. write_ms 205 > 80 still is, so hold it just under.
            let quiet = NetFeedback { write_ms: 20.0, ..delta };
            abr.evaluate(t, 0, 0, 0, 1900.0, 55, quiet);
        }
        assert!(
            abr.current_bitrate_bps <= RELAY_ABR_CEILING_BPS,
            "a relayed target must never rise above the relay ceiling"
        );
        assert!(
            abr.current_bitrate_bps >= 2_000_000,
            "drop deltas alone must not keep cutting a relayed target: {}",
            abr.current_bitrate_bps
        );
    }

    #[test]
    fn relayed_and_direct_samples_use_different_rtt_thresholds() {
        assert_eq!(relay_rtt_congested_ms(true), 3000.0);
        assert_eq!(relay_rtt_congested_ms(false), 250.0);
    }

    #[test]
    fn idle_relayed_feedback_keeps_the_relay_ceiling() {
        // A quiet relayed session sends no new feedback, so the seq stays put
        // and compute_net_feedback_sample returns an idle sample. It must still
        // remember the relayed transport: with relayed=false the ABR walked
        // 2.5M -> 2.875M -> 3.3M ... past the relay ceiling on 3 clean seconds.
        let t0 = Instant::now();
        let mut abr = AbrController::new(8_000_000, t0);
        let relayed = NetFeedback {
            rtt_ms: 1807.6,
            write_ms: 205.2,
            video_queue_len: 1,
            dropped: 1200,
            congested: false,
            relayed: true,
            seq: 1,
        };
        assert_eq!(
            abr.evaluate(t0, 0, 0, 0, 1900.0, 55, relayed),
            Some(RELAY_ABR_CEILING_BPS)
        );
        let mut last_seq = 1u64;
        let mut last_dropped = 1200u64;
        let mut t = t0;
        for _ in 0..30u64 {
            t += Duration::from_secs(1);
            let idle =
                compute_net_feedback_sample(relayed, &mut last_seq, &mut last_dropped);
            assert_eq!(idle.seq, 0, "the idle sample carries no fresh telemetry");
            assert!(idle.relayed, "the idle sample must keep the relayed transport");
            assert_eq!(
                abr.evaluate(t, 0, 0, 0, 1900.0, 55, idle),
                None,
                "an idle relayed session must not step above its ceiling"
            );
        }
        assert_eq!(abr.current_bitrate_bps, RELAY_ABR_CEILING_BPS);
        assert_eq!(last_seq, 1, "an unchanged seq is not consumed");
    }

    fn test_capture_options(fps: u32, bitrate_bps: u32) -> CaptureOptions {
        CaptureOptions {
            fps,
            bitrate_bps,
            max_width: MAX_WIDTH,
            max_height: MAX_HEIGHT,
            fixed_canvas: false,
            codec: nyadesk_core::encode::h264::Codec::H264,
            screen: 0,
        }
    }

    #[test]
    fn live_option_edits_preserve_abr_downgrade_until_bitrate_cap_changes() {
        let options = test_capture_options(60, 8_000_000);
        let mut state = EncoderState::new(options);
        // ABR has stepped the encoder down below the user's 8 Mbit/s cap.
        state.reconfigure_abr(2_000_000);
        assert_eq!(state.active_bitrate_bps, 2_000_000);

        // fps-only edit: keep the stepped-down target, only change the rate.
        let fps_edit = CaptureOptions { fps: 30, ..options };
        assert!(!bitrate_cap_changed(&state.options, &fps_edit));
        state.apply_options(fps_edit);
        assert_eq!(state.options.fps, 30);
        assert_eq!(state.options.bitrate_bps, 8_000_000);
        assert_eq!(state.active_bitrate_bps, 2_000_000);

        // resolution edit: likewise.
        let resolution_edit = CaptureOptions {
            max_width: 1280,
            max_height: 720,
            ..fps_edit
        };
        assert!(!bitrate_cap_changed(&state.options, &resolution_edit));
        state.apply_options(resolution_edit);
        assert_eq!(state.options.max_width, 1280);
        assert_eq!(state.active_bitrate_bps, 2_000_000);

        // codec edit: rebuilds the encoder later, but keeps ABR's memory.
        let codec_edit = CaptureOptions {
            codec: nyadesk_core::encode::h264::Codec::Hevc,
            ..resolution_edit
        };
        assert!(!bitrate_cap_changed(&state.options, &codec_edit));
        state.apply_options(codec_edit);
        assert_eq!(state.options.codec, nyadesk_core::encode::h264::Codec::Hevc);
        assert_eq!(state.active_bitrate_bps, 2_000_000);
        assert!(state.encoder.is_none());

        // Re-applying identical options is a no-op and must not undo ABR.
        state.reconfigure_abr(1_500_000);
        state.apply_options(state.options);
        assert_eq!(state.active_bitrate_bps, 1_500_000);

        // Only a real change of the user's bitrate cap resets the target.
        let cap_edit = CaptureOptions {
            bitrate_bps: 4_000_000,
            ..state.options
        };
        assert!(bitrate_cap_changed(&state.options, &cap_edit));
        state.apply_options(cap_edit);
        assert_eq!(state.options.bitrate_bps, 4_000_000);
        assert_eq!(state.active_bitrate_bps, 4_000_000);
    }
}
