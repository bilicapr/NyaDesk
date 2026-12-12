use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use anyhow::Result;
use nyadesk_core::frame::{ColorRange, ColorSpace};
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio::sync::{Notify, mpsc, watch};
use tokio::time::timeout;

use crate::audio::AudioPacket;
use crate::ipc::{self, IO_TIMEOUT, VIDEO};

/// Drop queued frames older than 200 ms so interactive latency never balloons
/// into multi-second stalls.
pub const MAX_AGE: Duration = Duration::from_millis(200);
const MAX_QUEUED: usize = 3;
/// Capture pauses once this many encoded frames are already awaiting IPC/QUIC
/// write, providing smooth backpressure instead of dropping P-frames into an
/// IDR storm.
const BACKPRESSURE_LIMIT: usize = 2;

/// 30-byte video header `flags` (offset 16 of video payload) bit definitions.
/// Locked cross-module contract (#13), 100% backward compatible with v0.2.0:
/// - bit 0 (0x01): FLAG_KEYFRAME (IDR)
/// - bit 1 (0x02): FLAG_CONFIG (SPS/PPS/VPS present)
/// - bit 2 (0x04): FLAG_SCREEN_CHANGED
/// - bits 3..4 (0x18): CODEC_ID (0=legacy/auto, 1=H.264, 2=HEVC, 3=AV1)
/// - bit 5 (0x20): FLAG_COLOR_BT709 (0=BT.601, 1=BT.709)
/// - bit 6 (0x40): FLAG_COLOR_FULL_RANGE (0=Limited, 1=Full)
/// - bit 7 (0x80): reserved (0)
pub const FLAG_KEYFRAME: u8 = 1 << 0;
pub const FLAG_CONFIG: u8 = 1 << 1;
pub const FLAG_SCREEN_CHANGED: u8 = 1 << 2;
pub const FLAG_COLOR_BT709: u8 = 1 << 5;
pub const FLAG_COLOR_FULL_RANGE: u8 = 1 << 6;

const IPC_HEADER_LEN: usize = 5;
const VIDEO_HEADER_LEN: usize = 30;

pub struct Packet {
    pub queued_at: Instant,
    /// Pre-framed IPC packet: 5-byte IPC header + 30-byte video header + Annex-B.
    /// Written in a single syscall by [`write_stream`].
    pub framed: Vec<u8>,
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
            unit.annex_b.len() < ipc::MAX_FRAME - VIDEO_HEADER_LEN,
            "oversize video access unit"
        );
        let payload_len = VIDEO_HEADER_LEN + unit.annex_b.len();
        let mut framed = Vec::with_capacity(IPC_HEADER_LEN + payload_len);
        // 5-byte IPC frame prefix
        framed.extend_from_slice(&((payload_len + 1) as u32).to_le_bytes());
        framed.push(VIDEO);

        // 30-byte video payload header
        let mut flags = 0u8;
        if unit.keyframe {
            flags |= FLAG_KEYFRAME;
        }
        if unit.has_config {
            flags |= FLAG_CONFIG;
        }
        flags |= (unit.codec.wire_id() & 0x03) << 3;
        if unit.color_space == ColorSpace::Bt709 {
            flags |= FLAG_COLOR_BT709;
        }
        if unit.color_range == ColorRange::Full {
            flags |= FLAG_COLOR_FULL_RANGE;
        }

        framed.extend_from_slice(&session_id.to_le_bytes());
        framed.extend_from_slice(&unit.seq.to_le_bytes());
        framed.push(flags);
        framed.push(unit.screen);
        framed.extend_from_slice(&width.to_le_bytes());
        framed.extend_from_slice(&height.to_le_bytes());
        framed.extend_from_slice(&unit.pts_us.to_le_bytes());
        framed.extend_from_slice(&unit.annex_b);
        Ok(Self { queued_at, framed })
    }

    #[cfg(test)]
    pub fn payload(&self) -> &[u8] {
        &self.framed[IPC_HEADER_LEN..]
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
    closed_flag: AtomicBool,
    needs_idr_flag: AtomicBool,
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
    #[cfg(any(windows, target_os = "linux", target_os = "macos", test))]
    pub fn new() -> Self {
        Self {
            state: Mutex::new(State {
                needs_idr: true,
                ..State::default()
            }),
            closed_flag: AtomicBool::new(false),
            needs_idr_flag: AtomicBool::new(true),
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
        self.stats
            .tx_bytes
            .fetch_add(bytes as u64, Ordering::Relaxed);
        self.stats.ipc_write_us_sum.fetch_add(us, Ordering::Relaxed);
        self.stats.ipc_write_us_max.fetch_max(us, Ordering::Relaxed);
    }

    #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
    pub fn is_closed(&self) -> bool {
        self.closed_flag.load(Ordering::Acquire)
    }

    /// Blocks the encoder thread briefly while the IPC/QUIC writer is busy so
    /// frames are paced smoothly to the link rate without dropping P-frames.
    /// Returns `true` only when `pending.len() < BACKPRESSURE_LIMIT` (fixing
    /// the previous timeout false-positive when `pending.len() == 2`).
    #[cfg(any(windows, target_os = "linux", target_os = "macos", test))]
    pub fn wait_for_space(&self, wait: Duration) -> bool {
        let mut state = self.state.lock().unwrap();
        if state.closed {
            return false;
        }
        if state.pending.len() < BACKPRESSURE_LIMIT {
            return true;
        }
        let (guard, wait_res) = self
            .space
            .wait_timeout_while(state, wait, |s| {
                !s.closed && s.pending.len() >= BACKPRESSURE_LIMIT
            })
            .unwrap();
        state = guard;
        !state.closed && !wait_res.timed_out() && state.pending.len() < BACKPRESSURE_LIMIT
    }

    #[cfg(any(windows, target_os = "linux", target_os = "macos", test))]
    pub fn begin_encode(&self) -> Option<bool> {
        let mut state = self.state.lock().unwrap();
        if state.closed {
            return None;
        }
        if state.pending.len() >= MAX_QUEUED {
            let dropped = state.pending.len() as u64;
            state.pending.clear();
            state.needs_idr = true;
            self.needs_idr_flag.store(true, Ordering::Release);
            self.stats.drop_full.fetch_add(dropped, Ordering::Relaxed);
            tracing::warn!(
                dropped,
                "host video queue full before encode; clearing and requesting IDR"
            );
            self.space.notify_all();
        }
        Some(state.needs_idr)
    }

    #[cfg(any(windows, target_os = "linux", target_os = "macos", test))]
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
        self.needs_idr_flag.store(false, Ordering::Release);
        if state.pending.len() >= MAX_QUEUED {
            let dropped = state.pending.len() as u64;
            state.pending.clear();
            self.stats.drop_full.fetch_add(dropped, Ordering::Relaxed);
            tracing::warn!(
                dropped,
                recovery_frame,
                "host video queue full on publish; clearing"
            );
            self.space.notify_all();
            if !recovery_frame {
                state.needs_idr = true;
                self.needs_idr_flag.store(true, Ordering::Release);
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
        self.needs_idr_flag.load(Ordering::Acquire)
    }

    #[cfg(any(windows, target_os = "linux", target_os = "macos"))]
    pub fn request_idr(&self) {
        let mut state = self.state.lock().unwrap();
        state.pending.clear();
        state.needs_idr = true;
        self.needs_idr_flag.store(true, Ordering::Release);
        self.space.notify_all();
    }

    pub fn close(&self) {
        let mut state = self.state.lock().unwrap();
        state.closed = true;
        self.closed_flag.store(true, Ordering::Release);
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
                    self.needs_idr_flag.store(true, Ordering::Release);
                    self.stats.drop_age.fetch_add(dropped, Ordering::Relaxed);
                    tracing::warn!(
                        dropped,
                        age_ms = age.as_millis() as u64,
                        "host video packet expired in queue; requesting IDR"
                    );
                }
            }
            self.ready.notified().await;
        }
    }
}

