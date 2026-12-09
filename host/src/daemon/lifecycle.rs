#[cfg(windows)]
use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::AsyncWrite;
#[cfg(any(windows, target_os = "linux", target_os = "macos"))]
use tokio::sync::watch;
use tokio::time::Instant;

#[cfg(any(windows, target_os = "linux", target_os = "macos"))]
use crate::CaptureOptions;
use crate::Mode;
#[cfg(windows)]
use crate::input;
use crate::ipc::{self, Response};
use crate::session::{Permission, RemoteState, Session, parse_id};

#[cfg(any(windows, target_os = "linux", target_os = "macos"))]
use super::capture_worker::CaptureWorker;
use super::{ActiveSession, Host};
#[cfg(windows)]
use super::{clipboard::ClipboardState, desktop::lock_workstation};

#[derive(Deserialize)]
pub(super) struct Incoming {
    pub(super) session_id: String,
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
    /// "h264" | "hevc". Only Windows negotiates hardware HEVC.
    #[cfg(windows)]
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

impl Host<'_> {
    pub(super) async fn incoming(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        data: Value,
    ) -> Result<()> {
        let Ok(offer) = serde_json::from_value::<Incoming>(data) else {
            return Ok(());
        };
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
        } else if !cfg!(any(windows, target_os = "linux", target_os = "macos")) {
            Some("desktop capture unavailable on this platform")
        } else if offer.from_device_id.is_empty()
            || offer.fingerprint.len() != 64
            || !offer.fingerprint.bytes().all(|b| b.is_ascii_hexdigit())
        {
            Some("invalid peer identity")
        } else if cfg!(any(target_os = "linux", target_os = "macos")) && !offer.requires_approval {
            Some("local desktop approval is required")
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
        self.accept_session(writer, id, control).await
    }

    pub(super) async fn accept_session(
        &self,
        writer: &mut (impl AsyncWrite + Unpin),
        id: u64,
        control: bool,
    ) -> Result<()> {
        ipc::send_json(
            writer,
            json!({
                "id": format!("accept-{id}"),
                "method": "session.accept",
                "params": {
                    "session_id": id.to_string(),
                    "allow": {"view": true, "control": control},
                },
            }),
        )
        .await
    }

