use std::future::{Future, pending};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite};
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use tokio::time::Instant;

use crate::input::{self, InputFrame, InputState};
use crate::ipc::{self, CONTROL, INPUT, Response};
use crate::media::{self, Queue};
use crate::session::{Permission, RemoteState, Session, parse_id};
use crate::{CaptureOptions, Cli, Mode};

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
    let (mut control_reader, mut control_writer) = tokio::io::split(control);
    let (mut media_reader, mut media_writer) = tokio::io::split(media_stream);
    let (frames, mut inbox) = mpsc::channel(8);
    let (active_queue, queue_rx) = watch::channel(None);
    #[cfg(not(windows))]
    let _ = options;
    let mut host = Host {
        cli,
        #[cfg(windows)]
        options,
        session: None,
        capture: None,
        inputs: InputState::default(),
        active_queue,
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
        result = host.control_loop(&mut control_writer, &mut inbox, shutdown) => {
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
}

struct CaptureWorker {
    queue: Arc<Queue>,
    task: JoinHandle<Result<()>>,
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
    capture: Option<CaptureWorker>,
    inputs: InputState,
    active_queue: watch::Sender<Option<Arc<Queue>>>,
}

#[derive(Deserialize)]
struct Incoming {
    session_id: String,
    from_device_id: String,
    fingerprint: String,
    /// Local policy forwarded by the net daemon (UI switch).
    #[serde(default)]
    auto_accept: bool,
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

fn allow_control_by_default() -> bool {
    true
}

#[derive(Deserialize)]
struct SessionState {
    session_id: String,
    state: RemoteState,
}

#[derive(Deserialize)]
struct SessionPermission {
    session_id: String,
    #[serde(flatten)]
    permission: Permission,
}

impl Host<'_> {
    async fn control_loop(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        inbox: &mut mpsc::Receiver<(u8, Vec<u8>)>,
        shutdown: impl Future<Output = std::io::Result<()>>,
    ) -> Result<()> {
        tokio::pin!(shutdown);
        loop {
            let deadline = self
                .session
                .as_ref()
                .filter(|s| !s.state.ready())
                .map(|s| s.deadline);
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
                        INPUT => self.input_message(&payload),
                        _ => tracing::debug!(kind, "discarding unexpected IPC frame"),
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
                "session.state" => {
                    if let Ok(state) = serde_json::from_value::<SessionState>(data)
                        && let Some(session) = self.matching_session(&state.session_id)
                    {
                        tracing::info!(session_id = session.state.id, state = ?state.state, "session state changed");
                        if session.state.state(state.state) {
                            self.apply_permission().await;
                        } else {
                            self.teardown().await;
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

    async fn incoming(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        offer: Incoming,
    ) -> Result<()> {
        let Some(id) = parse_id(&offer.session_id) else {
            tracing::debug!("discarding offer with invalid session ID");
            return Ok(());
        };
        if self.session.as_ref().is_some_and(|s| s.state.id == id) {
            return Ok(());
        }
        // CLI flags are explicit overrides; otherwise follow the net daemon's
        // policy (set from the UI's "allow remote assistance" switches).
        let auto_accept = self.cli.auto_accept || offer.auto_accept;
        let reason = if !auto_accept {
            Some("automatic acceptance is disabled")
        } else if self.session.is_some() {
            Some("host already has an incoming session")
        } else if !cfg!(windows) {
            Some("desktop capture unavailable on this platform")
        } else if offer.from_device_id.is_empty()
            || offer.fingerprint.len() != 64
            || !offer.fingerprint.bytes().all(|b| b.is_ascii_hexdigit())
        {
            Some("invalid peer identity")
        } else {
            None
        };
        if let Some(reason) = reason {
            tracing::info!(session_id = id, reason, "rejecting incoming session");
            return ipc::send_json(writer, json!({"id":format!("reject-{id}"),"method":"session.reject","params":{"session_id":offer.session_id,"reason":reason}})).await;
        }
        let control = match self.cli.mode {
            Some(Mode::View) => false,
            Some(Mode::Control) | Some(Mode::Auto) => true,
            None => offer.allow_control,
        };
        #[cfg(windows)]
        let (cap_w, cap_h) = match offer.resolution.as_deref() {
            Some("1080p") => (1920, 1080),
            Some("720p") => (1280, 720),
            Some("540p") => (960, 540),
            _ => (self.options.max_width, self.options.max_height),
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
        };
        tracing::info!(session_id = id, from_device_id = ?offer.from_device_id, control, "authorizing incoming session");
        #[cfg(windows)]
        tracing::info!(session_id = id, fps = options.fps, bitrate_bps = options.bitrate_bps, "session capture quality");
        self.session = Some(ActiveSession {
            state: Session::new(id, control),
            deadline: Instant::now() + Duration::from_secs(60),
            #[cfg(windows)]
            clock: Arc::new(crate::capture::Clock::default()),
            #[cfg(windows)]
            options,
        });
        ipc::send_json(writer, json!({"id":format!("accept-{id}"),"method":"session.accept","params":{"session_id":offer.session_id,"allow":{"view":true,"control":control}}})).await
    }

    fn input_message(&mut self, payload: &[u8]) {
        let Some(session) = self
            .session
            .as_ref()
            .filter(|s| s.state.effective().control)
        else {
            return;
        };
        if let Ok(frame) = serde_json::from_slice::<InputFrame>(payload)
            && parse_id(&frame.session_id) == Some(session.state.id)
        {
            let dry_run = self.cli.dry_run_input;
            let inject = |event| {
                if dry_run {
                    tracing::info!(?event, "input event (dry run)");
                    Ok(())
                } else {
                    input::inject(event)
                }
            };
            if let Err(error) = self.inputs.apply(frame.event, inject) {
                tracing::debug!(%error, "discarding input event");
            }
        }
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
                let (id, options, clock) = (session.state.id, session.options, session.clock.clone());
                let producer = queue.clone();
                let task = tokio::task::spawn_blocking(move || {
                    crate::capture::stream(id, options, producer, clock)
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
        let id = self.session.take().map(|s| s.state.id);
        self.inputs.release(input::inject);
        self.stop_capture().await;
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

#[cfg(all(windows, test))]
mod windows_tests;

async fn wait_capture(worker: &mut Option<CaptureWorker>) -> Result<()> {
    match worker {
        Some(worker) => (&mut worker.task).await.context("join capture worker")?,
        None => pending().await,
    }
}