pub async fn write_stream(
    writer: &mut (impl AsyncWrite + Unpin),
    mut active: watch::Receiver<Option<Arc<Queue>>>,
    mut audio: mpsc::Receiver<AudioPacket>,
) -> Result<()> {
    let mut last_screen = None;
    let mut audio_open = true;
    loop {
        let queue = active.borrow_and_update().clone();
        if let Some(queue) = queue {
            loop {
                tokio::select! {
                    biased;
                    packet = queue.next() => {
                        let Some(mut packet) = packet else { break };
                        let payload = &mut packet.framed[IPC_HEADER_LEN..];
                        let mut screen = [0; 13];
                        screen[..8].copy_from_slice(&payload[..8]);
                        screen[8..].copy_from_slice(&payload[17..22]);
                        if last_screen != Some(screen) {
                            payload[16] |= FLAG_SCREEN_CHANGED;
                        }
                        let payload_len = payload.len();
                        // Single coalesced write_all for 5B IPC header + 30B video header + Annex-B.
                        let write_start = Instant::now();
                        timeout(IO_TIMEOUT, writer.write_all(&packet.framed)).await??;
                        queue.record_tx(payload_len, write_start.elapsed());
                        last_screen = Some(screen);
                    }
                    // Audio is pre-framed by the capture thread; drop-order is handled there.
                    packet = audio.recv(), if audio_open => match packet {
                        Some(packet) => {
                            timeout(IO_TIMEOUT, writer.write_all(&packet.framed)).await??;
                        }
                        None => audio_open = false,
                    },
                }
            }
        }
        // No active video queue (or it just closed): wait for the next session and
        // discard any audio queued by the previous one.
        if audio_open {
            tokio::select! {
                biased;
                changed = active.changed() => {
                    if changed.is_err() {
                        writer.shutdown().await?;
                        return Ok(());
                    }
                }
                packet = audio.recv() => {
                    if packet.is_none() {
                        audio_open = false;
                    }
                }
            }
        } else if active.changed().await.is_err() {
            writer.shutdown().await?;
            return Ok(());
        }
    }
}

