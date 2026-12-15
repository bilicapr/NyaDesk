use std::collections::VecDeque;

use anyhow::Result;
#[cfg(windows)]
use nyadesk_core::encode::h264::Codec;
use serde_json::Value;
use serde_json::json;
use tokio::io::AsyncWrite;
use tokio::sync::mpsc;

#[cfg(windows)]
use crate::input;
use crate::file_transfer;
use crate::input::{Event, InputFrame};
#[cfg(windows)]
use crate::ipc;
use crate::ipc::{CONTROL, INPUT};
use crate::session::{Session, parse_id};

use super::Host;
#[cfg(windows)]
use super::desktop::{lock_workstation, set_monitor_power, update_input_monitors};

pub(super) fn has_effective_control(session: &Session) -> bool {
    session.effective().control
}

/// Actions that change what the remote peer receives or can control. These
/// are not view-level requests: a view-only (or not yet fully authorized)
/// session must not be able to mutate them. `force_idr` and `audio` stay view
/// level; actions that have their own reply (file_send) or local guards are
/// checked in their own branches.
pub(super) fn requires_effective_control(action: &str) -> bool {
    matches!(action, "quality" | "screen" | "list_monitors")
}

pub(super) fn control_action_allowed(session: &Session, action: &str) -> bool {
    !requires_effective_control(action) || has_effective_control(session)
}

