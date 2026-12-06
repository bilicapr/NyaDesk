use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use tokio::io::{AsyncWrite, AsyncWriteExt};
use tokio::sync::{Notify, watch};
use tokio::time::timeout;

use crate::ipc::{self, IO_TIMEOUT, VIDEO};

pub const MAX_AGE: Duration = Duration::from_millis(250);

pub struct Packet {
    pub queued_at: Instant,
    pub payload: Vec<u8>,
}

#[cfg_attr(not(any(windows, test)), allow(dead_code))]
impl Packet {
    pub fn new(
        session_id: u64,
        unit: nyadesk_core::encode::h264::AccessUnit,
        queued_at: Instant,
    ) -> Result<Self> {
        let width = u16::try_from(unit.width)?;
        let height = u16::try_from(unit.height)?;
        anyhow::ensure!(
            unit.annex_b.len() < ipc::MAX_FRAME - 30,
            "oversize video access unit"
        );
        let mut payload = Vec::with_capacity(30 + unit.annex_b.len());
        payload.extend_from_slice(&session_id.to_le_bytes());
        payload.extend_from_slice(&unit.seq.to_le_bytes());
        payload.push(u8::from(unit.keyframe) | u8::from(unit.has_config) << 1);
        payload.push(unit.screen);
        payload.extend_from_slice(&width.to_le_bytes());
        payload.extend_from_slice(&height.to_le_bytes());
        payload.extend_from_slice(&unit.pts_us.to_le_bytes());
        payload.extend_from_slice(&unit.annex_b);
        Ok(Self { queued_at, payload })
    }
}

/// Holds at most one packet beyond the writer's in-flight packet. If either
/// side drops a packet, the producer has to resume at an IDR with SPS/PPS.
pub struct Queue {
    state: Mutex<State>,
    ready: Notify,
}

#[derive(Default)]
struct State {
    pending: Option<Packet>,
    needs_idr: bool,
    closed: bool,
}

impl Queue {
    #[cfg(any(windows, test))]
    pub fn new() -> Self {
        Self {
            state: Mutex::new(State {
                needs_idr: true,
                ..State::default()
            }),
            ready: Notify::new(),
        }
    }

    #[cfg(windows)]
    pub fn is_closed(&self) -> bool {
        self.state.lock().unwrap().closed
    }

    #[cfg(any(windows, test))]
    pub fn begin_encode(&self) -> Option<bool> {
        let mut state = self.state.lock().unwrap();
        if state.closed {
            return None;
        }
        if state.pending.take().is_some() {
            state.needs_idr = true;
        }
        Some(state.needs_idr)
    }

    #[cfg(any(windows, test))]
    pub fn publish(&self, packet: Packet, recovery_frame: bool) -> bool {
        let mut state = self.state.lock().unwrap();
        if state.closed {
            return false;
        }
        if state.needs_idr && !recovery_frame {
            return false;
        }
        state.needs_idr = false;
        state.pending = Some(packet);
        self.ready.notify_one();
        true
    }

    #[cfg(windows)]
    pub fn waiting_for_idr(&self) -> bool {
        self.state.lock().unwrap().needs_idr
    }

    #[cfg(windows)]
    pub fn request_idr(&self) {
        let mut state = self.state.lock().unwrap();
        state.pending = None;
        state.needs_idr = true;
    }

    pub fn close(&self) {
        let mut state = self.state.lock().unwrap();
        state.closed = true;
        state.pending = None;
        self.ready.notify_one();
    }

    async fn next(&self) -> Option<Packet> {
        loop {
            {
                let mut state = self.state.lock().unwrap();
                if state.closed {
                    return None;
                }
                if let Some(packet) = state.pending.take() {
                    if packet.queued_at.elapsed() <= MAX_AGE {
                        return Some(packet);
                    }
                    state.needs_idr = true;
                }
            }
            self.ready.notified().await;
        }
    }
}

pub async fn write_stream(
    writer: &mut (impl AsyncWrite + Unpin),
    mut active: watch::Receiver<Option<Arc<Queue>>>,
) -> Result<()> {
    let mut last_screen = None;
    loop {
        let queue = active.borrow_and_update().clone();
        if let Some(queue) = queue {
            while let Some(mut packet) = queue.next().await {
                let mut screen = [0; 13];
                screen[..8].copy_from_slice(&packet.payload[..8]);
                screen[8..].copy_from_slice(&packet.payload[17..22]);
                if last_screen != Some(screen) {
                    packet.payload[16] |= 1 << 2;
                }
                // If a partial frame times out, the entire IPC link is retired.
                timeout(IO_TIMEOUT, ipc::write_frame(writer, VIDEO, &packet.payload)).await??;
                last_screen = Some(screen);
            }
        }
        if active.changed().await.is_err() {
            writer.shutdown().await?;
            return Ok(());
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyadesk_core::encode::h264::AccessUnit;

    #[test]
    fn serializes_video_header_in_protocol_order() {
        let packet = Packet::new(
            42,
            AccessUnit {
                width: 2560,
                height: 1440,
                screen: 0,
                seq: 3,
                pts_us: 77,
                keyframe: true,
                has_config: true,
                annex_b: vec![0, 0, 0, 1, 0x65],
            },
            Instant::now(),
        )
        .unwrap();
        assert_eq!(packet.payload.len(), 35);
        assert_eq!(&packet.payload[..8], &42u64.to_le_bytes());
        assert_eq!(&packet.payload[8..16], &3u64.to_le_bytes());
        assert_eq!(&packet.payload[16..18], &[3, 0]);
        assert_eq!(&packet.payload[18..20], &2560u16.to_le_bytes());
        assert_eq!(&packet.payload[20..22], &1440u16.to_le_bytes());
        assert_eq!(&packet.payload[22..30], &77u64.to_le_bytes());
        assert_eq!(&packet.payload[30..], &[0, 0, 0, 1, 0x65]);
    }

    #[tokio::test]
    async fn replacing_unsent_frame_requires_a_new_keyframe() {
        let packet = |byte| Packet {
            queued_at: Instant::now(),
            payload: vec![byte],
        };
        let queue = Queue::new();
        assert_eq!(queue.begin_encode(), Some(true));
        assert!(queue.publish(packet(1), true));
        assert_eq!(queue.begin_encode(), Some(true));
        assert!(!queue.publish(packet(2), false));
        assert!(queue.publish(packet(3), true));
        assert_eq!(queue.next().await.unwrap().payload, [3]);
        queue.close();
        assert!(queue.next().await.is_none());
    }
}
