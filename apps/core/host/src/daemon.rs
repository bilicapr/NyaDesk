use std::collections::VecDeque;
use std::future::{Future, pending};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncWrite, BufReader};
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;

use crate::audio::{AudioPacket, AudioWorker};
use crate::input::InputState;
use crate::ipc::{self, CONTROL, INPUT, Response};
use crate::media::{self, Queue};
use crate::session::Session;
use crate::{CaptureOptions, Cli};

mod capture_worker;
mod clipboard;
#[cfg(windows)]
mod desktop;
#[cfg(not(windows))]
mod desktop {
    pub(super) struct PrivacyHotkey;

    pub(super) fn spawn_privacy_hotkey() -> PrivacyHotkey {
        PrivacyHotkey
    }
}
mod lifecycle;
mod remote_control;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod unix_access;

#[cfg(all(windows, test))]
mod approval_tests;
#[cfg(all(target_os = "linux", test))]
mod unix_tests;
#[cfg(all(windows, test))]
mod windows_tests;

use self::capture_worker::{CaptureWorker, wait_capture};
use self::clipboard::ClipboardPoller;
use self::lifecycle::Incoming;

pub async fn run(cli: &Cli, options: CaptureOptions) -> Result<()> {
    let shutdown = shutdown_signal();
    tokio::pin!(shutdown);
    let (mut control, mut media) = tokio::select! {
        result = establish_on_startup(&cli.profile) => result?,
        result = &mut shutdown => return result.context("handle shutdown signal"),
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
                result = &mut shutdown => return result.context("handle shutdown signal"),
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

async fn shutdown_signal() -> std::io::Result<()> {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let mut terminate = signal(SignalKind::terminate())?;
        tokio::select! {
            result = tokio::signal::ctrl_c() => result,
            _ = terminate.recv() => Ok(()),
        }
    }
    #[cfg(not(unix))]
    tokio::signal::ctrl_c().await
}

type IpcStream = ipc::Connection;

async fn establish_on_startup(profile: &str) -> Result<(IpcStream, IpcStream)> {
    #[cfg(unix)]
    {
        // QProcess starts the host alongside the network daemon. Unlike
        // the Windows pipe connector, Unix connect can fail immediately.
        let deadline = Instant::now() + ipc::IO_TIMEOUT;
        loop {
            match establish(profile).await {
                Err(error) if Instant::now() < deadline => {
                    tracing::debug!(%error, "waiting for network daemon");
                    tokio::time::sleep(Duration::from_millis(100)).await;
                }
                result => return result,
            }
        }
    }
    #[cfg(not(unix))]
    establish(profile).await
}

async fn establish(profile: &str) -> Result<(IpcStream, IpcStream)> {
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
    // Local escape hatch for the remote privacy screen; lives as long as the session.
    let _privacy_hotkey = desktop::spawn_privacy_hotkey();
    let (control_reader, mut control_writer) = tokio::io::split(control);
    let mut control_reader = BufReader::with_capacity(64 * 1024, control_reader);
    let (mut media_reader, mut media_writer) = tokio::io::split(media_stream);
    let (frames, mut inbox) = mpsc::channel(256);
    let (stats_tx, mut stats_rx) = mpsc::channel(16);
    let (active_queue, queue_rx) = watch::channel(None);
    let (audio_tx, audio_rx) = mpsc::channel(crate::audio::QUEUE_FRAMES);
    let (files, mut file_events, file_worker) = crate::file_transfer::spawn();
    #[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
    let _ = options;
    let mut host = Host {
        cli,
        #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
        options,
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        preparation: None,
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        desktop: None,
        session: None,
        pending_offer: None,
        capture: None,
        audio: None,
        audio_tx,
        inputs: InputState::default(),
        active_queue,
        stats_tx,
        files: files.clone(),
    };
    let result = tokio::select! {
        result = forward_control(&mut control_reader, frames) => {
            tracing::debug!("forward_control finished");
            result.context("read control IPC")
        }
        result = media::write_stream(&mut media_writer, queue_rx, audio_rx) => {
            tracing::debug!("media write_stream finished");
            result.context("write media IPC")
        }
        result = media::read_stream(&mut media_reader, files) => {
            tracing::debug!("media read_stream finished");
            result.context("read media IPC")
        }
        result = host.control_loop(&mut control_writer, &mut inbox, &mut stats_rx, &mut file_events, shutdown) => {
            tracing::debug!("control_loop finished");
            result
        }
    };
    host.teardown().await;
    drop(host);
    drop(file_events);
    let _ = file_worker.await;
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
    /// Remote `session.control{action:"audio"}` switch; audio starts enabled.
    audio_enabled: bool,
    #[cfg(windows)]
    clock: Arc<crate::capture::Clock>,
    /// Effective capture quality for this session (CLI override, then the
    /// net daemon's UI setting, then defaults).
    #[cfg(windows)]
    options: CaptureOptions,
    #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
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
    clipboard_sync: clipboard::ClipboardSync,
    #[cfg(windows)]
    clipboard: clipboard::ClipboardState,
    /// `transfer_id` of the single in-flight file transfer, if any.
    file_transfer: Option<String>,
}

struct Host<'a> {
    cli: &'a Cli,
    #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
    options: CaptureOptions,
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    preparation: Option<unix_access::Preparation>,
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    desktop: Option<crate::unix_desktop::Desktop>,
    session: Option<ActiveSession>,
    pending_offer: Option<Incoming>,
    capture: Option<CaptureWorker>,
    audio: Option<AudioWorker>,
    audio_tx: mpsc::Sender<AudioPacket>,
    inputs: InputState,
    active_queue: watch::Sender<Option<Arc<Queue>>>,
    stats_tx: mpsc::Sender<Value>,
    files: crate::file_transfer::Sender,
}