impl Host<'_> {
    #[cfg(not(any(target_os = "linux", target_os = "macos")))]
    pub(super) async fn apply_input_event(&mut self, event: Event) -> bool {
        #[cfg(windows)]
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
            let result = match self.session.as_ref().map(|s| s.options) {
                Some(opts) if opts.fixed_canvas => self.inputs.apply_fixed(
                    event, opts.screen, opts.max_width, opts.max_height, inject,
                ),
                _ => self.inputs.apply(event, inject),
            };
            if let Err(error) = result {
                tracing::debug!(%error, "discarding input event");
            }
        }
        #[cfg(not(windows))]
        let _ = event;
        true
    }

    /// Processes an incoming `INPUT` frame and immediately coalesces any
    /// back-to-back queued `MouseMove` events in `inbox` so high-rate mouse
    /// bursts never back up the control pipe or delay clicks/keys.
    pub(super) async fn handle_input_burst(
        &mut self,
        first_payload: Vec<u8>,
        inbox: &mut mpsc::Receiver<(u8, Vec<u8>)>,
        pending_control: &mut VecDeque<Vec<u8>>,
    ) -> bool {
        let Some(active_id) = self
            .session
            .as_ref()
            .filter(|s| s.state.effective().control)
            .map(|s| s.state.id)
        else {
            return true;
        };
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        if !self.desktop.as_ref().is_some_and(|d| d.video_ready()) {
            return true;
        }

        let mut pending_move: Option<Event> = None;
        let mut current = Some((INPUT, first_payload));
        let mut drained = 0usize;
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        let batch_deadline = std::time::Instant::now() + std::time::Duration::from_millis(8);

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
                                if let Some(mv) = pending_move.take()
                                    && !self.apply_input_event(mv).await
                                {
                                    return false;
                                }
                                if !self.apply_input_event(ev).await {
                                    return false;
                                }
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
            // Portal calls can yield on each event; keep the authorization
            // loop responsive under a mouse/keyboard burst.
            let batch_size = if cfg!(any(target_os = "linux", target_os = "macos")) {
                8
            } else {
                64
            };
            if drained >= batch_size {
                break;
            }
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            if std::time::Instant::now() >= batch_deadline {
                break;
            }
            current = inbox.try_recv().ok();
        }

        if let Some(mv) = pending_move.take() {
            return self.apply_input_event(mv).await;
        }
        true
    }

    pub(super) async fn handle_remote_control(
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
        let files = self.files.clone();
        let Some(session) = self.matching_session(&sid_owned) else {
            return Ok(());
        };
        // Single host-side gate for the control-class actions handled below.
        // It runs before every platform-specific branch so Windows, Linux and
        // macOS cannot drift, and it is enforced even if nyadesk-net or the
        // client is misbehaving and forgot its own permission check.
        if !control_action_allowed(&session.state, action) {
            tracing::debug!(
                session_id = session.state.id,
                action,
                "ignoring control-class action without effective control"
            );
            return Ok(());
        }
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
                            "2160p" => (3840, 2160),
                            "1440p" => (2560, 1440),
                            "1080p" => (1920, 1080),
                            "720p" => (1280, 720),
                            "540p" => (960, 540),
                            _ => (1920, 1200),
                        };
                        next.max_width = w;
                        next.fixed_canvas = matches!(res, "2160p" | "1440p");
                        next.max_height = h;
                    }
                    let requested_codec = match data.get("codec").and_then(Value::as_str) {
                        Some("hevc") => Some(Codec::Hevc),
                        Some("h264") => Some(Codec::H264),
                        _ => None,
                    };
                    if let Some(codec) = requested_codec {
                        next.codec = session.state.select_video_codec(codec);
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
            #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
            "force_idr" => {
                if let Some(worker) = &self.capture {
                    worker.request_idr();
                }
            }
            "audio" => {
                if session.state.effective().view
                    && let Some(enabled) = data.get("enabled").and_then(Value::as_bool)
                {
                    session.audio_enabled = enabled;
                    if let Some(worker) = &self.audio {
                        worker.set_enabled(enabled);
                    }
                }
            }
            "lock_on_disconnect" => {
                if has_effective_control(&session.state)
                    && let Some(enabled) = data.get("enabled").and_then(Value::as_bool)
                {
                    session.lock_on_disconnect = enabled;
                }
            }
            "clipboard_sync" => {
                if has_effective_control(&session.state)
                    && let Some(enabled) = data.get("enabled").and_then(Value::as_bool)
                {
                    #[cfg(windows)]
                    if enabled && !session.clipboard_sync.enabled() {
                        session.clipboard = super::clipboard::ClipboardState::new();
                    }
                    session.clipboard_sync.set_enabled(enabled);
                }
            }
            "lock_screen" => {
                #[cfg(windows)]
                {
                    if has_effective_control(&session.state) {
                        lock_workstation();
                    }
                }
            }
            "monitor_power" => {
                #[cfg(windows)]
                {
                    if has_effective_control(&session.state) {
                        let off = data.get("off").and_then(Value::as_bool).unwrap_or(false);
                        set_monitor_power(off);
                    }
                }
            }
            "clipboard" => {
                #[cfg(windows)]
                if has_effective_control(&session.state)
                    && session.clipboard_sync.enabled()
                    && let Some(text) = data.get("text").and_then(Value::as_str)
                {
                    let _ = session.clipboard.write_remote_text(text).await;
                }
            }
            "file_send" => {
                let control = has_effective_control(&session.state);
                let busy = session.file_transfer.is_some();
                let session_id = session.state.id;
                match file_transfer::evaluate_file_send(data, control, busy) {
                    file_transfer::FileSendOutcome::Ignore => {}
                    file_transfer::FileSendOutcome::Reject {
                        transfer_id,
                        reason,
                    } => {
                        tracing::info!(session_id, %transfer_id, reason, "rejecting file transfer request");
                        file_transfer::send_control(
                            writer,
                            session_id,
                            "file_reject",
                            json!({"transfer_id": transfer_id, "reason": reason}),
                        )
                        .await?;
                    }
                    file_transfer::FileSendOutcome::Start(request) => {
                        tracing::info!(
                            session_id,
                            transfer_id = %request.transfer_id,
                            name = %request.name,
                            size = request.size,
                            "accepting file transfer request"
                        );
                        session.file_transfer = Some(request.transfer_id.clone());
                        files
                            .send(file_transfer::Command::Start {
                                session: session_id,
                                transfer_id: request.transfer_id,
                                name: request.name,
                                size: request.size,
                                sha256: request.sha256,
                            })
                            .await;
                    }
                }
            }
            "file_cancel" => {
                let session_id = session.state.id;
                let transfer_id = data
                    .get("transfer_id")
                    .and_then(Value::as_str)
                    .map(str::to_owned);
                if transfer_id
                    .as_deref()
                    .is_none_or(|id| session.file_transfer.as_deref() == Some(id))
                {
                    session.file_transfer = None;
                }
                files
                    .send(file_transfer::Command::Cancel {
                        session: session_id,
                        transfer_id,
                    })
                    .await;
            }
            _ => {}
        }
        let _ = writer;
        Ok(())
    }

    pub(super) async fn handle_file_event(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        event: file_transfer::Event,
    ) -> Result<()> {
        match event {
            file_transfer::Event::Accepted {
                session,
                transfer_id,
            } => {
                if self.file_transfer_matches(session, &transfer_id) {
                    tracing::info!(session, transfer_id = %transfer_id, "file transfer accepted");
                    file_transfer::send_control(
                        writer,
                        session,
                        "file_accept",
                        json!({"transfer_id": transfer_id}),
                    )
                    .await?;
                } else {
                    self.files
                        .send(file_transfer::Command::Cancel {
                            session,
                            transfer_id: Some(transfer_id),
                        })
                        .await;
                }
            }
            file_transfer::Event::Rejected {
                session,
                transfer_id,
                reason,
            } => {
                if self.clear_file_transfer(session, &transfer_id) {
                    tracing::info!(session, transfer_id = %transfer_id, reason, "file transfer rejected");
                    file_transfer::send_control(
                        writer,
                        session,
                        "file_reject",
                        json!({"transfer_id": transfer_id, "reason": reason}),
                    )
                    .await?;
                }
            }
            file_transfer::Event::Cancelled {
                session,
                transfer_id,
                reason,
            } => {
                if self.clear_file_transfer(session, &transfer_id) {
                    tracing::warn!(session, transfer_id = %transfer_id, reason, "file transfer cancelled");
                    file_transfer::send_control(
                        writer,
                        session,
                        "file_cancel",
                        json!({"transfer_id": transfer_id}),
                    )
                    .await?;
                }
            }
            file_transfer::Event::Done {
                session,
                transfer_id,
                saved_name,
            } => {
                if self.clear_file_transfer(session, &transfer_id) {
                    tracing::info!(session, transfer_id = %transfer_id, saved_name = %saved_name, "file transfer complete");
                    file_transfer::send_control(
                        writer,
                        session,
                        "file_done",
                        json!({
                            "transfer_id": transfer_id,
                            "ok": true,
                            "saved_name": saved_name,
                        }),
                    )
                    .await?;
                }
            }
        }
        Ok(())
    }

    fn file_transfer_matches(&self, session: u64, transfer_id: &str) -> bool {
        self.session.as_ref().is_some_and(|active| {
            active.state.id == session && active.file_transfer.as_deref() == Some(transfer_id)
        })
    }

    fn clear_file_transfer(&mut self, session: u64, transfer_id: &str) -> bool {
        let matched = self.session.as_mut().is_some_and(|active| {
            active.state.id == session && active.file_transfer.as_deref() == Some(transfer_id)
        });
        if matched && let Some(active) = self.session.as_mut() {
            active.file_transfer = None;
        }
        matched
    }
}

