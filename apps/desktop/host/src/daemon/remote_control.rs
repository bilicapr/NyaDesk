use std::collections::VecDeque;

use anyhow::Result;
#[cfg(windows)]
use nyadesk_core::encode::h264::Codec;
use serde_json::Value;
#[cfg(windows)]
use serde_json::json;
use tokio::io::AsyncWrite;
use tokio::sync::mpsc;

#[cfg(windows)]
use crate::input;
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
            if let Err(error) = self.inputs.apply(event, inject) {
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
                    session.clipboard.write_remote_text(text);
                }
            }
            _ => {}
        }
        let _ = writer;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use crate::session::{Permission, RemoteState, Session};

    use super::has_effective_control;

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
}
