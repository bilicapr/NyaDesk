use std::collections::VecDeque;
use std::future::{Future, pending};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, BufReader};
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use tokio::time::Instant;

use crate::input::{self, Event, InputFrame, InputState};
use crate::ipc::{self, CONTROL, INPUT, Response};
use crate::media::{self, Queue};
use crate::session::{Permission, RemoteState, Session, parse_id};
use crate::{CaptureOptions, Cli, Mode};

/// Initial quality cap for sessions carried by the QUIC relay (`transport ==
/// "relay"`): measured relay throughput is ~1 Mbps, and starting at the UI's
/// 8 Mbps made the first keyframe take a second to write while ABR needed
/// ~30 s to crawl down.
#[cfg(windows)]
const RELAY_INITIAL_FPS: u32 = 30;
#[cfg(windows)]
const RELAY_INITIAL_BITRATE_BPS: u32 = 1_200_000;
#[cfg(windows)]
const RELAY_INITIAL_WIDTH: u32 = 1280;
#[cfg(windows)]
const RELAY_INITIAL_HEIGHT: u32 = 720;

pub async fn run(cli: &Cli, options: CaptureOptions) -> Result<()> {
    let shutdown = tokio::signal::ctrl_c();
    tokio::pin!(shutdown);
    let (mut control, mut media) = tokio::select! {
        result = establish(&cli.profile) => result?,
        result = &mut shutdown => return result.context("handle Ctrl+C"),
    };
    tracing::info!("connected to nyadesk-net control and media IPC");
    loop {
        match serve(control, media, cli, options, &mut shutdown).await {
            Ok(()) => return Ok(()),
            // A dropped named pipe is recoverable: tear the session down and
            // attach to the daemon again instead of leaving the host dead.
            Err(error) => tracing::warn!(%error, "IPC session ended; reconnecting"),
        }
        tokio::time::sleep(Duration::from_millis(500)).await;
        loop {
            let reconnected = tokio::select! {
                result = establish(&cli.profile) => result,
                result = &mut shutdown => return result.context("handle Ctrl+C"),
            };
            match reconnected {
                Ok(pair) => {
                    (control, media) = pair;
                    tracing::info!("reconnected to nyadesk-net IPC");
                    break;
                }
                // The daemon may be restarting; keep trying until it is back.
                Err(error) => {
                    tracing::warn!(%error, "IPC reconnect failed; retrying");
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
            }
        }
    }
}

async fn establish(
    profile: &str,
) -> Result<(
    impl AsyncRead + AsyncWrite + Unpin,
    impl AsyncRead + AsyncWrite + Unpin,
)> {
    let mut control = ipc::connect(profile, false).await?;
    ipc::handshake(&mut control, profile, false).await?;
    let mut media = ipc::connect(profile, true).await?;
    ipc::handshake(&mut media, profile, true).await?;
    Ok((control, media))
}

async fn serve(
    control: impl AsyncRead + AsyncWrite + Unpin,
    media_stream: impl AsyncRead + AsyncWrite + Unpin,
    cli: &Cli,
    options: CaptureOptions,
    shutdown: impl Future<Output = std::io::Result<()>>,
) -> Result<()> {
    let (control_reader, mut control_writer) = tokio::io::split(control);
    let mut control_reader = BufReader::with_capacity(64 * 1024, control_reader);
    let (mut media_reader, mut media_writer) = tokio::io::split(media_stream);
    let (frames, mut inbox) = mpsc::channel(256);
    let (stats_tx, mut stats_rx) = mpsc::channel(16);
    let (active_queue, queue_rx) = watch::channel(None);
    #[cfg(not(windows))]
    let _ = options;
    let mut host = Host {
        cli,
        #[cfg(windows)]
        options,
        session: None,
        pending_offer: None,
        capture: None,
        inputs: InputState::default(),
        active_queue,
        stats_tx,
    };
    let result = tokio::select! {
        result = forward_control(&mut control_reader, frames) => {
            tracing::debug!("forward_control finished");
            result.context("read control IPC")
        }
        result = media::write_stream(&mut media_writer, queue_rx) => {
            tracing::debug!("media write_stream finished");
            result.context("write media IPC")
        }
        result = media_reader.read_u8() => {
            tracing::debug!(?result, "media read finished");
            match result {
                Ok(_) => bail!("unexpected data on media IPC after handshake"),
                Err(error) => Err(error).context("media IPC disconnected"),
            }
        }
        result = host.control_loop(&mut control_writer, &mut inbox, &mut stats_rx, shutdown) => {
            tracing::debug!("control_loop finished");
            result
        }
    };
    host.teardown().await;
    result
}

async fn forward_control(
    reader: &mut (impl AsyncRead + Unpin),
    frames: mpsc::Sender<(u8, Vec<u8>)>,
) -> Result<()> {
    while let Some(frame) = ipc::read_frame(reader).await? {
        if frames.send(frame).await.is_err() {
            return Ok(());
        }
    }
    bail!("control IPC disconnected")
}

struct ActiveSession {
    state: Session,
    deadline: Instant,
    #[cfg(windows)]
    clock: Arc<crate::capture::Clock>,
    /// Effective capture quality for this session (CLI override, then the
    /// net daemon's UI setting, then defaults).
    #[cfg(windows)]
    options: CaptureOptions,
    #[cfg(windows)]
    live_options: watch::Sender<CaptureOptions>,
    #[cfg(windows)]
    net_feedback: watch::Sender<crate::capture::NetFeedback>,
    #[cfg(windows)]
    net_feedback_seq: u64,
    /// True once the initial quality cap for a relay transport has been
    /// applied. Never reset: later UI/CLI quality choices must win.
    #[cfg(windows)]
    relay_quality_applied: bool,
    lock_on_disconnect: bool,
    #[cfg(windows)]
    last_clipboard_hash: Option<u64>,
    #[cfg(windows)]
    last_clipboard_seq: u32,
}

struct CaptureWorker {
    queue: Arc<Queue>,
    task: JoinHandle<Result<()>>,
}

#[cfg(windows)]
impl ActiveSession {
    /// Caps the **initial** capture quality once when the session runs over the
    /// relay. Only lowers values: an explicit lower user setting is kept, and
    /// later UI quality commands still apply because this never runs again.
    fn apply_relay_quality(&mut self) {
        if self.relay_quality_applied {
            return;
        }
        self.relay_quality_applied = true;
        let mut next = *self.live_options.borrow();
        next.fps = next.fps.min(RELAY_INITIAL_FPS);
        next.bitrate_bps = next.bitrate_bps.min(RELAY_INITIAL_BITRATE_BPS);
        next.max_width = next.max_width.min(RELAY_INITIAL_WIDTH);
        next.max_height = next.max_height.min(RELAY_INITIAL_HEIGHT);
        tracing::info!(
            session_id = self.state.id,
            fps = next.fps,
            bitrate_bps = next.bitrate_bps,
            resolution = %format!("{}x{}", next.max_width, next.max_height),
            "relay transport detected; capping initial capture quality"
        );
        self.options = next;
        self.live_options.send_replace(next);
    }
}

impl Drop for CaptureWorker {
    fn drop(&mut self) {
        self.queue.close();
    }
}

struct Host<'a> {
    cli: &'a Cli,
    #[cfg(windows)]
    options: CaptureOptions,
    session: Option<ActiveSession>,
    pending_offer: Option<Incoming>,
    capture: Option<CaptureWorker>,
    inputs: InputState,
    active_queue: watch::Sender<Option<Arc<Queue>>>,
    stats_tx: mpsc::Sender<Value>,
}