#[cfg(test)]
mod tests {
    use crate::session::{Permission, RemoteState, Session};

    use super::{control_action_allowed, has_effective_control, requires_effective_control};

    #[test]
    fn view_only_session_has_no_control_authority() {
        let mut session = Session::new(42, false);
        session.accept_reply(true);
        session.state(RemoteState::Connected);
        session.update_permission(Permission {
            view: true,
            control: true,
        });

        assert!(!has_effective_control(&session));
    }

    fn authorized_session(control: bool) -> Session {
        let mut session = Session::new(42, control);
        session.accept_reply(true);
        session.state(RemoteState::Connected);
        session.update_permission(Permission {
            view: true,
            control: true,
        });
        session
    }

    #[test]
    fn control_action_matrix_requires_effective_control() {
        let view_only = authorized_session(false);
        assert_eq!(
            view_only.effective(),
            Permission {
                view: true,
                control: false
            }
        );
        let full_control = authorized_session(true);
        assert!(full_control.effective().control);

        for action in ["quality", "screen", "list_monitors"] {
            assert!(requires_effective_control(action), "{action}");
            assert!(!control_action_allowed(&view_only, action), "{action}");
            assert!(control_action_allowed(&full_control, action), "{action}");
        }
        // View-level actions remain available to a view-only session.
        for action in ["force_idr", "audio", "unknown_action"] {
            assert!(!requires_effective_control(action), "{action}");
            assert!(control_action_allowed(&view_only, action), "{action}");
        }
    }

    #[test]
    fn control_actions_are_denied_until_the_session_is_ready() {
        let mut accepting = Session::new(42, true);
        accepting.state(RemoteState::Connected);
        accepting.update_permission(Permission {
            view: true,
            control: true,
        });
        for action in ["quality", "screen", "list_monitors"] {
            assert!(!control_action_allowed(&accepting, action), "{action}");
        }

        let view_only = authorized_session(false);
        let with_control = authorized_session(true);
        for action in ["quality", "screen", "list_monitors"] {
            assert!(
                !control_action_allowed(&view_only, action),
                "{action} must be denied for a view-only session"
            );
            assert!(
                control_action_allowed(&with_control, action),
                "{action} must be allowed with effective control"
            );
        }
    }
}
