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

type ClipboardRead = (u32, Result<Option<String>, ()>);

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
            if let Some(session) = session {
                let seq = clipboard_sequence_number();
                if seq != session.clipboard.last_seq {
                    self.in_flight = true;
                    let tx = self.read_tx.clone();
                    tokio::task::spawn_blocking(move || {
                        let res = read_clipboard_text();
                        let _ = tx.blocking_send((seq, res));
                    });
                }
            }
        }
    }

    pub(super) async fn finish_read(
        &mut self,
        writer: &mut (impl AsyncWrite + Unpin),
        session: Option<&mut ActiveSession>,
        (seq, read_res): ClipboardRead,
    ) {
        #[cfg(not(windows))]
        let _ = (writer, session, seq, read_res);
        #[cfg(windows)]
        {
            self.in_flight = false;
            if let Some(session) = session {
                match read_res {
                    Ok(Some(text)) => {
                        session.clipboard.last_seq = seq;
                        let hash = hash_clipboard_text(&text);
                        if session.clipboard.last_hash != Some(hash) {
                            session.clipboard.last_hash = Some(hash);
                            self.seq += 1;
                            let sid = session.state.id.to_string();
                            let _ = ipc::send_json(
                                writer,
                                json!({
                                    "id": format!("ctrl-clip-{}", self.seq),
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
                        session.clipboard.last_seq = seq;
                    }
                    Err(()) => {
                        // Clipboard temporarily busy; retry on the next 350ms tick.
                    }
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
    use super::hash_clipboard_text;

    #[test]
    fn clipboard_hash_distinguishes_different_text() {
        let sample = "NyaDesk 剪贴板测试 123";
        // Hash distinguishes different texts and is deterministic.
        assert_eq!(hash_clipboard_text(sample), hash_clipboard_text(sample));
        assert_ne!(hash_clipboard_text("abc"), hash_clipboard_text("abd"));
    }
}