#[derive(Deserialize)]
struct Incoming {
    session_id: String,
    from_device_id: String,
    fingerprint: String,
    /// Local policy forwarded by the net daemon (UI switch).
    #[serde(default)]
    auto_accept: bool,
    /// When true, `nyadesk-net` forwarded this offer to the UI for manual user
    /// approval and will emit `"session.approved"` once the user accepts.
    #[serde(default)]
    requires_approval: bool,
    #[serde(default = "allow_control_by_default")]
    allow_control: bool,
    /// Capture quality chosen in the UI; the CLI flags win when present.
    #[serde(default)]
    fps: Option<u32>,
    #[serde(default)]
    bitrate_kbps: Option<u32>,
    /// "auto" | "1080p" | "720p" | "540p".
    #[serde(default)]
    resolution: Option<String>,
    /// "h264" | "hevc".
    #[serde(default)]
    codec: Option<String>,
}

#[derive(Deserialize)]
struct SessionApproved {
    session_id: String,
    allow: Permission,
}

fn allow_control_by_default() -> bool {
    true
}

#[derive(Deserialize)]
struct SessionState {
    session_id: String,
    state: RemoteState,
    /// Link type reported by `nyadesk-net` ("quic" or "relay"). Relay tunnels
    /// measured ~1 Mbps, so a relay session's initial capture config is capped
    /// once before the encoder starts.
    #[serde(default)]
    transport: Option<String>,
}

#[derive(Deserialize)]
struct SessionPermission {
    session_id: String,
    #[serde(flatten)]
    permission: Permission,
}

#[cfg_attr(not(windows), allow(dead_code))]
#[derive(Deserialize)]
struct SessionNetFeedback {
    session_id: String,
    #[serde(default)]
    rtt_ms: f64,
    #[serde(default)]
    write_ms: f64,
    #[serde(default)]
    video_queue_len: u64,
    #[serde(default)]
    dropped: u64,
    #[serde(default)]
    congested: bool,
}

