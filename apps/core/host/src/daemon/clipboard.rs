use std::time::Duration;

#[cfg(windows)]
use serde_json::json;
use tokio::io::AsyncWrite;
use tokio::sync::mpsc;
use tokio::time::{Interval, MissedTickBehavior};

#[cfg(windows)]
use crate::ipc;

use super::ActiveSession;
#[cfg(windows)]
use super::desktop::{
    MAX_CLIPBOARD_BYTES, clipboard_sequence_number, read_clipboard_text, set_clipboard_text,
};

pub(super) struct ClipboardSync {
    enabled: bool,
    generation: u64,
}

impl Default for ClipboardSync {
    fn default() -> Self {
        Self {
            enabled: true,
            generation: 0,
        }
    }
}

impl ClipboardSync {
    pub(super) fn enabled(&self) -> bool {
        self.enabled
    }

    #[cfg(windows)]
    pub(super) fn generation(&self) -> u64 {
        self.generation
    }

    pub(super) fn set_enabled(&mut self, enabled: bool) {
        if self.enabled != enabled {
            self.enabled = enabled;
            self.invalidate_pending();
        }
    }

    pub(super) fn invalidate_pending(&mut self) {
        self.generation = self.generation.wrapping_add(1);
    }

    #[cfg(windows)]
    fn can_publish(&self, generation: u64, control_authorized: bool) -> bool {
        self.enabled && self.generation == generation && control_authorized
    }
}

#[cfg_attr(not(windows), allow(dead_code))]
pub(super) struct ClipboardRead {
    session_id: u64,
    generation: u64,
    sequence: u32,
    result: Result<Option<String>, ()>,
}

pub(super) struct ClipboardPoller {
    pub(super) tick: Interval,
    pub(super) reads: mpsc::Receiver<ClipboardRead>,
    // Keep the channel open even on platforms where polling is disabled so
    // the control loop can keep the same select! arms on every platform.
    #[cfg_attr(not(windows), allow(dead_code))]
    read_tx: mpsc::Sender<ClipboardRead>,
    #[cfg(windows)]
    seq: u64,
    #[cfg(windows)]
    in_flight: bool,
}

impl ClipboardPoller {
    pub(super) fn new() -> Self {
        let mut tick = tokio::time::interval(Duration::from_millis(350));
        tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
        let (read_tx, reads) = mpsc::channel(if cfg!(windows) { 2 } else { 1 });
        Self {
            tick,
            reads,
            read_tx,
            #[cfg(windows)]
            seq: 0,
            #[cfg(windows)]
            in_flight: false,
        }
    }

    pub(super) fn poll(&mut self, session: Option<&ActiveSession>) {
        #[cfg(not(windows))]
        let _ = session;
        #[cfg(windows)]
        if !self.in_flight {
            if let Some(session) = session.filter(|session| {
                session.clipboard_sync.enabled()
                    && super::remote_control::has_effective_control(&session.state)
            }) {
                let seq = clipboard_sequence_number();
                if seq != session.clipboard.last_seq {
                    self.in_flight = true;
                    let session_id = session.state.id;
                    let generation = session.clipboard_sync.generation();
                    let tx = self.read_tx.clone();
                    tokio::task::spawn_blocking(move || {
                        let res = read_clipboard_text();
                        let _ = tx.blocking_send(ClipboardRead {
                            session_id,
                            generation,
                            sequence: seq,
                            result: res,
                        });
                    });
                }
            }
        }
    }

    pub(super) async fn finish_read(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        session: Option<&mut ActiveSession>,
        read: ClipboardRead,
    ) {
        #[cfg(not(windows))]
        let _ = (writer, session, read);
        #[cfg(windows)]
        {
            self.in_flight = false;
            let Some(session) = session else {
                return;
            };
            if session.state.id != read.session_id
                || !session.clipboard_sync.can_publish(
                    read.generation,
                    super::remote_control::has_effective_control(&session.state),
                )
            {
                return;
            }
            match read.result {
                Ok(Some(text)) => {
                    session.clipboard.last_seq = read.sequence;
                    let hash = hash_clipboard_text(&text);
                    if session.clipboard.last_hash != Some(hash) {
                        session.clipboard.last_hash = Some(hash);
                        self.seq += 1;
                        let message = json!({
                            "id": format!("ctrl-clip-{}", self.seq),
                            "method": "session.control",
                            "params": {
                                "session_id": read.session_id.to_string(),
                                "action": "clipboard",
                                "text": text,
                            },
                        });
                        let _ = ipc::send_json(writer, message).await;
                    }
                }
                Ok(None) => {
                    session.clipboard.last_seq = read.sequence;
                }
                Err(()) => {
                    // Clipboard temporarily busy; retry on the next 350ms tick.
                }
            }
        }
    }
}

#[cfg(windows)]
pub(super) struct ClipboardState {
    last_hash: Option<u64>,
    last_seq: u32,
}

#[cfg(windows)]
impl ClipboardState {
    pub(super) fn new() -> Self {
        Self {
            last_hash: None,
            last_seq: clipboard_sequence_number(),
        }
    }

