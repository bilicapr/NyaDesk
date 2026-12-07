use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use nyadesk_core::capture::DesktopCapture;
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
const ABR_MIN_BITRATE_BPS: u32 = 1_200_000;
const ABR_COOLDOWN: Duration = Duration::from_secs(3);

struct AbrController {
    user_max_bitrate_bps: u32,
    current_bitrate_bps: u32,
    clean_active_secs: u32,
    last_change: Instant,
}

impl AbrController {
    fn new(user_max_bitrate_bps: u32, now: Instant) -> Self {
        Self {
            user_max_bitrate_bps,
            current_bitrate_bps: user_max_bitrate_bps,
            clean_active_secs: 0,
            last_change: now,
        }
    }

    fn reset(&mut self, user_max_bitrate_bps: u32, now: Instant) {
        self.user_max_bitrate_bps = user_max_bitrate_bps;
        self.current_bitrate_bps = user_max_bitrate_bps;
        self.clean_active_secs = 0;
        self.last_change = now;
    }

    fn evaluate(
        &mut self,
        now: Instant,
        q_wait_ms: u64,
        q_wait_timeouts: u64,
        total_q_drops: u64,
        tx_kbps: f64,
        enc_ok: u64,
    ) -> Option<u32> {
        let congested = q_wait_ms > 200 || q_wait_timeouts > 0 || total_q_drops > 0;
        if congested {
            self.clean_active_secs = 0;
            if now.saturating_duration_since(self.last_change) < ABR_COOLDOWN {
                return None;
            }
            let floor_bps = ABR_MIN_BITRATE_BPS.min(self.user_max_bitrate_bps);
            let stepped = ((u64::from(self.current_bitrate_bps) * 3) / 4) as u32;
            let next = if tx_kbps < 500.0 {
                stepped.clamp(floor_bps, self.user_max_bitrate_bps)
            } else {
                let observed_bps = (tx_kbps * 850.0).clamp(0.0, u32::MAX as f64) as u32;
                observed_bps
                    .min(stepped)
                    .clamp(floor_bps, self.user_max_bitrate_bps)
            };
            if next.saturating_add(self.current_bitrate_bps / 10) < self.current_bitrate_bps {
                self.current_bitrate_bps = next;
                self.last_change = now;
                return Some(next);
            }
            return None;
        }

        if q_wait_ms == 0 && q_wait_timeouts == 0 && total_q_drops == 0 && enc_ok >= 15 {
            if now.saturating_duration_since(self.last_change) < ABR_COOLDOWN {
                return None;
            }
            if self.current_bitrate_bps < self.user_max_bitrate_bps {
                self.clean_active_secs += 1;
                if self.clean_active_secs >= 3 {
                    let mut next = ((u64::from(self.current_bitrate_bps) * 115) / 100)
                        .min(u64::from(self.user_max_bitrate_bps))
                        as u32;
                    if next == self.current_bitrate_bps {
                        next = self.user_max_bitrate_bps;
                    }
                    self.current_bitrate_bps = next;
                    self.clean_active_secs = 0;
                    self.last_change = now;
                    return Some(next);
                }
            }
        } else if q_wait_ms > 0 {
            self.clean_active_secs = 0;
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

pub fn stream(
    id: u64,
    options: CaptureOptions,
    mut live_options: watch::Receiver<CaptureOptions>,
    queue: Arc<Queue>,
    clock: Arc<Clock>,
    stats_tx: Option<mpsc::Sender<Value>>,
) -> Result<()> {
    #[cfg(windows)]
    let _timer_guard = HighResTimerGuard::enable_1ms();
    let mut pipeline = Pipeline::new(options);
    let mut abr = AbrController::new(options.bitrate_bps, Instant::now());
    let mut last_idr = None;
    let mut errors = 0;
    let mut idle_streak: u32 = 0;

    // 1-second telemetry counters for live diagnostics.
    let mut perf_tick = Instant::now();
    let mut cap_ok: u64 = 0;
    let mut cap_timeout: u64 = 0;
    let mut cap_us_sum: u64 = 0;
    let mut cap_us_max: u64 = 0;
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
            pipeline.apply_options(next);
            abr.reset(next.bitrate_bps, Instant::now());
            idle_streak = 0;
            queue.request_idr();
        }
        // Smooth backpressure: if 2 encoded frames are already waiting on the
        // network link, wait briefly instead of dropping P-frames into an IDR storm.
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
            let (enc_hw, enc_codec) = pipeline
                .encoder
                .as_ref()
                .map(|e| (e.is_hardware(), format!("{:?}/{}", e.codec(), e.backend_name())))
                .unwrap_or((false, "none".to_string()));
            let (w, h) = pipeline.dimensions.unwrap_or((0, 0));
            let total_q_drops = qstats.drop_full + qstats.drop_age + qstats.drop_need_idr;
            let q_wait_ms = q_wait_us_sum / 1000;
            let now = Instant::now();
            if let Some(next_bps) = abr.evaluate(
                now,
                q_wait_ms,
                q_wait_timeouts,
                total_q_drops,
                tx_kbps,
                enc_ok,
            ) {
                tracing::info!(
                    session_id = id,
                    abr_kbps = next_bps / 1000,
                    target_kbps = abr.user_max_bitrate_bps / 1000,
                    q_wait_ms,
                    q_wait_timeouts,
                    total_q_drops,
                    tx_kbps = format!("{:.0}", tx_kbps),
                    "ABR adjusted encoder bitrate"
                );
                pipeline.reconfigure_abr(next_bps);
            }

            tracing::info!(
                session_id = id,
                cap_fps = format!("{:.1}", cap_ok as f64 / elapsed_s),
                cap_idle = cap_timeout,
                cap_ms = format!("{:.1}/{:.1}", cap_ms_avg, cap_us_max as f64 / 1000.0),
                enc_fps = format!("{:.1}", enc_ok as f64 / elapsed_s),
                enc_skip,
                enc_idr,
                enc_ms = format!("{:.1}/{:.1}", enc_ms_avg, enc_us_max as f64 / 1000.0),
                enc_hw,
                enc_codec = %enc_codec,
                res = format!("{w}x{h}"),
                abr_kbps = abr.current_bitrate_bps / 1000,
                tx_fps = format!("{:.1}", qstats.tx_frames as f64 / elapsed_s),
                tx_kbps = format!("{:.0}", tx_kbps),
                q_wait_ms,
                q_wait_to = q_wait_timeouts,
                q_drop_full = qstats.drop_full,
                q_drop_age = qstats.drop_age,
                q_drop_idr = qstats.drop_need_idr,
                ipc_ms = format!("{:.1}/{:.1}", ipc_ms_avg, qstats.ipc_write_us_max as f64 / 1000.0),
                "[HOST-PERF]"
            );

            if let Some(tx) = &stats_tx {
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
                    "target_fps": pipeline.options.fps,
                    "target_kbps": pipeline.options.bitrate_bps / 1000,
                    "abr_kbps": abr.current_bitrate_bps / 1000,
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
            cap_ok = 0;
            cap_timeout = 0;
            cap_us_sum = 0;
            cap_us_max = 0;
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
        let began = Instant::now();
        let cap_start = Instant::now();
        let grab_timeout = if idle_streak >= IDLE_STREAK_THRESHOLD {
            IDLE_DXGI_TIMEOUT
        } else {
            pipeline.period
        };
        let changed = match pipeline.grab(grab_timeout) {
            Ok(changed) => changed,
            Err(error) => {
                // Core first attempts to recover DXGI duplication internally.
                // If it still fails, drop all desktop-dependent state and reopen.
                pipeline.reset();
                idle_streak = 0;
                if errors == 0 || errors % 12 == 0 {
                    tracing::warn!(session_id = id, error = %format_args!("{error:#}"), "reopening desktop capture");
                }
                errors += 1;
                if errors >= 60 {
                    return Err(error.context("desktop capture did not recover"));
                }
                let retry_delay = if errors <= 10 {
                    Duration::from_millis(50)
                } else {
                    Duration::from_millis(200)
                };
                std::thread::sleep(retry_delay);
                continue;
            }
        };
        let cap_us = cap_start.elapsed().as_micros() as u64;
        if changed {
            errors = 0;
            idle_streak = 0;
            cap_ok += 1;
            cap_us_sum += cap_us;
            cap_us_max = cap_us_max.max(cap_us);
        } else {
            idle_streak = idle_streak.saturating_add(1);
            cap_timeout += 1;
        }
        let periodic_idr = last_idr.is_none_or(|time: Instant| time.elapsed() >= IDR_INTERVAL);
        if pipeline.frame.is_some() && (changed || periodic_idr || queue.waiting_for_idr()) {
            let Some(needs_idr) = queue.begin_encode() else {
                break;
            };
            let enc_start = Instant::now();
            match pipeline.encode(&clock, periodic_idr || needs_idr) {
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
                    let recovery_frame = unit.keyframe && unit.has_config;
                    // The queue's deadline measures IPC backlog, independent of how
                    // long DXGI and the encoder took to produce this unit.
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
        let remaining = pipeline.period.saturating_sub(began.elapsed());
        if !remaining.is_zero() {
            std::thread::sleep(remaining);
        }
    }
    Ok(())
}

struct Pipeline {
    options: CaptureOptions,
    active_bitrate_bps: u32,
    period: Duration,
    capture: Option<DesktopCapture>,
    encoder: Option<H264Encoder>,
    dimensions: Option<(u32, u32)>,
    frame: Option<Frame>,
    /// DXGI can hand out an initial all-black texture while duplication
    /// starts; skip those until the first visible frame becomes the codec
    /// reference (same rule the core self-test uses).
    accepted_first_frame: bool,
}

impl Pipeline {
    fn new(options: CaptureOptions) -> Self {
        Self {
            options,
            active_bitrate_bps: options.bitrate_bps,
            period: Duration::from_nanos(1_000_000_000 / u64::from(options.fps.max(1))),
            capture: None,
            encoder: None,
            dimensions: None,
            frame: None,
            accepted_first_frame: false,
        }
    }

    fn apply_options(&mut self, next: CaptureOptions) {
        if self.options == next && self.active_bitrate_bps == next.bitrate_bps {
            return;
        }
        let screen_changed = self.options.screen != next.screen;
        let codec_changed = self.options.codec != next.codec;
        let cap_changed = self.options.max_width != next.max_width
            || self.options.max_height != next.max_height;
        let rate_changed = self.options.fps != next.fps
            || self.options.bitrate_bps != next.bitrate_bps
            || self.active_bitrate_bps != next.bitrate_bps;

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
        self.active_bitrate_bps = next.bitrate_bps;
        self.period = Duration::from_nanos(1_000_000_000 / u64::from(next.fps.max(1)));

        if screen_changed {
            self.capture = None;
            self.frame = None;
            self.accepted_first_frame = false;
        }
        if codec_changed || cap_changed {
            self.encoder = None;
            self.dimensions = None;
        } else if rate_changed {
            if let Some(encoder) = &mut self.encoder {
                if encoder.reconfigure(next.bitrate_bps, next.fps).is_err() {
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

    fn reset(&mut self) {
        self.capture = None;
        self.encoder = None;
        self.dimensions = None;
        self.frame = None;
        self.accepted_first_frame = false;
    }

    fn grab(&mut self, timeout: Duration) -> Result<bool> {
        if self.capture.is_none() {
            self.capture = Some(
                DesktopCapture::new_for_screen(self.options.screen)
                    .context("open DXGI display")?,
            );
        }
        let Some(frame) = self
            .capture
            .as_mut()
            .unwrap()
            .next_nv12_frame(timeout, self.options.max_width, self.options.max_height)
            .context("capture desktop")?
        else {
            return Ok(false);
        };
        if !self.accepted_first_frame {
            if !frame_is_visible(&frame) {
                tracing::debug!("skipping all-black initial DXGI frame");
                return Ok(false);
            }
            self.accepted_first_frame = true;
        }
        let dimensions = (frame.width, frame.height);
        if self.dimensions != Some(dimensions) {
            self.encoder = None;
            self.dimensions = Some(dimensions);
        }
        self.frame = Some(frame);
        Ok(true)
    }

    fn encode(&mut self, clock: &Clock, force_idr: bool) -> Result<Option<AccessUnit>> {
        let frame = self.frame.as_mut().context("no captured frame")?;
        if self.encoder.is_none() {
            tracing::info!(
                width = frame.width,
                height = frame.height,
                fps = self.options.fps,
                "starting H.264 encoder"
            );
            let encoder = H264Encoder::new_with_codec(
                self.active_bitrate_bps,
                self.options.fps,
                self.options.codec,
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
        clock.stamp_pts(frame);
        let encoder = self.encoder.as_mut().unwrap();
        if force_idr {
            encoder.force_intra_frame();
        }
        let mut unit = encoder.encode(frame).context("encode H.264 access unit")?;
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
        FrameData::Nv12 { y_stride, y: luma, .. } => {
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

#[allow(dead_code)]
fn fit_encoder(mut frame: Frame, max_width: u32, max_height: u32) -> Result<Frame> {
    let (width, height) = encoder_size(frame.width, frame.height, max_width, max_height)?;
    let (src_w, src_h) = (frame.width as usize, frame.height as usize);
    if (src_w, src_h) == (width, height) {
        return Ok(frame);
    }
    let FrameData::Bgra { stride, pixels } = &frame.data else {
        anyhow::bail!("capture returned a non-BGRA frame");
    };
    let row_bytes = src_w.checked_mul(4).context("BGRA row overflows")?;
    let required = stride
        .checked_mul(src_h - 1)
        .and_then(|offset| offset.checked_add(row_bytes));
    ensure!(
        *stride >= row_bytes && required.is_some_and(|bytes| pixels.len() >= bytes),
        "invalid BGRA layout"
    );
    let dest_stride = width * 4;
    let mut dest = vec![0; dest_stride * height];
    let columns: Vec<_> = (0..width)
        .map(|x| (x as u64 * src_w as u64 / width as u64) as usize * 4)
        .collect();
    for (y, row) in dest.chunks_exact_mut(dest_stride).enumerate() {
        let source_y = (y as u64 * src_h as u64 / height as u64) as usize;
        let source_row = &pixels[source_y * stride..][..row_bytes];
        for (pixel, &offset) in row.as_chunks_mut::<4>().0.iter_mut().zip(&columns) {
            pixel.copy_from_slice(&source_row[offset..offset + 4]);
        }
    }
    frame.width = width as u32;
    frame.height = height as u32;
    frame.data = FrameData::Bgra {
        stride: dest_stride,
        pixels: dest,
    };
    Ok(frame)
}

pub fn self_test(options: CaptureOptions) -> Result<()> {
    #[cfg(windows)]
    let _timer_guard = HighResTimerGuard::enable_1ms();
    const TARGET: u32 = 30;
    let mut pipeline = Pipeline::new(options);
    let clock = Clock::default();
    let start = Instant::now();
    let mut frames = 0;
    let mut captures = 0;
    let mut bytes = 0;
    let mut keyframes = 0;
    let mut processing = Duration::ZERO;
    while frames < TARGET && start.elapsed() < Duration::from_secs(45) {
        let began = Instant::now();
        let changed = pipeline.grab(pipeline.period)?;
        captures += u32::from(changed);
        // A static desktop yields DXGI timeouts. Exercise the encoder using
        // the latest actual desktop frame when there is no new frame.
        if pipeline.frame.is_some()
            && let Some(unit) = pipeline.encode(&clock, false)?
        {
            frames += 1;
            bytes += unit.annex_b.len();
            keyframes += u32::from(unit.keyframe);
            processing += began.elapsed();
        }
        std::thread::sleep(pipeline.period.saturating_sub(began.elapsed()));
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
        assert_eq!(encoder_size(1920, 1080, MAX_WIDTH, MAX_HEIGHT).unwrap(), (1920, 1080));
        assert_eq!(encoder_size(2560, 1440, MAX_WIDTH, MAX_HEIGHT).unwrap(), (2560, 1440));
        assert_eq!(encoder_size(7680, 4320, MAX_WIDTH, MAX_HEIGHT).unwrap(), (3840, 2160));
        assert_eq!(encoder_size(2560, 1600, 1280, 720).unwrap(), (1152, 720));
        assert_eq!(encoder_size(1280, 720, 1280, 720).unwrap(), (1280, 720));
        assert_eq!(encoder_size(2560, 3840, MAX_WIDTH, MAX_HEIGHT).unwrap(), (1440, 2160));
        assert_eq!(encoder_size(1919, 1079, MAX_WIDTH, MAX_HEIGHT).unwrap(), (1918, 1078));
        assert!(encoder_size(0, 1080, MAX_WIDTH, MAX_HEIGHT).is_err());
    }

    #[test]
    fn abr_steps_down_on_congestion_and_recovers_on_clean_link() {
        let t0 = Instant::now();
        let mut abr = AbrController::new(8_000_000, t0);

        // Cooldown prevents adjustment in the first 3 seconds.
        assert_eq!(
            abr.evaluate(t0 + Duration::from_secs(2), 500, 0, 0, 2700.0, 35),
            None
        );

        // After 3s cooldown, congestion over a ~2.7 Mbps link steps down to observed*850 (~2.295 Mbps).
        let t1 = t0 + Duration::from_secs(3);
        let dropped = abr
            .evaluate(t1, 650, 0, 0, 2700.0, 35)
            .expect("should step down on congestion");
        assert_eq!(dropped, 2_295_000);
        assert_eq!(abr.current_bitrate_bps, 2_295_000);

        // Low throughput (<500 kbps) uses 3/4 stepped reduction clamped to 1.2 Mbps floor.
        let t2 = t1 + Duration::from_secs(3);
        let stepped = abr
            .evaluate(t2, 0, 1, 0, 200.0, 10)
            .expect("should step down by 25% when tx_kbps < 500");
        assert_eq!(stepped, 1_721_250);

        // Further severe congestion clamps at 1.2 Mbps floor.
        let t3 = t2 + Duration::from_secs(3);
        let floored = abr
            .evaluate(t3, 0, 0, 2, 1000.0, 20)
            .expect("should clamp at 1.2 Mbps floor");
        assert_eq!(floored, 1_200_000);

        // Already at floor: no further step-down.
        let t4 = t3 + Duration::from_secs(3);
        assert_eq!(abr.evaluate(t4, 800, 2, 1, 900.0, 15), None);

        // Clean active recovery requires cooldown + 3 consecutive clean active seconds (enc_ok >= 15).
        assert_eq!(abr.evaluate(t4 + Duration::from_secs(1), 0, 0, 0, 1200.0, 30), None);
        assert_eq!(abr.evaluate(t4 + Duration::from_secs(2), 0, 0, 0, 1200.0, 30), None);
        let up = abr
            .evaluate(t4 + Duration::from_secs(3), 0, 0, 0, 1200.0, 30)
            .expect("should step up by 15% after 3 clean active seconds");
        assert_eq!(up, 1_380_000);

        // User changing options resets both max and current ABR bitrate.
        abr.reset(4_000_000, t4 + Duration::from_secs(4));
        assert_eq!(abr.user_max_bitrate_bps, 4_000_000);
        assert_eq!(abr.current_bitrate_bps, 4_000_000);

        // User setting bitrate below 1.2 Mbps never panics on congestion.
        abr.reset(800_000, t4 + Duration::from_secs(5));
        assert_eq!(
            abr.evaluate(t4 + Duration::from_secs(9), 400, 0, 0, 400.0, 20),
            None
        );
    }
}