impl Host<'_> {
    async fn control_loop(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        inbox: &mut mpsc::Receiver<(u8, Vec<u8>)>,
        stats_rx: &mut mpsc::Receiver<Value>,
        shutdown: impl Future<Output = std::io::Result<()>>,
    ) -> Result<()> {
        tokio::pin!(shutdown);
        let mut stats_seq: u64 = 0;
        let mut clip_tick = tokio::time::interval(Duration::from_millis(350));
        clip_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        let mut pending_control: VecDeque<Vec<u8>> = VecDeque::new();
        #[cfg(windows)]
        let mut clip_seq: u64 = 0;
        #[cfg(windows)]
        let (clip_tx, mut clip_rx) = mpsc::channel::<(u32, std::result::Result<Option<String>, ()>)>(2);
        // The clipboard watcher is Windows-only. Keep a receiver that never
        // yields elsewhere so the select below stays a single unconditional
        // branch list: tokio's select! macro parses arms as
        // `pat = future => handler` and rejects `#[cfg]` on an arm.
        #[cfg(not(windows))]
        let (_clip_tx, mut clip_rx) = mpsc::channel::<(u32, std::result::Result<Option<String>, ()>)>(1);
        #[cfg(windows)]
        let mut clip_in_flight = false;
        loop {
            while let Some(ctrl_payload) = pending_control.pop_front() {
                if self.control_message(writer, &ctrl_payload).await? {
                    return Ok(());
                }
            }
            let deadline = self
                .session
                .as_ref()
                .filter(|s| !s.state.ready())
                .map(|s| s.deadline);
            let poll_clipboard = cfg!(windows)
                && self
                    .session
                    .as_ref()
                    .is_some_and(|s| s.state.effective().control);
            tokio::select! {
                biased;
                result = &mut shutdown => {
                    result.context("handle Ctrl+C")?;
                    tracing::info!("stopping on Ctrl+C");
                    return self.close_session(writer).await;
                }
                result = wait_capture(&mut self.capture) => {
                    self.capture.take();
                    tracing::error!(error = ?result, "desktop capture worker stopped");
                    self.close_session(writer).await?;
                }
                () = wait_deadline(deadline) => {
                    tracing::warn!("incoming session timed out");
                    self.close_session(writer).await?;
                }
                frame = inbox.recv() => {
                    let (kind, payload) = frame.context("control IPC disconnected")?;
                    match kind {
                        CONTROL if self.control_message(writer, &payload).await? => return Ok(()),
                        CONTROL => {}
                        INPUT => {
                            self.handle_input_burst(payload, inbox, &mut pending_control);
                        }
                        _ => tracing::debug!(kind, "discarding unexpected IPC frame"),
                    }
                }
                Some(stats) = stats_rx.recv() => {
                    if self.session.as_ref().is_some_and(|s| s.state.ready()) {
                        stats_seq += 1;
                        let _ = ipc::send_json(
                            writer,
                            json!({
                                "id": format!("ctrl-stats-{stats_seq}"),
                                "method": "session.control",
                                "params": stats,
                            }),
                        )
                        .await;
                    }
                }
                Some((seq, read_res)) = clip_rx.recv() => {
                    #[cfg(not(windows))]
                    let _ = (seq, read_res);
                    #[cfg(windows)]
                    {
                        clip_in_flight = false;
                        if let Some(session) = self.session.as_mut() {
                            match read_res {
                                Ok(Some(text)) => {
                                    session.last_clipboard_seq = seq;
                                    let hash = hash_clipboard_text(&text);
                                    if session.last_clipboard_hash != Some(hash) {
                                        session.last_clipboard_hash = Some(hash);
                                        clip_seq += 1;
                                        let sid = session.state.id.to_string();
                                        let _ = ipc::send_json(
                                            writer,
                                            json!({
                                                "id": format!("ctrl-clip-{clip_seq}"),
                                                "method": "session.control",
                                                "params": {
                                                    "session_id": sid,
                                                    "action": "clipboard",
                                                    "text": text,
                                                },
                                            }),
                                        )
                                        .await;
                                    }
                                }
                                Ok(None) => {
                                    session.last_clipboard_seq = seq;
                                }
                                Err(()) => {
                                    // Clipboard temporarily busy; retry on the next 350ms tick.
                                }
                            }
                        }
                    }
                }
                _ = clip_tick.tick(), if poll_clipboard => {
                    #[cfg(windows)]
                    if !clip_in_flight {
                        if let Some(session) = self.session.as_ref() {
                            let seq = clipboard_sequence_number();
                            if seq != session.last_clipboard_seq {
                                clip_in_flight = true;
                                let tx = clip_tx.clone();
                                tokio::task::spawn_blocking(move || {
                                    let res = read_clipboard_text();
                                    let _ = tx.blocking_send((seq, res));
                                });
                            }
                        }
                    }
                }
            }
        }
    }

    async fn control_message(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        payload: &[u8],
    ) -> Result<bool> {
        let Ok(mut message) = serde_json::from_slice::<Value>(payload) else {
            tracing::debug!("discarding malformed control JSON");
            return Ok(false);
        };
        if let Some(event) = message
            .get("event")
            .and_then(Value::as_str)
            .map(str::to_owned)
        {
            let data = message["data"].take();
            match event.as_str() {
                "session.incoming" => {
                    if let Ok(offer) = serde_json::from_value(data) {
                        self.incoming(writer, offer).await?;
                    }
                }
                "session.approved" => {
                    if let Ok(approved) = serde_json::from_value::<SessionApproved>(data) {
                        self.approved(approved).await;
                    }
                }
                "session.state" => {
                    if let Ok(state) = serde_json::from_value::<SessionState>(data) {
                        if let Some(session) = self.matching_session(&state.session_id) {
                            tracing::info!(
                                session_id = session.state.id,
                                state = ?state.state,
                                transport = ?state.transport,
                                "session state changed"
                            );
                            // Cap the very first encoder config on relay links,
                            // before apply_permission() starts the capture worker.
                            #[cfg(windows)]
                            if matches!(state.state, RemoteState::Connected)
                                && state.transport.as_deref() == Some("relay")
                            {
                                session.apply_relay_quality();
                            }
                            if session.state.state(state.state) {
                                self.apply_permission().await;
                            } else {
                                self.teardown().await;
                            }
                        } else if matches!(state.state, RemoteState::Closed | RemoteState::Failed)
                            && parse_id(&state.session_id).is_some_and(|id| {
                                self.pending_offer
                                    .as_ref()
                                    .and_then(|o| parse_id(&o.session_id))
                                    == Some(id)
                            })
                        {
                            tracing::info!(session_id = %state.session_id, state = ?state.state, "clearing pending offer on terminal session state");
                            self.pending_offer = None;
                        }
                    }
                }
                "session.permission" => {
                    if let Ok(update) = serde_json::from_value::<SessionPermission>(data)
                        && let Some(session) = self.matching_session(&update.session_id)
                    {
                        session.state.update_permission(update.permission);
                        self.apply_permission().await;
                    }
                }
                "session.control" => {
                    self.handle_remote_control(writer, &data).await?;
                }
                "session.net_feedback" => {
                    #[cfg(windows)]
                    if let Ok(fb) = serde_json::from_value::<SessionNetFeedback>(data)
                        && let Some(session) = self.matching_session(&fb.session_id)
                    {
                        let rtt_ms = if fb.rtt_ms.is_finite() {
                            fb.rtt_ms.max(0.0)
                        } else {
                            0.0
                        };
                        let write_ms = if fb.write_ms.is_finite() {
                            fb.write_ms.max(0.0)
                        } else {
                            0.0
                        };
                        session.net_feedback_seq = session.net_feedback_seq.wrapping_add(1);
                        session.net_feedback.send_replace(crate::capture::NetFeedback {
                            rtt_ms,
                            write_ms,
                            video_queue_len: fb.video_queue_len,
                            dropped: fb.dropped,
                            congested: fb.congested,
                            seq: session.net_feedback_seq,
                        });
                    }
                }
                "session.close" if self.matches_close(&data) => {
                    tracing::info!("stopping on session.close event");
                    self.teardown().await;
                    return Ok(true);
                }
                "error" => tracing::warn!(
                    code = data["code"].as_str(),
                    "nyadesk-net reported an error"
                ),
                _ => {}
            }
        } else if message["method"].as_str() == Some("session.close") {
            if self.matches_close(&message["params"]) {
                self.teardown().await;
                if let Some(id) = message["id"].as_str() {
                    ipc::send_json(writer, json!({"id":id,"ok":true})).await?;
                }
                return Ok(true);
            }
        } else if let Ok(reply) = serde_json::from_value::<Response>(message) {
            if let Some(fault) = reply.error {
                tracing::warn!(
                    request_id = reply.id,
                    code = fault.code,
                    "nyadesk-net rejected request"
                );
            }
            let session = self.session.as_mut().filter(|session| {
                reply.id.strip_prefix("accept-").and_then(parse_id) == Some(session.state.id)
            });
            if let Some(session) = session {
                if session.state.accept_reply(reply.ok) {
                    self.apply_permission().await;
                } else {
                    self.teardown().await;
                }
            }
        }
        Ok(false)
    }

    fn matches_close(&self, data: &Value) -> bool {
        match data.get("session_id") {
            None => data.is_null() || data.is_object(),
            Some(id) => id
                .as_str()
                .and_then(parse_id)
                .is_some_and(|id| self.session.as_ref().is_some_and(|s| s.state.id == id)),
        }
    }

    fn matching_session(&mut self, id: &str) -> Option<&mut ActiveSession> {
        let id = parse_id(id)?;
        self.session.as_mut().filter(|s| s.state.id == id)
    }

    fn build_active_session(&self, id: u64, offer: &Incoming, control: bool) -> ActiveSession {
        #[cfg(windows)]
        let (cap_w, cap_h) = match offer.resolution.as_deref() {
            Some("native") => (
                nyadesk_core::encode::h264::MAX_WIDTH,
                nyadesk_core::encode::h264::MAX_HEIGHT,
            ),
            Some("1080p") => (1920, 1080),
            Some("720p") => (1280, 720),
            Some("540p") => (960, 540),
            // "auto" caps to 1080P class (1920x1200 supports both 16:9 and 16:10)
            // matching UU Remote "1080P auto" for high FPS on 2.5K/4K monitors.
            _ => (1920, 1200),
        };
        #[cfg(windows)]
        let options = CaptureOptions {
            fps: self.cli.fps.or(offer.fps).unwrap_or(self.options.fps).clamp(1, 240),
            bitrate_bps: self
                .cli
                .bitrate_kbps
                .or(offer.bitrate_kbps)
                .unwrap_or(self.options.bitrate_bps / 1000)
                .clamp(1, 500_000)
                * 1000,
            max_width: cap_w,
            max_height: cap_h,
            codec: match offer.codec.as_deref() {
                Some("hevc") => nyadesk_core::encode::h264::Codec::Hevc,
                _ => self.options.codec,
            },
            screen: 0,
        };
        tracing::info!(session_id = id, from_device_id = ?offer.from_device_id, control, "authorizing incoming session");
        #[cfg(windows)]
        tracing::info!(session_id = id, fps = options.fps, bitrate_bps = options.bitrate_bps, "session capture quality");
        #[cfg(windows)]
        let (live_options, _) = watch::channel(options);
        #[cfg(windows)]
        let (net_feedback, _) = watch::channel(crate::capture::NetFeedback::default());
        ActiveSession {
            state: Session::new(id, control),
            deadline: Instant::now() + Duration::from_secs(60),
            #[cfg(windows)]
            clock: Arc::new(crate::capture::Clock::default()),
            #[cfg(windows)]
            options,
            #[cfg(windows)]
            live_options,
            #[cfg(windows)]
            net_feedback,
            #[cfg(windows)]
            net_feedback_seq: 0,
            #[cfg(windows)]
            relay_quality_applied: false,
            lock_on_disconnect: false,
            #[cfg(windows)]
            last_clipboard_hash: None,
            #[cfg(windows)]
            last_clipboard_seq: clipboard_sequence_number(),
        }
    }

    async fn incoming(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        offer: Incoming,
    ) -> Result<()> {
        let Some(id) = parse_id(&offer.session_id) else {
            tracing::debug!("discarding offer with invalid session ID");
            return Ok(());
        };
        if self.session.as_ref().is_some_and(|s| s.state.id == id)
            || self
                .pending_offer
                .as_ref()
                .and_then(|o| parse_id(&o.session_id))
                == Some(id)
        {
            return Ok(());
        }
        // CLI flags are explicit overrides; otherwise follow the net daemon's
        // policy (set from the UI's "allow remote assistance" switches).
        let auto_accept = self.cli.auto_accept || offer.auto_accept;
        let reason = if self.session.is_some() || self.pending_offer.is_some() {
            Some("host already has an incoming session")
        } else if !cfg!(windows) {
            Some("desktop capture unavailable on this platform")
        } else if offer.from_device_id.is_empty()
            || offer.fingerprint.len() != 64
            || !offer.fingerprint.bytes().all(|b| b.is_ascii_hexdigit())
        {
            Some("invalid peer identity")
        } else if !offer.requires_approval && !auto_accept {
            Some("automatic acceptance is disabled")
        } else {
            None
        };
        if let Some(reason) = reason {
            tracing::info!(session_id = id, reason, "rejecting incoming session");
            return ipc::send_json(writer, json!({"id":format!("reject-{id}"),"method":"session.reject","params":{"session_id":offer.session_id,"reason":reason}})).await;
        }
        if offer.requires_approval {
            tracing::info!(
                session_id = id,
                from_device_id = ?offer.from_device_id,
                "awaiting manual UI approval for incoming session"
            );
            self.pending_offer = Some(offer);
            return Ok(());
        }
        let control = match self.cli.mode {
            Some(Mode::View) => false,
            Some(Mode::Control) | Some(Mode::Auto) => true,
            None => offer.allow_control,
        };
        self.session = Some(self.build_active_session(id, &offer, control));
        ipc::send_json(writer, json!({"id":format!("accept-{id}"),"method":"session.accept","params":{"session_id":offer.session_id,"allow":{"view":true,"control":control}}})).await
    }

    async fn approved(&mut self, approved: SessionApproved) {
        let Some(id) = parse_id(&approved.session_id) else {
            tracing::debug!("discarding session.approved with invalid session ID");
            return;
        };
        let matches_pending = self
            .pending_offer
            .as_ref()
            .and_then(|o| parse_id(&o.session_id))
            == Some(id);
        if !matches_pending {
            tracing::debug!(session_id = id, "ignoring session.approved without matching pending offer");
            return;
        }
        let Some(offer) = self.pending_offer.take() else {
            return;
        };
        if self.session.is_some() {
            tracing::warn!(session_id = id, "ignoring session.approved while another session is active");
            return;
        }
        if !approved.allow.view {
            tracing::info!(session_id = id, "ignoring session.approved without view permission");
            return;
        }
        let control = match self.cli.mode {
            Some(Mode::View) => false,
            _ => approved.allow.control,
        };
        let mut active = self.build_active_session(id, &offer, control);
        // `nyadesk-net` already accepted the session on behalf of the UI.
        active.state.accept_reply(true);
        self.session = Some(active);
        self.apply_permission().await;
    }

    fn apply_input_event(&mut self, event: Event) {
        let dry_run = self.cli.dry_run_input;
        let inject = |event| {
            if dry_run {
                tracing::info!(?event, "input event (dry run)");
                Ok(())
            } else {
                input::inject(event)
            }
        };
        if let Err(error) = self.inputs.apply(event, inject) {
            tracing::debug!(%error, "discarding input event");
        }
    }

    /// Processes an incoming `INPUT` frame and immediately coalesces any
    /// back-to-back queued `MouseMove` events in `inbox` so high-rate mouse
    /// bursts never back up the control pipe or delay clicks/keys.
    fn handle_input_burst(
        &mut self,
        first_payload: Vec<u8>,
        inbox: &mut mpsc::Receiver<(u8, Vec<u8>)>,
        pending_control: &mut VecDeque<Vec<u8>>,
    ) {
        let Some(active_id) = self
            .session
            .as_ref()
            .filter(|s| s.state.effective().control)
            .map(|s| s.state.id)
        else {
            return;
        };

        let mut pending_move: Option<Event> = None;
        let mut current = Some((INPUT, first_payload));
        let mut drained = 0usize;

        while let Some((kind, payload)) = current {
            match kind {
                INPUT => {
                    if let Ok(frame) = serde_json::from_slice::<InputFrame>(&payload)
                        && parse_id(&frame.session_id) == Some(active_id)
                    {
                        match frame.event {
                            ev @ Event::MouseMove { .. } => {
                                pending_move = Some(ev);
                            }
                            ev => {
                                if let Some(mv) = pending_move.take() {
                                    self.apply_input_event(mv);
                                }
                                self.apply_input_event(ev);
                            }
                        }
                    }
                }
                CONTROL => {
                    pending_control.push_back(payload);
                    break;
                }
                _ => tracing::debug!(kind, "discarding unexpected IPC frame"),
            }
            drained += 1;
            if drained >= 64 {
                break;
            }
            current = inbox.try_recv().ok();
        }

        if let Some(mv) = pending_move.take() {
            self.apply_input_event(mv);
        }
    }

    async fn handle_remote_control(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        data: &Value,
    ) -> Result<()> {
        let Some(sid) = data.get("session_id").and_then(Value::as_str) else {
            return Ok(());
        };
        let Some(action) = data.get("action").and_then(Value::as_str) else {
            return Ok(());
        };
        let sid_owned = sid.to_owned();
        let Some(session) = self.matching_session(&sid_owned) else {
            return Ok(());
        };
        match action {
            "quality" => {
                #[cfg(windows)]
                {
                    let mut next = *session.live_options.borrow();
                    if let Some(fps) = data.get("fps").and_then(Value::as_u64) {
                        next.fps = (fps as u32).clamp(1, 240);
                    }
                    if let Some(kbps) = data.get("bitrate_kbps").and_then(Value::as_u64) {
                        next.bitrate_bps = (kbps as u32).clamp(200, 500_000) * 1000;
                    }
                    if let Some(res) = data.get("resolution").and_then(Value::as_str) {
                        let (w, h) = match res {
                            "native" => (
                                nyadesk_core::encode::h264::MAX_WIDTH,
                                nyadesk_core::encode::h264::MAX_HEIGHT,
                            ),
                            "1080p" => (1920, 1080),
                            "720p" => (1280, 720),
                            "540p" => (960, 540),
                            _ => (1920, 1200),
                        };
                        next.max_width = w;
                        next.max_height = h;
                    }
                    if let Some(codec) = data.get("codec").and_then(Value::as_str) {
                        next.codec = match codec {
                            "hevc" => nyadesk_core::encode::h264::Codec::Hevc,
                            _ => nyadesk_core::encode::h264::Codec::H264,
                        };
                    }
                    session.options = next;
                    session.live_options.send_replace(next);
                }
            }
            "screen" => {
                #[cfg(windows)]
                {
                    let monitors =
                        tokio::task::spawn_blocking(nyadesk_core::capture::list_monitors)
                            .await
                            .unwrap_or_default();
                    update_input_monitors(&monitors);
                    let count = monitors.len().max(1) as u8;
                    if let Some(session) = self.matching_session(&sid_owned) {
                        let mut next = *session.live_options.borrow();
                        if let Some(idx) = data.get("index").and_then(Value::as_u64) {
                            next.screen = (idx as u8) % count;
                        } else if data.get("next").and_then(Value::as_bool).unwrap_or(false) {
                            next.screen = (next.screen + 1) % count;
                        }
                        session.options = next;
                        session.live_options.send_replace(next);
                    }
                }
            }
            "list_monitors" => {
                #[cfg(windows)]
                {
                    let current = session.options.screen;
                    let raw_monitors =
                        tokio::task::spawn_blocking(nyadesk_core::capture::list_monitors)
                            .await
                            .unwrap_or_default();
                    update_input_monitors(&raw_monitors);
                    let monitors: Vec<Value> = raw_monitors
                        .into_iter()
                        .map(|m| {
                            json!({
                                "index": m.index,
                                "name": m.name,
                                "width": m.width,
                                "height": m.height,
                                "primary": m.primary,
                            })
                        })
                        .collect();
                    let _ = ipc::send_json(
                        writer,
                        json!({
                            "id": format!("ctrl-mon-{}", sid_owned),
                            "method": "session.control",
                            "params": {
                                "session_id": sid_owned,
                                "action": "monitors",
                                "current": current,
                                "monitors": monitors,
                            }
                        }),
                    )
                    .await;
                }
            }
            "force_idr" => {
                #[cfg(windows)]
                if let Some(worker) = &self.capture {
                    worker.queue.request_idr();
                }
            }
            "lock_on_disconnect" => {
                session.lock_on_disconnect = data
                    .get("enabled")
                    .and_then(Value::as_bool)
                    .unwrap_or(false);
            }
            "lock_screen" => {
                #[cfg(windows)]
                {
                    lock_workstation();
                }
            }
            "monitor_power" => {
                #[cfg(windows)]
                {
                    let off = data.get("off").and_then(Value::as_bool).unwrap_or(false);
                    set_monitor_power(off);
                }
            }
            "clipboard" => {
                #[cfg(windows)]
                if session.state.effective().control {
                    if let Some(text) = data.get("text").and_then(Value::as_str) {
                        if !text.is_empty() && text.len() <= MAX_CLIPBOARD_BYTES {
                            let hash = hash_clipboard_text(text);
                            // Record hash optimistically to prevent echo loops,
                            // and perform blocking OpenClipboard/sleep off the async loop.
                            session.last_clipboard_hash = Some(hash);
                            let owned = text.to_owned();
                            tokio::task::spawn_blocking(move || {
                                let _ = set_clipboard_text(&owned);
                            });
                        }
                    }
                }
            }
            _ => {}
        }
        let _ = writer;
        Ok(())
    }

    async fn apply_permission(&mut self) {
        let Some(session) = &self.session else {
            return;
        };
        let permission = session.state.effective();
        if !permission.control {
            self.inputs.release(input::inject);
        }
        if !permission.view {
            self.stop_capture().await;
        } else if self.capture.is_none() {
            #[cfg(windows)]
            {
                let queue = Arc::new(Queue::new());
                let (id, options, live_rx, net_fb_rx, clock) = (
                    session.state.id,
                    session.options,
                    session.live_options.subscribe(),
                    session.net_feedback.subscribe(),
                    session.clock.clone(),
                );
                // Populate multi-monitor desktop rectangles off the async loop
                // so secondary-screen mouse coordinates map accurately immediately.
                tokio::task::spawn_blocking(|| {
                    let monitors = nyadesk_core::capture::list_monitors();
                    update_input_monitors(&monitors);
                });
                let producer = queue.clone();
                let stats_tx = self.stats_tx.clone();
                let task = tokio::task::spawn_blocking(move || {
                    crate::capture::stream(
                        id,
                        options,
                        live_rx,
                        net_fb_rx,
                        producer,
                        clock,
                        Some(stats_tx),
                    )
                });
                self.active_queue.send_replace(Some(queue.clone()));
                self.capture = Some(CaptureWorker { queue, task });
            }
        }
    }

    async fn stop_capture(&mut self) {
        if let Some(worker) = &mut self.capture {
            worker.queue.close();
            self.active_queue.send_replace(None);
            if let Err(error) = (&mut worker.task).await {
                tracing::warn!(%error, "capture worker join failed");
            }
            self.capture.take();
        }
    }

    async fn teardown(&mut self) -> Option<u64> {
        self.pending_offer = None;
        let prev = self.session.take();
        let lock_after = prev.as_ref().is_some_and(|s| s.lock_on_disconnect);
        let id = prev.map(|s| s.state.id);
        self.inputs.release(input::inject);
        self.stop_capture().await;
        #[cfg(windows)]
        if lock_after {
            lock_workstation();
        }
        id
    }

    async fn close_session(&mut self, writer: &mut (impl AsyncWrite + Unpin)) -> Result<()> {
        if let Some(id) = self.teardown().await {
            ipc::send_json(writer, json!({"id":format!("close-{id}"),"method":"session.close","params":{"session_id":id.to_string()}})).await?;
        }
        Ok(())
    }
}