    pub(super) fn write_remote_text(&mut self, text: &str) {
        if !text.is_empty() && text.len() <= MAX_CLIPBOARD_BYTES {
            let hash = hash_clipboard_text(text);
            // Record hash optimistically to prevent echo loops,
            // and perform blocking OpenClipboard/sleep off the async loop.
            self.last_hash = Some(hash);
            let owned = text.to_owned();
            tokio::task::spawn_blocking(move || {
                let _ = set_clipboard_text(&owned);
            });
        }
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

#[cfg(all(windows, test))]
mod tests {
    use std::sync::Arc;
    use std::time::Duration;

    use super::{
        ClipboardPoller, ClipboardRead, ClipboardState, ClipboardSync, hash_clipboard_text,
    };
    use crate::capture::{Clock, NetFeedback};
    use crate::ipc::{self, CONTROL};
    use crate::session::{Permission, RemoteState, Session};
    use crate::{CaptureOptions, daemon::ActiveSession};
    use tokio::sync::watch;

    fn controlled_session() -> ActiveSession {
        let options = CaptureOptions {
            fps: 30,
            bitrate_bps: 4_000_000,
            max_width: 1920,
            fixed_canvas: false,
            max_height: 1080,
            codec: nyadesk_core::encode::h264::Codec::H264,
            screen: 0,
        };
        let (live_options, _) = watch::channel(options);
        let (net_feedback, _) = watch::channel(NetFeedback::default());
        let mut state = Session::new(42, true);
        state.accept_reply(true);
        state.state(RemoteState::Connected);
        state.update_permission(Permission {
            view: true,
            control: true,
        });

        ActiveSession {
            state,
            deadline: tokio::time::Instant::now() + Duration::from_secs(60),
            audio_enabled: true,
            clock: Arc::new(Clock::default()),
            options,
            live_options,
            net_feedback,
            net_feedback_seq: 0,
            relay_quality_applied: false,
            lock_on_disconnect: false,
            clipboard_sync: ClipboardSync::default(),
            clipboard: ClipboardState {
                last_hash: None,
                last_seq: 0,
            },
            file_transfer: None,
        }
    }

    #[test]
    fn clipboard_hash_distinguishes_different_text() {
        let sample = "NyaDesk 剪贴板测试 123";
        // Hash distinguishes different texts and is deterministic.
        assert_eq!(hash_clipboard_text(sample), hash_clipboard_text(sample));
        assert_ne!(hash_clipboard_text("abc"), hash_clipboard_text("abd"));
    }

    #[test]
    fn clipboard_sync_defaults_enabled_and_invalidates_pending_reads() {
        let mut sync = ClipboardSync::default();
        assert!(sync.enabled());
        let pending_generation = sync.generation();

        sync.set_enabled(false);
        assert!(!sync.can_publish(pending_generation, true));
        assert!(!sync.enabled());

        sync.set_enabled(true);
        assert!(sync.enabled());
        assert!(!sync.can_publish(pending_generation, true));
        assert!(!sync.can_publish(sync.generation(), false));
        assert!(sync.can_publish(sync.generation(), true));

        let pending_generation = sync.generation();
        sync.invalidate_pending();
        assert!(!sync.can_publish(pending_generation, true));
    }

    #[tokio::test]
    async fn pending_clipboard_read_is_dropped_after_disable_and_reenable() {
        let mut session = controlled_session();
        let generation = session.clipboard_sync.generation();
        session.clipboard_sync.set_enabled(false);
        session.clipboard_sync.set_enabled(true);

        let read = ClipboardRead {
            session_id: session.state.id,
            generation,
            sequence: 1,
            result: Ok(Some("private clipboard text".to_owned())),
        };
        let mut poller = ClipboardPoller::new();
        let (mut writer, mut reader) = tokio::io::duplex(4096);
        poller
            .finish_read(&mut writer, Some(&mut session), read)
            .await;

        assert!(
            tokio::time::timeout(Duration::from_millis(10), ipc::read_frame(&mut reader))
                .await
                .is_err(),
            "a clipboard read started before disable must not be sent after re-enable"
        );
        assert_eq!(session.clipboard.last_hash, None);
    }

    #[tokio::test]
    async fn current_clipboard_read_is_sent_for_control_session() {
        let mut session = controlled_session();
        let read = ClipboardRead {
            session_id: session.state.id,
            generation: session.clipboard_sync.generation(),
            sequence: 1,
            result: Ok(Some("authorized clipboard text".to_owned())),
        };
        let mut poller = ClipboardPoller::new();
        let (mut writer, mut reader) = tokio::io::duplex(4096);
        poller
            .finish_read(&mut writer, Some(&mut session), read)
            .await;

        let (kind, payload) = ipc::read_frame(&mut reader).await.unwrap().unwrap();
        assert_eq!(kind, CONTROL);
        let message: serde_json::Value = serde_json::from_slice(&payload).unwrap();
        assert_eq!(message["params"]["session_id"], "42");
        assert_eq!(message["params"]["action"], "clipboard");
        assert_eq!(message["params"]["text"], "authorized clipboard text");
    }
}
