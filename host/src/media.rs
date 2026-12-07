use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use tokio::io::{AsyncWrite, AsyncWriteExt};
use tokio::sync::{Notify, watch};
use tokio::time::timeout;

use crate::ipc::{self, IO_TIMEOUT, VIDEO};

pub const MAX_AGE: Duration = Duration::from_millis(1000);
const MAX_QUEUED: usize = 3;
/// Capture pauses once this many encoded frames are already awaiting IPC/QUIC
/// write, providing smooth backpressure instead of dropping P-frames into an
/// IDR storm.
const BACKPRESSURE_LIMIT: usize = 2;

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

#[derive(Debug, Default, Clone, Copy)]
pub struct QueueStatsSnapshot {
    pub drop_full: u64,
    pub drop_age: u64,
    pub drop_need_idr: u64,
    pub tx_frames: u64,
    pub tx_bytes: u64,
    pub ipc_write_us_sum: u64,
    pub ipc_write_us_max: u64,
    pub pending_len: usize,
}

#[derive(Default)]
struct QueueStats {
    drop_full: AtomicU64,
    drop_age: AtomicU64,
    drop_need_idr: AtomicU64,
    tx_frames: AtomicU64,
    tx_bytes: AtomicU64,
    ipc_write_us_sum: AtomicU64,
    ipc_write_us_max: AtomicU64,
}

/// Holds up to `MAX_QUEUED` packets beyond the writer's in-flight packet so
/// brief IPC write jitter does not trigger needless IDR stalls. If either side
/// drops a packet, the producer resumes at a self-contained IDR with SPS/PPS.
pub struct Queue {
    state: Mutex<State>,
    ready: Notify,
    space: Condvar,
    stats: QueueStats,
}

#[derive(Default)]
struct State {
    pending: VecDeque<Packet>,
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
            space: Condvar::new(),
            stats: QueueStats::default(),
        }
    }

    #[cfg(windows)]
    pub fn take_stats(&self) -> QueueStatsSnapshot {
        let pending_len = self.state.lock().unwrap().pending.len();
        QueueStatsSnapshot {
            drop_full: self.stats.drop_full.swap(0, Ordering::Relaxed),
            drop_age: self.stats.drop_age.swap(0, Ordering::Relaxed),
            drop_need_idr: self.stats.drop_need_idr.swap(0, Ordering::Relaxed),
            tx_frames: self.stats.tx_frames.swap(0, Ordering::Relaxed),
            tx_bytes: self.stats.tx_bytes.swap(0, Ordering::Relaxed),
            ipc_write_us_sum: self.stats.ipc_write_us_sum.swap(0, Ordering::Relaxed),
            ipc_write_us_max: self.stats.ipc_write_us_max.swap(0, Ordering::Relaxed),
            pending_len,
        }
    }

    fn record_tx(&self, bytes: usize, elapsed: Duration) {
        let us = elapsed.as_micros() as u64;
        self.stats.tx_frames.fetch_add(1, Ordering::Relaxed);
        self.stats.tx_bytes.fetch_add(bytes as u64, Ordering::Relaxed);
        self.stats.ipc_write_us_sum.fetch_add(us, Ordering::Relaxed);
        self.stats.ipc_write_us_max.fetch_max(us, Ordering::Relaxed);
    }

    #[cfg(windows)]
    pub fn is_closed(&self) -> bool {
        self.state.lock().unwrap().closed
    }

    /// Blocks the capture thread briefly while the IPC/QUIC writer is busy so
    /// frames are paced smoothly to the link rate without dropping P-frames.
    #[cfg(windows)]
    pub fn wait_for_space(&self, timeout: Duration) -> bool {
        let mut state = self.state.lock().unwrap();
        if state.closed {
            return false;
        }
        if state.pending.len() < BACKPRESSURE_LIMIT {
            return true;
        }
        let (guard, _) = self
            .space
            .wait_timeout_while(state, timeout, |s| {
                !s.closed && s.pending.len() >= BACKPRESSURE_LIMIT
            })
            .unwrap();
        state = guard;
        !state.closed && state.pending.len() < MAX_QUEUED
    }

    #[cfg(any(windows, test))]
    pub fn begin_encode(&self) -> Option<bool> {
        let mut state = self.state.lock().unwrap();
        if state.closed {
            return None;
        }
        if state.pending.len() >= MAX_QUEUED {
            let dropped = state.pending.len() as u64;
            state.pending.clear();
            state.needs_idr = true;
            self.stats.drop_full.fetch_add(dropped, Ordering::Relaxed);
            tracing::warn!(dropped, "host video queue full before encode; clearing and requesting IDR");
            self.space.notify_all();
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
            self.stats.drop_need_idr.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        state.needs_idr = false;
        if state.pending.len() >= MAX_QUEUED {
            let dropped = state.pending.len() as u64;
            state.pending.clear();
            self.stats.drop_full.fetch_add(dropped, Ordering::Relaxed);
            tracing::warn!(dropped, recovery_frame, "host video queue full on publish; clearing");
            self.space.notify_all();
            if !recovery_frame {
                state.needs_idr = true;
                self.stats.drop_need_idr.fetch_add(1, Ordering::Relaxed);
                return false;
            }
        }
        state.pending.push_back(packet);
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
        state.pending.clear();
        state.needs_idr = true;
        self.space.notify_all();
    }

    pub fn close(&self) {
        let mut state = self.state.lock().unwrap();
        state.closed = true;
        state.pending.clear();
        self.ready.notify_one();
        self.space.notify_all();
    }

    async fn next(&self) -> Option<Packet> {
        loop {
            {
                let mut state = self.state.lock().unwrap();
                if state.closed {
                    return None;
                }
                while let Some(packet) = state.pending.pop_front() {
                    self.space.notify_all();
                    let age = packet.queued_at.elapsed();
                    if age <= MAX_AGE {
                        return Some(packet);
                    }
                    let dropped = 1 + state.pending.len() as u64;
                    state.pending.clear();
                    state.needs_idr = true;
                    self.stats.drop_age.fetch_add(dropped, Ordering::Relaxed);
                    tracing::warn!(dropped, age_ms = age.as_millis() as u64, "host video packet expired in queue; requesting IDR");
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
                let write_start = Instant::now();
                let payload_len = packet.payload.len();
                timeout(IO_TIMEOUT, ipc::write_frame(writer, VIDEO, &packet.payload)).await??;
                queue.record_tx(payload_len, write_start.elapsed());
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
        assert_eq!(queue.begin_encode(), Some(false));
        assert!(queue.publish(packet(2), false));
        assert_eq!(queue.begin_encode(), Some(false));
        assert!(queue.publish(packet(3), false));
        // Queue is now full (3 packets); next begin_encode clears and requests IDR.
        assert_eq!(queue.begin_encode(), Some(true));
        assert!(!queue.publish(packet(4), false));
        assert!(queue.publish(packet(5), true));
        assert_eq!(queue.next().await.unwrap().payload, [5]);
        queue.close();
        assert!(queue.next().await.is_none());
    }
}