async fn wait_deadline(deadline: Option<Instant>) {
    match deadline {
        Some(deadline) => tokio::time::sleep_until(deadline).await,
        None => pending().await,
    }
}

#[cfg(windows)]
fn update_input_monitors(monitors: &[nyadesk_core::capture::MonitorInfo]) {
    let rects = monitors
        .iter()
        .map(|m| input::MonitorRect {
            left: m.left,
            top: m.top,
            width: m.width,
            height: m.height,
        })
        .collect();
    input::set_monitors(rects);
}

#[cfg(windows)]
fn lock_workstation() {
    #[link(name = "user32")]
    unsafe extern "system" {
        fn LockWorkStation() -> i32;
    }
    let _ = unsafe { LockWorkStation() };
}

#[cfg(windows)]
fn set_monitor_power(off: bool) {
    use windows::Win32::Foundation::{LPARAM, WPARAM};
    use windows::Win32::UI::WindowsAndMessaging::{
        HWND_BROADCAST, PostMessageW, SC_MONITORPOWER, WM_SYSCOMMAND,
    };
    let state: isize = if off { 2 } else { -1 };
    let _ = unsafe {
        PostMessageW(
            Some(HWND_BROADCAST),
            WM_SYSCOMMAND,
            WPARAM(SC_MONITORPOWER as usize),
            LPARAM(state),
        )
    };
}