    pub(super) async fn approved(&mut self, data: Value) {
        let Ok(approved) = serde_json::from_value::<SessionApproved>(data) else {
            return;
        };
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
            tracing::debug!(
                session_id = id,
                "ignoring session.approved without matching pending offer"
            );
            return;
        }
        let Some(offer) = self.pending_offer.take() else {
            return;
        };
        if self.session.is_some() {
            tracing::warn!(
                session_id = id,
                "ignoring session.approved while another session is active"
            );
            return;
        }
        if !approved.allow.view {
            tracing::info!(
                session_id = id,
                "ignoring session.approved without view permission"
            );
            return;
        }
        let control = match self.cli.mode {
            Some(Mode::View) => false,
            _ => approved.allow.control,
        };
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        let control = control && offer.allow_control;
        let active = self.build_active_session(id, &offer, control);
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            self.session = Some(active);
            self.prepare_desktop(control);
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        {
            // Windows has already accepted the session on behalf of the UI.
            let mut active = active;
            active.state.accept_reply(true);
            self.session = Some(active);
            self.apply_permission().await;
        }
    }

    fn build_active_session(&self, id: u64, offer: &Incoming, control: bool) -> ActiveSession {
        #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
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
        #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
        let options = CaptureOptions {
            fps: self
                .cli
                .fps
                .or(offer.fps)
                .unwrap_or(self.options.fps)
                .clamp(1, 240),
            bitrate_bps: self
                .cli
                .bitrate_kbps
                .or(offer.bitrate_kbps)
                .unwrap_or(self.options.bitrate_bps / 1000)
                .clamp(1, 500_000)
                * 1000,
            max_width: cap_w,
            max_height: cap_h,
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            codec: nyadesk_core::encode::h264::Codec::H264,
            #[cfg(windows)]
            codec: match offer.codec.as_deref() {
                Some("hevc") => nyadesk_core::encode::h264::Codec::Hevc,
                _ => self.options.codec,
            },
            screen: 0,
        };
        tracing::info!(session_id = id, from_device_id = ?offer.from_device_id, control, "authorizing incoming session");
        #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
        tracing::info!(
            session_id = id,
            fps = options.fps,
            bitrate_bps = options.bitrate_bps,
            "session capture quality"
        );
        #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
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
            #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
            live_options,
            #[cfg(windows)]
            net_feedback,
            #[cfg(windows)]
            net_feedback_seq: 0,
            #[cfg(windows)]
            relay_quality_applied: false,
            lock_on_disconnect: false,
            #[cfg(windows)]
            clipboard: ClipboardState::new(),
        }
    }

    pub(super) async fn session_state(&mut self, data: Value) {
        let Ok(state) = serde_json::from_value::<SessionState>(data) else {
            return;
        };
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

    pub(super) async fn session_permission(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        data: Value,
    ) -> Result<()> {
        if let Ok(update) = serde_json::from_value::<SessionPermission>(data)
            && let Some(session) = self.matching_session(&update.session_id)
        {
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            {
                if !update.permission.view {
                    return self.close_session(writer).await;
                }
                if !update.permission.control {
                    session.state.revoke_control();
                }
            }
            session.state.update_permission(update.permission);
            self.apply_permission().await;
        }
        let _ = writer;
        Ok(())
    }

    pub(super) async fn request_reply(&mut self, reply: Response) {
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

    pub(super) fn matches_close(&self, data: &Value) -> bool {
        match data.get("session_id") {
            None => data.is_null() || data.is_object(),
            Some(id) => id.as_str().and_then(parse_id).is_some_and(|id| {
                self.session.as_ref().is_some_and(|s| s.state.id == id)
                    || self
                        .pending_offer
                        .as_ref()
                        .and_then(|o| parse_id(&o.session_id))
                        == Some(id)
            }),
        }
    }

    pub(super) fn matching_session(&mut self, id: &str) -> Option<&mut ActiveSession> {
        let id = parse_id(id)?;
        self.session.as_mut().filter(|s| s.state.id == id)
    }

    pub(super) async fn apply_permission(&mut self) {
        let Some(session) = &self.session else {
            return;
        };
        let permission = session.state.effective();
        if !permission.control {
            self.release_inputs().await;
        }
        if !permission.view {
            self.stop_capture().await;
        } else if self.capture.is_none() {
            let session = self.session.as_ref().expect("session was checked above");
            #[cfg(windows)]
            {
                self.capture = Some(CaptureWorker::start(
                    session,
                    &self.active_queue,
                    &self.stats_tx,
                ));
            }
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            if let Some(desktop) = &mut self.desktop
                && desktop.access.sharing_active()
                && (!session.state.allows_control() || desktop.access.control_allowed())
            {
                self.capture = CaptureWorker::start_unix(session, desktop, &self.active_queue);
            }
        }
    }

    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    async fn release_inputs(&mut self) {
        #[cfg(windows)]
        self.inputs.release(input::inject);
    }

    pub(super) async fn teardown(&mut self) -> Option<u64> {
        let pending = self
            .pending_offer
            .take()
            .and_then(|o| parse_id(&o.session_id));
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            self.preparation = None;
        }
        let prev = self.session.take();
        #[cfg(windows)]
        let lock_after = prev.as_ref().is_some_and(|s| s.lock_on_disconnect);
        let id = prev.map(|s| s.state.id).or(pending);
        // Stop publishing immediately, even if releasing input or joining a
        // native capture worker takes time.
        if let Some(worker) = &self.capture {
            worker.stop(&self.active_queue);
        }
        self.release_inputs().await;
        self.stop_capture().await;
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            if let Some(desktop) = self.desktop.take() {
                desktop.access.close().await;
            }
            self.inputs = Default::default();
        }
        #[cfg(windows)]
        if lock_after {
            lock_workstation();
        }
        id
    }

    pub(super) async fn close_session(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
    ) -> Result<()> {
        if let Some(id) = self.teardown().await {
            ipc::send_json(writer, json!({"id":format!("close-{id}"),"method":"session.close","params":{"session_id":id.to_string()}})).await?;
        }
        Ok(())
    }
}
