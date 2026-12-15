use std::future::pending;
use std::sync::Arc;

use anyhow::{Context, Result};
#[cfg(windows)]
use serde::Deserialize;
#[cfg(windows)]
use serde_json::Value;
#[cfg(windows)]
use tokio::sync::mpsc;
use tokio::sync::watch;
use tokio::task::JoinHandle;

use crate::media::Queue;

#[cfg(any(windows, target_os = "linux", target_os = "macos"))]
use super::ActiveSession;
use super::Host;
#[cfg(windows)]
use super::desktop::update_input_monitors;

/// Upper bound for stopping the system-audio worker during teardown. The
/// capture thread itself gives up after `AUDIO_STOP_TIMEOUT` and is detached if
/// a WASAPI call is wedged; the async side has a small grace period on top so
/// `stop_capture` can never hang on the audio path.
const AUDIO_STOP_TIMEOUT: std::time::Duration = std::time::Duration::from_millis(750);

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

#[cfg(windows)]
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
    /// "relay" when the session rides the Cloudflare relay. Absent on older
    /// `nyadesk-net` builds, which keeps the pre-existing LAN thresholds.
    #[serde(default)]
    transport: String,
}

pub(super) struct CaptureWorker {
    queue: Arc<Queue>,
    task: JoinHandle<Result<()>>,
}

impl CaptureWorker {
    #[cfg(windows)]
    pub(super) fn start(
        session: &ActiveSession,
        active_queue: &watch::Sender<Option<Arc<Queue>>>,
        stats_tx: &mpsc::Sender<Value>,
    ) -> Self {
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
        let stats_tx = stats_tx.clone();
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
        active_queue.send_replace(Some(queue.clone()));
        Self { queue, task }
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    pub(super) fn start_unix(
        session: &ActiveSession,
        desktop: &mut crate::unix_desktop::Desktop,
        active_queue: &watch::Sender<Option<Arc<Queue>>>,
    ) -> Option<Self> {
        let source = desktop.source.take()?;
        let queue = Arc::new(Queue::new());
        let producer = queue.clone();
        let id = session.state.id;
        let options = session.live_options.subscribe();
        let visible = desktop.video_state();
        let task = tokio::task::spawn_blocking(move || {
            crate::unix_desktop::stream(source, id, options, producer, visible)
        });
        active_queue.send_replace(Some(queue.clone()));
        Some(Self { queue, task })
    }

    pub(super) fn stop(&self, active_queue: &watch::Sender<Option<Arc<Queue>>>) {
        self.queue.close();
        active_queue.send_replace(None);
    }

    #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
    pub(super) fn request_idr(&self) {
        self.queue.request_idr();
    }
}

impl Drop for CaptureWorker {
    fn drop(&mut self) {
        self.queue.close();
    }
}

pub(super) async fn wait_capture(worker: &mut Option<CaptureWorker>) -> Result<()> {
    match worker {
        Some(worker) => (&mut worker.task).await.context("join capture worker")?,
        None => pending().await,
    }
}

#[cfg(windows)]
impl ActiveSession {
    /// Caps the **initial** capture quality once when the session runs over the
    /// relay. Only lowers values: an explicit lower user setting is kept, and
    /// later UI quality commands still apply because this never runs again.
    pub(super) fn apply_relay_quality(&mut self) {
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

impl Host<'_> {
    #[cfg(windows)]
    pub(super) fn net_feedback(&mut self, data: Value) {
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
            session
                .net_feedback
                .send_replace(crate::capture::NetFeedback {
                    rtt_ms,
                    write_ms,
                    video_queue_len: fb.video_queue_len,
                    dropped: fb.dropped,
                    congested: fb.congested,
                    relayed: fb.transport == "relay",
                    seq: session.net_feedback_seq,
                });
        }
    }

    pub(super) async fn stop_capture(&mut self) {
        if let Some(worker) = self.audio.take() {
            // Join the WASAPI thread off the async loop; a wedged audio driver
            // must not stall session teardown or permission updates.
            let join = tokio::task::spawn_blocking(move || worker.stop(AUDIO_STOP_TIMEOUT));
            match tokio::time::timeout(AUDIO_STOP_TIMEOUT + std::time::Duration::from_millis(250), join)
                .await
            {
                Ok(Ok(true)) => {}
                Ok(Ok(false)) => {
                    tracing::warn!("audio capture thread did not stop in time; detaching it")
                }
                Ok(Err(error)) => tracing::warn!(%error, "audio capture stop task failed"),
                Err(_) => {
                    tracing::warn!("audio capture stop task timed out; continuing teardown")
                }
            }
        }
        if let Some(mut worker) = self.capture.take() {
            worker.stop(&self.active_queue);
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            let result =
                tokio::time::timeout(std::time::Duration::from_millis(750), &mut worker.task)
                    .await
                    .context("native capture shutdown timed out")
                    .and_then(|result| result.context("join capture worker"))
                    .and_then(|result| result);
            #[cfg(not(any(target_os = "linux", target_os = "macos")))]
            let result = (&mut worker.task)
                .await
                .context("join capture worker")
                .and_then(|result| result);
            if let Err(error) = result {
                tracing::debug!(%error, "capture worker ended during shutdown");
            }
        }
    }
}
