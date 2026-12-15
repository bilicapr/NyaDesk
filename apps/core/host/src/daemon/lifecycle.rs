#[cfg(windows)]
use std::sync::Arc;
use std::time::Duration;

use anyhow::Result;
#[cfg(any(windows, target_os = "linux", target_os = "macos"))]
use nyadesk_core::encode::h264::Codec;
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
use super::remote_control::has_effective_control;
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
    /// "auto" | "native" | "2160p" | "1440p" | "1080p" | "720p" | "540p".
    #[serde(default)]
    resolution: Option<String>,
    /// The host preference constrained by the negotiated codec list.
    #[serde(default)]
    codec: Option<String>,
    #[serde(default)]
    video_codecs: Vec<String>,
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
        // A valid pairing code (or an explicit local auto-accept policy) is
        // enough to bypass the UI prompt on every platform. Unix still has to
        // open the local desktop portal first: its result decides the actual
        // control grant and sends session.accept, so a denied screen-sharing
        // permission never turns into an accepted session.
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        {
            self.prepare_desktop(control);
            let _ = writer;
            Ok(())
        }
        #[cfg(not(any(target_os = "linux", target_os = "macos")))]
        {
            self.accept_session(writer, id, control).await
        }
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
        // The local allow_control policy (UI "allow keyboard/mouse" switch,
        // forwarded by nyadesk-net) always caps an approval on every platform;
        // a view-only host must never be elevated to control.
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
        let state = Session::new(id, control).with_video_codecs(&offer.video_codecs);
        #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
        let (cap_w, cap_h) = match offer.resolution.as_deref() {
            Some("native") => (
                nyadesk_core::encode::h264::MAX_WIDTH,
                nyadesk_core::encode::h264::MAX_HEIGHT,
            ),
            Some("2160p") => (3840, 2160),
            Some("1440p") => (2560, 1440),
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
            fixed_canvas: matches!(offer.resolution.as_deref(), Some("2160p" | "1440p")),
            max_height: cap_h,
            codec: state.select_video_codec(match offer.codec.as_deref() {
                Some("hevc") => Codec::Hevc,
                Some("h264") => Codec::H264,
                _ => self.options.codec,
            }),
            screen: 0,
        };
        tracing::info!(session_id = id, from_device_id = ?offer.from_device_id, control, "authorizing incoming session");
        #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
        tracing::info!(
            session_id = id,
            fps = options.fps,
            bitrate_bps = options.bitrate_bps,
            codec = ?options.codec,
            "session capture quality"
        );
        #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
        let (live_options, _) = watch::channel(options);
        #[cfg(windows)]
        let (net_feedback, _) = watch::channel(crate::capture::NetFeedback::default());
        ActiveSession {
            state,
            deadline: Instant::now() + Duration::from_secs(60),
            audio_enabled: true,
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
            clipboard_sync: super::clipboard::ClipboardSync::default(),
            #[cfg(windows)]
            clipboard: ClipboardState::new(),
            file_transfer: None,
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
            let had_control = has_effective_control(&session.state);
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
            if had_control && !has_effective_control(&session.state) {
                session.clipboard_sync.invalidate_pending();
            }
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
            self.cancel_transfer_without_control().await;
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
            // System audio follows the same view session and defaults to enabled.
            self.audio = Some(super::AudioWorker::start(
                session.state.id,
                session.audio_enabled,
                self.audio_tx.clone(),
            ));
        }
    }

    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    async fn release_inputs(&mut self) {
        #[cfg(windows)]
        release_windows_inputs(&mut self.inputs, self.cli.dry_run_input, input::inject);
    }

    /// A file transfer is a control-class action. Once the session no longer
    /// has effective control (peer update, local desktop consent withdrawn,
    /// or a view-only downgrade) cancel the in-flight transfer at the worker
    /// and clear the busy marker immediately, so a later grant cannot resume
    /// a transfer that was authorized under the old permission.
    pub(super) async fn cancel_transfer_without_control(&mut self) {
        let Some(session) = self.session.as_mut() else {
            return;
        };
        if has_effective_control(&session.state) {
            return;
        }
        let Some(transfer_id) = session.file_transfer.take() else {
            return;
        };
        let session_id = session.state.id;
        tracing::info!(
            session_id,
            %transfer_id,
            "cancelling file transfer after control permission ended"
        );
        self.files
            .send(crate::file_transfer::Command::Cancel {
                session: session_id,
                transfer_id: Some(transfer_id),
            })
            .await;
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
        if let Some(session) = &prev
            && let Some(transfer_id) = &session.file_transfer
        {
            self.files
                .send(crate::file_transfer::Command::Cancel {
                    session: session.state.id,
                    transfer_id: Some(transfer_id.clone()),
                })
                .await;
        }
        #[cfg(windows)]
        let lock_after = prev.as_ref().is_some_and(|session| {
            should_lock_after_disconnect(
                session.lock_on_disconnect,
                has_effective_control(&session.state),
            )
        });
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

fn should_lock_after_disconnect(lock_enabled: bool, control_authorized: bool) -> bool {
    lock_enabled && control_authorized
}

/// Releases input held by a remote peer. `--dry-run-input` must stay a
/// read-only diagnostic: clearing the recorded state is enough and no key-up
/// or mouse-up is injected into the local desktop.
#[cfg(windows)]
fn release_windows_inputs(
    inputs: &mut input::InputState,
    dry_run: bool,
    inject: impl FnMut(input::Event) -> std::io::Result<()>,
) {
    if dry_run {
        tracing::info!("input release (dry run): discarding held input without injecting");
        *inputs = Default::default();
    } else {
        inputs.release(inject);
    }
}

#[cfg(all(test, windows))]
mod video_tests {
    use clap::Parser;
    use tokio::io::sink;
    use tokio::sync::mpsc;

    use super::{CaptureOptions, Codec, Host, Incoming, json, watch};
    use crate::session::{Permission, RemoteState};
    use crate::Cli;

    #[tokio::test]
    async fn initial_and_live_capture_use_the_session_codec_limit() {
        let cli = Cli::parse_from(["nyadesk-host"]);
        let (active_queue, _) = watch::channel(None);
        let (stats_tx, _) = mpsc::channel(1);
        let (audio_tx, _) = mpsc::channel(1);
        let mut host = Host {
            cli: &cli,
            options: CaptureOptions {
                fps: 60,
                bitrate_bps: 8_000_000,
                max_width: 1920,
                fixed_canvas: false,
                max_height: 1080,
                codec: Codec::H264,
                screen: 0,
            },
            session: None,
            pending_offer: None,
            capture: None,
            audio: None,
            audio_tx,
            inputs: Default::default(),
            active_queue,
            stats_tx,
            files: Default::default(),
        };

        for (id, codecs, expected) in [
            (41, &["h264"][..], Codec::H264),
            (42, &["h264", "hevc"][..], Codec::Hevc),
        ] {
            let session_id = id.to_string();
            let offer: Incoming = serde_json::from_value(json!({
                "session_id": session_id,
                "from_device_id": "CONTROLLER",
                "fingerprint": "a".repeat(64),
                "codec": "hevc",
                "video_codecs": codecs,
            }))
            .unwrap();
            let mut active = host.build_active_session(id, &offer, true);
            assert_eq!(active.live_options.borrow().codec, expected);
            // quality/screen/list_monitors are control-class actions: the
            // session must have an accepted, connected, effective control
            // grant before it may retune the live encoder.
            assert!(active.state.accept_reply(true));
            active.state.state(RemoteState::Connected);
            active.state.update_permission(Permission {
                view: true,
                control: true,
            });
            assert!(active.state.effective().control);
            host.session = Some(active);

            for (request, want) in [("h264", Codec::H264), ("hevc", expected)] {
                let quality = json!({
                    "session_id": session_id, "action": "quality", "codec": request,
                });
                host.handle_remote_control(&mut sink(), &quality)
                    .await
                    .unwrap();
                assert_eq!(
                    host.session.as_ref().unwrap().live_options.borrow().codec,
                    want
                );
            }
            let fps = json!({"session_id": session_id, "action": "quality", "fps": 30});
            host.handle_remote_control(&mut sink(), &fps).await.unwrap();
            let options = host.session.as_ref().unwrap().live_options.borrow();
            assert_eq!((options.fps, options.codec), (30, expected));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::should_lock_after_disconnect;
    use crate::session::{Permission, RemoteState, Session};

    #[test]
    fn disconnect_lock_requires_current_effective_control() {
        let mut session = Session::new(42, true);
        session.accept_reply(true);
        session.state(RemoteState::Connected);
        session.update_permission(Permission {
            view: true,
            control: true,
        });
        assert!(should_lock_after_disconnect(
            true,
            session.effective().control
        ));

        session.update_permission(Permission {
            view: true,
            control: false,
        });
        assert!(
            !should_lock_after_disconnect(true, session.effective().control),
            "revoked control must prevent automatic lock on disconnect"
        );
        assert!(!should_lock_after_disconnect(
            false,
            session.effective().control
        ));
    }

    #[cfg(windows)]
    #[test]
    fn dry_run_release_discards_held_input_without_injecting_keyup() {
        use super::release_windows_inputs;
        use crate::input::{Event, InputState};

        let held = [
            Event::Key {
                code: 4,
                down: true,
            },
            Event::MouseButton {
                button: 1,
                down: true,
            },
        ];
        let mut inputs = InputState::default();
        for event in held {
            inputs.record(event);
        }
        let mut injected = Vec::new();
        release_windows_inputs(&mut inputs, true, |event| {
            injected.push(event);
            Ok(())
        });
        assert!(injected.is_empty(), "dry-run must not emit KEYUP/MOUSEUP");
        assert!(
            inputs
                .prepare(Event::Key {
                    code: 4,
                    down: false,
                })
                .unwrap()
                .is_none(),
            "the held key must have been discarded"
        );
        assert!(
            inputs
                .prepare(Event::MouseButton {
                    button: 1,
                    down: false,
                })
                .unwrap()
                .is_none(),
            "the held mouse button must have been discarded"
        );

        inputs.record(Event::Key {
            code: 4,
            down: true,
        });
        let mut injected = Vec::new();
        release_windows_inputs(&mut inputs, false, |event| {
            injected.push(event);
            Ok(())
        });
        assert_eq!(injected.len(), 1);
        assert!(matches!(
            injected[0],
            Event::Key {
                code: 4,
                down: false
            }
        ));
        assert!(
            inputs
                .prepare(Event::Key {
                    code: 4,
                    down: false,
                })
                .unwrap()
                .is_none()
        );
    }
}
