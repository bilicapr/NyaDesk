use std::collections::VecDeque;
use std::future::{Future, pending};
use std::sync::Arc;
use std::time::Duration;

use anyhow::{Context, Result, bail};
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, BufReader};
use tokio::sync::{mpsc, watch};
use tokio::time::Instant;

use crate::input::InputState;
use crate::ipc::{self, CONTROL, INPUT, Response};
use crate::media::{self, Queue};
use crate::session::Session;
use crate::{CaptureOptions, Cli};

mod capture_worker;
mod clipboard;
#[cfg(windows)]
mod desktop;
mod lifecycle;
mod remote_control;

#[cfg(all(windows, test))]
mod approval_tests;
#[cfg(all(windows, test))]
mod windows_tests;

use self::capture_worker::{CaptureWorker, wait_capture};
use self::clipboard::ClipboardPoller;
use self::lifecycle::Incoming;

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
    clipboard: clipboard::ClipboardState,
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
        let mut clipboard = ClipboardPoller::new();
        let mut pending_control: VecDeque<Vec<u8>> = VecDeque::new();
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
                Some(read) = clipboard.reads.recv() => {
                    clipboard.finish_read(writer, self.session.as_mut(), read).await;
                }
                _ = clipboard.tick.tick(), if poll_clipboard => {
                    clipboard.poll(self.session.as_ref());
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
                "session.incoming" => self.incoming(writer, data).await?,
                "session.approved" => self.approved(data).await,
                "session.state" => self.session_state(data).await,
                "session.permission" => self.session_permission(data).await,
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

async fn wait_deadline(deadline: Option<Instant>) {
    match deadline {
        Some(deadline) => tokio::time::sleep_until(deadline).await,
        None => pending().await,
    }
}