#[cfg(windows)]
const MAX_CLIPBOARD_BYTES: usize = 64 * 1024;

#[cfg(windows)]
const CF_UNICODETEXT: u32 = 13;

#[cfg(windows)]
const GMEM_MOVEABLE: u32 = 0x0002;

#[cfg(windows)]
#[link(name = "user32")]
unsafe extern "system" {
    fn GetClipboardSequenceNumber() -> u32;
    fn OpenClipboard(hWndNewOwner: *mut std::ffi::c_void) -> i32;
    fn CloseClipboard() -> i32;
    fn EmptyClipboard() -> i32;
    fn IsClipboardFormatAvailable(format: u32) -> i32;
    fn GetClipboardData(uFormat: u32) -> *mut std::ffi::c_void;
    fn SetClipboardData(uFormat: u32, hMem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
}

#[cfg(windows)]
#[link(name = "kernel32")]
unsafe extern "system" {
    fn GlobalAlloc(uFlags: u32, dwBytes: usize) -> *mut std::ffi::c_void;
    fn GlobalFree(hMem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
    fn GlobalLock(hMem: *mut std::ffi::c_void) -> *mut std::ffi::c_void;
    fn GlobalUnlock(hMem: *mut std::ffi::c_void) -> i32;
    fn GlobalSize(hMem: *mut std::ffi::c_void) -> usize;
}

#[cfg(windows)]
struct ClipboardGuard;

#[cfg(windows)]
impl Drop for ClipboardGuard {
    fn drop(&mut self) {
        let _ = unsafe { CloseClipboard() };
    }
}

#[cfg(windows)]
struct GlobalLockGuard(*mut std::ffi::c_void);

#[cfg(windows)]
impl Drop for GlobalLockGuard {
    fn drop(&mut self) {
        let _ = unsafe { GlobalUnlock(self.0) };
    }
}

#[cfg(windows)]
fn hash_clipboard_text(text: &str) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for &b in text.as_bytes() {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    hash
}

#[cfg(windows)]
fn clipboard_sequence_number() -> u32 {
    unsafe { GetClipboardSequenceNumber() }
}

#[cfg(windows)]
fn decode_clipboard_utf16(slice: &[u16], more_units_in_handle: bool) -> Option<String> {
    let units = match slice.iter().position(|&c| c == 0) {
        Some(pos) => &slice[..pos],
        None if more_units_in_handle => return None,
        None => slice,
    };
    if units.is_empty() {
        return None;
    }
    let text = String::from_utf16_lossy(units);
    if text.is_empty() || text.len() > MAX_CLIPBOARD_BYTES {
        return None;
    }
    Some(text)
}

/// Reads `CF_UNICODETEXT` from the Windows clipboard (capped at 64 KiB UTF-8).
/// Returns `Err(())` only if `OpenClipboard` failed transiently because another
/// application currently holds the clipboard lock.
#[cfg(windows)]
fn read_clipboard_text() -> std::result::Result<Option<String>, ()> {
    unsafe {
        if IsClipboardFormatAvailable(CF_UNICODETEXT) == 0 {
            return Ok(None);
        }
        if OpenClipboard(std::ptr::null_mut()) == 0 {
            return Err(());
        }
        let _guard = ClipboardGuard;
        let handle = GetClipboardData(CF_UNICODETEXT);
        if handle.is_null() {
            return Ok(None);
        }
        let byte_len = GlobalSize(handle);
        if byte_len < 2 {
            return Ok(None);
        }
        let ptr = GlobalLock(handle) as *const u16;
        if ptr.is_null() {
            return Ok(None);
        }
        let _lock = GlobalLockGuard(handle);
        let total_units = byte_len / 2;
        let max_scan = MAX_CLIPBOARD_BYTES + 1;
        let scan_len = total_units.min(max_scan);
        let slice = std::slice::from_raw_parts(ptr, scan_len);
        Ok(decode_clipboard_utf16(slice, total_units > scan_len))
    }
}

#[cfg(windows)]
fn set_clipboard_text(text: &str) -> bool {
    if text.is_empty() || text.len() > MAX_CLIPBOARD_BYTES {
        return false;
    }
    let utf16: Vec<u16> = text.encode_utf16().chain(std::iter::once(0)).collect();
    let Some(byte_len) = utf16.len().checked_mul(std::mem::size_of::<u16>()) else {
        return false;
    };
    unsafe {
        let mut opened = false;
        for attempt in 0..3 {
            if OpenClipboard(std::ptr::null_mut()) != 0 {
                opened = true;
                break;
            }
            if attempt < 2 {
                std::thread::sleep(Duration::from_millis(2));
            }
        }
        if !opened {
            return false;
        }
        let _guard = ClipboardGuard;
        if EmptyClipboard() == 0 {
            return false;
        }
        let hmem = GlobalAlloc(GMEM_MOVEABLE, byte_len);
        if hmem.is_null() {
            return false;
        }
        let dst = GlobalLock(hmem) as *mut u16;
        if dst.is_null() {
            let _ = GlobalFree(hmem);
            return false;
        }
        std::ptr::copy_nonoverlapping(utf16.as_ptr(), dst, utf16.len());
        let _ = GlobalUnlock(hmem);
        if SetClipboardData(CF_UNICODETEXT, hmem).is_null() {
            let _ = GlobalFree(hmem);
            return false;
        }
        true
    }
}

#[cfg(all(windows, test))]
mod windows_tests;

#[cfg(all(windows, test))]
mod approval_tests {
    use clap::Parser;
    use serde_json::json;

    use super::*;

    fn test_host<'a>(cli: &'a Cli) -> Host<'a> {
        let (active_queue, _queue_rx) = watch::channel(None);
        let (stats_tx, _stats_rx) = mpsc::channel(8);
        Host {
            cli,
            options: CaptureOptions {
                fps: 60,
                bitrate_bps: 8_000_000,
                max_width: 1920,
                max_height: 1200,
                codec: nyadesk_core::encode::h264::Codec::H264,
                screen: 0,
            },
            session: None,
            pending_offer: None,
            capture: None,
            inputs: InputState::default(),
            active_queue,
            stats_tx,
        }
    }

    fn offer_event(session_id: &str, auto_accept: bool, requires_approval: bool) -> Vec<u8> {
        serde_json::to_vec(&json!({
            "event": "session.incoming",
            "data": {
                "session_id": session_id,
                "from_device_id": "CTRL12345",
                "fingerprint": "a".repeat(64),
                "auto_accept": auto_accept,
                "requires_approval": requires_approval,
                "allow_control": true,
            }
        }))
        .unwrap()
    }

    #[tokio::test]
    async fn manual_approval_waits_for_session_approved_and_activates() {
        // Even with --auto-accept on CLI, requires_approval=true must wait for UI approval.
        let cli = Cli::try_parse_from(["nyadesk-host", "--auto-accept"]).unwrap();
        let mut host = test_host(&cli);
        let (mut writer, mut reader) = tokio::io::duplex(4096);

        let payload = offer_event("100", false, true);
        assert!(!host.control_message(&mut writer, &payload).await.unwrap());
        assert!(host.session.is_none());
        assert!(host.pending_offer.is_some());

        // Second concurrent offer must be rejected while pending_offer is held.
        let second = offer_event("101", true, false);
        assert!(!host.control_message(&mut writer, &second).await.unwrap());
        let (kind, frame) = ipc::read_frame(&mut reader).await.unwrap().unwrap();
        assert_eq!(kind, CONTROL);
        let msg: Value = serde_json::from_slice(&frame).unwrap();
        assert_eq!(msg["method"], "session.reject");
        assert_eq!(msg["params"]["session_id"], "101");

        // UI approves session 100 with control=true.
        let approved = serde_json::to_vec(&json!({
            "event": "session.approved",
            "data": {
                "session_id": "100",
                "allow": {"view": true, "control": true}
            }
        }))
        .unwrap();
        assert!(!host.control_message(&mut writer, &approved).await.unwrap());
        assert!(host.pending_offer.is_none());
        let active = host.session.as_mut().expect("session should be active");
        assert_eq!(active.state.id, 100);
        // accept_reply(true) was already called; once connected + permission arrives, control is enabled.
        assert!(active.state.state(RemoteState::Connected));
        active.state.update_permission(Permission {
            view: true,
            control: true,
        });
        assert_eq!(
            active.state.effective(),
            Permission {
                view: true,
                control: true
            }
        );
    }

    #[tokio::test]
    async fn manual_approval_respects_view_only_and_cli_mode_cap() {
        let cli = Cli::try_parse_from(["nyadesk-host", "--mode", "view"]).unwrap();
        let mut host = test_host(&cli);
        let (mut writer, _reader) = tokio::io::duplex(4096);

        let payload = offer_event("200", false, true);
        host.control_message(&mut writer, &payload).await.unwrap();
        let approved = serde_json::to_vec(&json!({
            "event": "session.approved",
            "data": {
                "session_id": "200",
                "allow": {"view": true, "control": true}
            }
        }))
        .unwrap();
        host.control_message(&mut writer, &approved).await.unwrap();

        let active = host.session.as_mut().expect("session should be active");
        assert!(active.state.state(RemoteState::Connected));
        active.state.update_permission(Permission {
            view: true,
            control: true,
        });
        assert_eq!(
            active.state.effective(),
            Permission {
                view: true,
                control: false
            }
        );
    }

    #[tokio::test]
    async fn pending_offer_cleared_on_failed_or_closed_state() {
        let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
        let mut host = test_host(&cli);
        let (mut writer, _reader) = tokio::io::duplex(4096);

        let payload = offer_event("300", false, true);
        host.control_message(&mut writer, &payload).await.unwrap();
        assert!(host.pending_offer.is_some());

        let failed = serde_json::to_vec(&json!({
            "event": "session.state",
            "data": {"session_id": "300", "state": "failed"}
        }))
        .unwrap();
        host.control_message(&mut writer, &failed).await.unwrap();
        assert!(host.pending_offer.is_none());

        // Subsequent offer is accepted as a new pending offer.
        let payload2 = offer_event("301", false, true);
        host.control_message(&mut writer, &payload2).await.unwrap();
        assert_eq!(
            host.pending_offer.as_ref().map(|o| o.session_id.as_str()),
            Some("301")
        );
        host.teardown().await;
        assert!(host.pending_offer.is_none());
    }

    #[tokio::test]
    async fn auto_accept_without_requires_approval_sends_session_accept_immediately() {
        let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
        let mut host = test_host(&cli);
        let (mut writer, mut reader) = tokio::io::duplex(4096);

        let payload = offer_event("400", true, false);
        host.control_message(&mut writer, &payload).await.unwrap();
        assert!(host.pending_offer.is_none());
        assert_eq!(host.session.as_ref().map(|s| s.state.id), Some(400));

        let (kind, frame) = ipc::read_frame(&mut reader).await.unwrap().unwrap();
        assert_eq!(kind, CONTROL);
        let msg: Value = serde_json::from_slice(&frame).unwrap();
        assert_eq!(msg["method"], "session.accept");
        assert_eq!(msg["params"]["session_id"], "400");
        assert_eq!(msg["params"]["allow"], json!({"view": true, "control": true}));
    }

    #[test]
    fn clipboard_utf16_decode_and_size_cap() {
        let sample = "NyaDesk 剪贴板测试 123";
        let mut units: Vec<u16> = sample.encode_utf16().chain(std::iter::once(0)).collect();
        units.extend_from_slice(&[0x41, 0x42]); // trailing garbage after NUL
        assert_eq!(
            decode_clipboard_utf16(&units, false).as_deref(),
            Some(sample)
        );
        assert_eq!(decode_clipboard_utf16(&[0], false), None);
        assert_eq!(decode_clipboard_utf16(&[], false), None);

        // Truncated scan without NUL (indicates >64 KiB text) must be rejected.
        let exact_cap: Vec<u16> = vec![b'a' as u16; MAX_CLIPBOARD_BYTES];
        assert_eq!(
            decode_clipboard_utf16(&exact_cap, false).map(|s| s.len()),
            Some(MAX_CLIPBOARD_BYTES)
        );
        assert_eq!(decode_clipboard_utf16(&exact_cap, true), None);

        let over_cap: Vec<u16> = vec![b'a' as u16; MAX_CLIPBOARD_BYTES + 1];
        assert_eq!(decode_clipboard_utf16(&over_cap, false), None);

        // Hash distinguishes different texts and is deterministic.
        assert_eq!(hash_clipboard_text(sample), hash_clipboard_text(sample));
        assert_ne!(hash_clipboard_text("abc"), hash_clipboard_text("abd"));
    }

    #[tokio::test]
    async fn relay_session_caps_initial_capture_quality_only_once() {
        let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
        let mut host = test_host(&cli);
        let (mut writer, _reader) = tokio::io::duplex(4096);

        let offer = offer_event("600", true, false);
        host.control_message(&mut writer, &offer).await.unwrap();
        let active = host.session.as_ref().expect("session active");
        assert_eq!(active.options.fps, 60);
        assert_eq!(active.options.bitrate_bps, 8_000_000);
        assert_eq!((active.options.max_width, active.options.max_height), (1920, 1200));

        let connected = serde_json::to_vec(&json!({
            "event": "session.state",
            "data": {"session_id": "600", "state": "connected", "transport": "relay"}
        }))
        .unwrap();
        host.control_message(&mut writer, &connected).await.unwrap();

        let active = host.session.as_ref().expect("session active");
        assert_eq!(active.options.fps, 30);
        assert_eq!(active.options.bitrate_bps, 1_200_000);
        assert_eq!((active.options.max_width, active.options.max_height), (1280, 720));
        assert_eq!(active.live_options.borrow().bitrate_bps, 1_200_000);

        // A later UI quality choice must not be clobbered by repeated state.
        let mut chosen = *active.live_options.borrow();
        chosen.fps = 60;
        chosen.bitrate_bps = 4_000_000;
        active.live_options.send_replace(chosen);
        host.control_message(&mut writer, &connected).await.unwrap();
        let active = host.session.as_ref().expect("session active");
        assert_eq!(active.live_options.borrow().fps, 60);
        assert_eq!(active.live_options.borrow().bitrate_bps, 4_000_000);

        // Direct QUIC sessions keep the user's quality untouched.
        let (mut writer2, _reader2) = tokio::io::duplex(4096);
        let mut host2 = test_host(&cli);
        let offer2 = offer_event("601", true, false);
        host2.control_message(&mut writer2, &offer2).await.unwrap();
        let quic = serde_json::to_vec(&json!({
            "event": "session.state",
            "data": {"session_id": "601", "state": "connected", "transport": "quic"}
        }))
        .unwrap();
        host2.control_message(&mut writer2, &quic).await.unwrap();
        let active = host2.session.as_ref().expect("session active");
        assert_eq!(active.options.fps, 60);
        assert_eq!(active.options.bitrate_bps, 8_000_000);
    }

    #[tokio::test]
    async fn parses_float_net_feedback_and_updates_channel() {
        let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
        let mut host = test_host(&cli);
        let (mut writer, _reader) = tokio::io::duplex(4096);

        let offer = offer_event("500", true, false);
        host.control_message(&mut writer, &offer).await.unwrap();
        let fb_rx = host
            .session
            .as_ref()
            .expect("session active")
            .net_feedback
            .subscribe();

        // Exact wire shape emitted by nyadesk-net (float rtt_ms/write_ms + cumulative dropped).
        let payload = br#"{"event":"session.net_feedback","data":{"session_id":"500","rtt_ms":12.5,"write_ms":0.4,"video_queue_len":2,"dropped":3,"congested":false}}"#;
        assert!(!host.control_message(&mut writer, payload).await.unwrap());

        let got = *fb_rx.borrow();
        assert_eq!(got.seq, 1);
        assert!((got.rtt_ms - 12.5).abs() < 1e-6);
        assert!((got.write_ms - 0.4).abs() < 1e-6);
        assert_eq!(got.video_queue_len, 2);
        assert_eq!(got.dropped, 3);
        assert!(!got.congested);
    }
}

async fn wait_capture(worker: &mut Option<CaptureWorker>) -> Result<()> {
    match worker {
        Some(worker) => (&mut worker.task).await.context("join capture worker")?,
        None => pending().await,
    }
}