/// Reads the media connection's inbound frames. `nyadesk-net` pushes verified
/// file-stream chunks here as type 6 frames; anything else is discarded so a
/// newer peer never breaks the host.
pub async fn read_stream(
    reader: &mut (impl AsyncRead + Unpin),
    files: crate::file_transfer::Sender,
) -> Result<()> {
    let mut unknown = 0u64;
    loop {
        let Some((kind, payload)) = ipc::read_frame(reader).await? else {
            anyhow::bail!("media IPC disconnected");
        };
        match kind {
            ipc::FILE => {
                let Some((session, data)) = crate::file_transfer::parse_frame(&payload) else {
                    tracing::debug!(bytes = payload.len(), "discarding malformed file IPC frame");
                    continue;
                };
                if data.is_empty() {
                    files
                        .send(crate::file_transfer::Command::Eof { session })
                        .await;
                } else {
                    files
                        .send(crate::file_transfer::Command::Data {
                            session,
                            chunk: data.to_vec(),
                        })
                        .await;
                }
            }
            kind => {
                unknown += 1;
                tracing::debug!(kind, unknown, "discarding unknown media IPC frame");
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use nyadesk_core::encode::h264::{AccessUnit, Codec};

    #[test]
    fn serializes_video_header_in_protocol_order_with_codec_and_color_flags() {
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
                codec: Codec::Hevc,
                color_space: ColorSpace::Bt709,
                color_range: ColorRange::Limited,
                annex_b: vec![0, 0, 0, 1, 0x65],
            },
            Instant::now(),
        )
        .unwrap();
        // 5B IPC header: length = 35 + 1 = 36, type = VIDEO(2)
        assert_eq!(&packet.framed[..4], &36u32.to_le_bytes());
        assert_eq!(packet.framed[4], VIDEO);

        let payload = packet.payload();
        assert_eq!(payload.len(), 35);
        assert_eq!(&payload[..8], &42u64.to_le_bytes());
        assert_eq!(&payload[8..16], &3u64.to_le_bytes());
        // keyframe(1) | config(2) | HEVC(2 << 3 = 16) | BT709(32) = 51
        let expected_flags = FLAG_KEYFRAME | FLAG_CONFIG | (2 << 3) | FLAG_COLOR_BT709;
        assert_eq!(&payload[16..18], &[expected_flags, 0]);
        assert_eq!(&payload[18..20], &2560u16.to_le_bytes());
        assert_eq!(&payload[20..22], &1440u16.to_le_bytes());
        assert_eq!(&payload[22..30], &77u64.to_le_bytes());
        assert_eq!(&payload[30..], &[0, 0, 0, 1, 0x65]);
    }

    #[tokio::test]
    async fn replacing_unsent_frame_requires_a_new_keyframe_and_wait_for_space_honors_limit() {
        let packet = |byte| Packet {
            queued_at: Instant::now(),
            framed: vec![0, 0, 0, 0, VIDEO, byte],
        };
        let queue = Queue::new();
        assert_eq!(queue.begin_encode(), Some(true));
        assert!(queue.publish(packet(1), true));
        assert!(queue.wait_for_space(Duration::from_millis(5)));
        assert_eq!(queue.begin_encode(), Some(false));
        assert!(queue.publish(packet(2), false));
        // Queue now has 2 packets (== BACKPRESSURE_LIMIT): wait_for_space must time out and return false.
        assert!(!queue.wait_for_space(Duration::from_millis(10)));
        assert_eq!(queue.begin_encode(), Some(false));
        assert!(queue.publish(packet(3), false));
        // Queue is now full (3 packets); next begin_encode clears and requests IDR.
        assert_eq!(queue.begin_encode(), Some(true));
        assert!(!queue.publish(packet(4), false));
        assert!(queue.publish(packet(5), true));
        assert_eq!(queue.next().await.unwrap().payload(), &[5]);
        queue.close();
        assert!(queue.next().await.is_none());
    }

    #[tokio::test]
    async fn routes_file_frames_to_the_transfer_worker_and_ignores_unknown_kinds() {
        let (mut tx, mut rx) = tokio::io::duplex(4096);
        let (files, mut commands) = crate::file_transfer::Sender::test_channel();
        let reader = tokio::spawn(async move { read_stream(&mut rx, files).await });

        let mut chunk = 42u64.to_le_bytes().to_vec();
        chunk.extend_from_slice(b"payload");
        ipc::write_frame(&mut tx, ipc::FILE, &chunk).await.unwrap();
        ipc::write_frame(&mut tx, ipc::FILE, &42u64.to_le_bytes())
            .await
            .unwrap();
        ipc::write_frame(&mut tx, 99, b"ignored").await.unwrap();
        ipc::write_frame(&mut tx, ipc::FILE, b"short").await.unwrap();
        drop(tx);
        assert!(reader.await.unwrap().is_err());

        assert!(matches!(
            commands.recv().await,
            Some(crate::file_transfer::Command::Data { session: 42, chunk })
                if chunk == b"payload"
        ));
        assert!(matches!(
            commands.recv().await,
            Some(crate::file_transfer::Command::Eof { session: 42 })
        ));
        assert!(commands.recv().await.is_none());
    }
}