impl Host<'_> {
    async fn control_loop(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        inbox: &mut mpsc::Receiver<(u8, Vec<u8>)>,
        stats_rx: &mut mpsc::Receiver<Value>,
        file_events: &mut mpsc::Receiver<crate::file_transfer::Event>,
        shutdown: impl Future<Output = std::io::Result<()>>,
    ) -> Result<()> {
        tokio::pin!(shutdown);
        let mut stats_seq: u64 = 0;
        let mut clipboard = ClipboardPoller::new();
        let mut pending_control: VecDeque<Vec<u8>> = VecDeque::new();
        let mut files_open = true;
        let mut permission_tick = tokio::time::interval(Duration::from_millis(500));
        permission_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            while let Some(ctrl_payload) = pending_control.pop_front() {
                if self.control_message(writer, &ctrl_payload).await? {
                    return Ok(());
                }
            }
            let deadline = self
                .session
                .as_ref()
                .filter(|s| !s.state.effective().view)
                .map(|s| s.deadline);
            let poll_clipboard = cfg!(windows)
                && self
                    .session
                    .as_ref()
                    .is_some_and(|s| s.state.effective().control && s.clipboard_sync.enabled());
            tokio::select! {
                biased;
                result = &mut shutdown => {
                    result.context("handle shutdown signal")?;
                    tracing::info!("stopping on shutdown signal");
                    return self.close_session(writer).await;
                }
                event = self.wait_background(&mut permission_tick) => match event {
                    Background::CaptureStopped(result) => {
                        self.capture.take();
                        self.active_queue.send_replace(None);
                        tracing::error!(error = ?result, "desktop capture worker stopped");
                        self.close_session(writer).await?;
                    }
                    #[cfg(any(target_os = "linux", target_os = "macos"))]
                    Background::Prepared(result) => self.finish_desktop_preparation(writer, result).await?,
                    #[cfg(any(target_os = "linux", target_os = "macos"))]
                    Background::CheckPermissions => self.check_desktop_permissions(writer).await?,
                },
                () = wait_deadline(deadline) => {
                    tracing::warn!("incoming session timed out");
                    self.close_session(writer).await?;
                }
                event = file_events.recv(), if files_open => match event {
                    Some(event) => self.handle_file_event(writer, event).await?,
                    None => files_open = false,
                },
                frame = inbox.recv() => {
                    let (kind, payload) = frame.context("control IPC disconnected")?;
                    match kind {
                        CONTROL if self.control_message(writer, &payload).await? => return Ok(()),
                        CONTROL => {}
                        INPUT => {
                            let usable = self.handle_input_burst(payload, inbox, &mut pending_control).await;
                            #[cfg(any(target_os = "linux", target_os = "macos"))]
                            if !usable {
                                self.desktop_input_failed(writer).await?;
                            }
                            #[cfg(not(any(target_os = "linux", target_os = "macos")))]
                            let _ = usable;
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
                Some(read) = clipboard.reads.recv() => {
                    clipboard.finish_read(writer, self.session.as_mut(), read).await;
                }
                _ = clipboard.tick.tick(), if poll_clipboard => {
                    clipboard.poll(self.session.as_ref());
                }
            }
        }
    }

    async fn wait_background(&mut self, tick: &mut tokio::time::Interval) -> Background {
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            tokio::select! {
                result = wait_capture(&mut self.capture) => Background::CaptureStopped(result),
                result = unix_access::wait_preparation(&mut self.preparation) => Background::Prepared(result),
                _ = tick.tick(), if self.desktop.is_some() => Background::CheckPermissions,
            }
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        {
            let _ = tick;
            Background::CaptureStopped(wait_capture(&mut self.capture).await)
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
                "session.incoming" => self.incoming(writer, data).await?,
                "session.approved" => self.approved(data).await,
                "session.state" => self.session_state(data).await,
                "session.permission" => self.session_permission(writer, data).await?,
                "session.control" => self.handle_remote_control(writer, &data).await?,
                #[cfg(windows)]
                "session.net_feedback" => self.net_feedback(data),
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
            self.request_reply(reply).await;
        }
        Ok(false)
    }
}

enum Background {
    CaptureStopped(Result<()>),
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    Prepared(Result<(crate::unix_desktop::Desktop, bool)>),
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    CheckPermissions,
}

async fn wait_deadline(deadline: Option<Instant>) {
    match deadline {
        Some(deadline) => tokio::time::sleep_until(deadline).await,
        None => pending().await,
    }
}
