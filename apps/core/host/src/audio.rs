//! System audio capture. Windows uses WASAPI loopback on the default render
//! device; other platforms provide a no-op worker. Samples are downmixed to
//! mono, resampled to 16 kHz s16le and framed in 20 ms blocks for IPC kind 5.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use tokio::sync::mpsc;

use crate::ipc::MAX_FRAME;

/// IPC media connection frame kind for audio (stream 20 on the QUIC side).
pub const AUDIO_KIND: u8 = 5;
pub const SAMPLE_RATE: u32 = 16_000;
pub const CHANNELS: u16 = 1;
/// 20 ms at 16 kHz.
pub const FRAME_SAMPLES: usize = 320;
pub const FRAME_BYTES: usize = FRAME_SAMPLES * 2;
/// Bounded capture-to-writer queue: 20 frames = 400 ms.
pub const QUEUE_FRAMES: usize = 20;

const AUDIO_HEADER_LEN: usize = 16;
const IPC_HEADER_LEN: usize = 5;
#[cfg(windows)]
const RETRY_INTERVAL: std::time::Duration = std::time::Duration::from_secs(5);
#[cfg(windows)]
const POLL_INTERVAL: std::time::Duration = std::time::Duration::from_millis(10);

/// Pre-framed IPC packet: 5-byte IPC header, session number, audio header, PCM.
pub struct AudioPacket {
    pub framed: Vec<u8>,
}

/// Serialize one audio frame per `protocol.md` §2.4 plus the IPC session prefix.
pub fn frame(session_id: u64, seq: u64, pcm: &[i16]) -> Vec<u8> {
    let pcm_len = pcm.len() * 2;
    let audio_len = AUDIO_HEADER_LEN + pcm_len;
    let payload_len = 8 + 4 + audio_len;
    debug_assert!(pcm_len <= FRAME_BYTES && payload_len < MAX_FRAME);
    let mut out = Vec::with_capacity(IPC_HEADER_LEN + payload_len);
    // 5-byte IPC frame prefix; length includes the type byte.
    out.extend_from_slice(&((payload_len + 1) as u32).to_le_bytes());
    out.push(AUDIO_KIND);
    out.extend_from_slice(&session_id.to_le_bytes());
    out.extend_from_slice(&(audio_len as u32).to_le_bytes());
    out.extend_from_slice(&seq.to_le_bytes());
    out.extend_from_slice(&SAMPLE_RATE.to_le_bytes());
    out.extend_from_slice(&CHANNELS.to_le_bytes());
    out.push(0); // format: s16le interleaved
    out.push(0); // reserved
    for sample in pcm {
        out.extend_from_slice(&sample.to_le_bytes());
    }
    out
}

fn to_i16(sample: f32) -> i16 {
    (sample.clamp(-1.0, 1.0) * i16::MAX as f32).round() as i16
}

/// Linear-interpolation resampler. `pos` is the next output position measured
/// in input samples relative to `prev`.
pub struct Resampler {
    step: f64,
    pos: f64,
    prev: f32,
    primed: bool,
}

impl Resampler {
    pub fn new(in_rate: u32, out_rate: u32) -> Self {
        Self {
            step: f64::from(in_rate.max(1)) / f64::from(out_rate.max(1)),
            pos: 0.0,
            prev: 0.0,
            primed: false,
        }
    }

    pub fn push(&mut self, sample: f32, out: &mut Vec<f32>) {
        if !self.primed {
            self.prev = sample;
            self.primed = true;
            return;
        }
        while self.pos < 1.0 {
            out.push(self.prev + (sample - self.prev) * self.pos as f32);
            self.pos += self.step;
        }
        self.prev = sample;
        self.pos -= 1.0;
    }

    pub fn process(&mut self, input: &[f32], out: &mut Vec<f32>) {
        out.clear();
        for &sample in input {
            self.push(sample, out);
        }
    }
}

/// Accumulates samples and emits fixed 20 ms frames; leftovers carry over.
#[derive(Default)]
pub struct FrameSplitter {
    pending: Vec<i16>,
}

impl FrameSplitter {
    pub fn push(&mut self, samples: &[i16], out: &mut Vec<[i16; FRAME_SAMPLES]>) {
        for &sample in samples {
            self.pending.push(sample);
            if self.pending.len() == FRAME_SAMPLES {
                let mut frame = [0; FRAME_SAMPLES];
                frame.copy_from_slice(&self.pending);
                out.push(frame);
                self.pending.clear();
            }
        }
    }
}

#[cfg(not(windows))]
pub use fallback::AudioWorker;
#[cfg(windows)]
pub use windows_impl::AudioWorker;

/// Completion gate shared between the audio capture thread and `stop`.
/// `Mutex<bool>` + `Condvar` (not `std::sync::mpsc::Receiver`, which is not
/// `Sync`) so `Host` stays `Send + Sync` for `tokio::spawn`.
#[cfg(windows)]
struct FinishSignal {
    done: std::sync::Mutex<bool>,
    ready: std::sync::Condvar,
}

#[cfg(windows)]
impl FinishSignal {
    fn new() -> Self {
        Self {
            done: std::sync::Mutex::new(false),
            ready: std::sync::Condvar::new(),
        }
    }

    /// Called by the capture thread right before it exits.
    fn signal(&self) {
        let mut done = self
            .done
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        *done = true;
        self.ready.notify_all();
    }

    /// Wait up to `timeout` for `signal`; returns whether it arrived.
    fn wait(&self, timeout: std::time::Duration) -> bool {
        let done = self
            .done
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        if *done {
            return true;
        }
        let (done, _) = self
            .ready
            .wait_timeout(done, timeout)
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        *done
    }
}

/// Wait at most `timeout` for the capture thread to signal completion.
///
/// Returns `true` when the thread finished and was joined. Returns `false`
/// when it is still stuck (for example inside a WASAPI call that never
/// returns): the handle is then dropped, detaching the thread so session
/// teardown and permission updates can proceed without it.
#[cfg(windows)]
fn join_with_timeout(
    finished: Option<Arc<FinishSignal>>,
    thread: Option<std::thread::JoinHandle<()>>,
    timeout: std::time::Duration,
) -> bool {
    let finished = finished.map_or(true, |gate| gate.wait(timeout));
    if let Some(thread) = thread
        && finished
    {
        let _ = thread.join();
    }
    finished
}

#[cfg(windows)]
mod windows_impl {
    use super::*;
    use wasapi::{DeviceEnumerator, Direction, SampleType, StreamMode, WaveFormat};

    pub struct AudioWorker {
        enabled: Arc<AtomicBool>,
        stop: Arc<AtomicBool>,
        /// Signalled by the capture thread right before it exits.
        finished: Option<Arc<FinishSignal>>,
        thread: Option<std::thread::JoinHandle<()>>,
    }

    impl AudioWorker {
        pub fn start(session_id: u64, enabled: bool, tx: mpsc::Sender<AudioPacket>) -> Self {
            let enabled = Arc::new(AtomicBool::new(enabled));
            let stop = Arc::new(AtomicBool::new(false));
            let finished = Arc::new(FinishSignal::new());
            let finished_for_thread = Arc::clone(&finished);
            let thread = {
                let enabled = Arc::clone(&enabled);
                let stop = Arc::clone(&stop);
                match std::thread::Builder::new()
                    .name("nyadesk-audio".into())
                    .spawn(move || {
                        capture_loop(session_id, enabled, stop, tx);
                        finished_for_thread.signal();
                    })
                {
                    Ok(thread) => Some(thread),
                    Err(error) => {
                        tracing::warn!(%error, "failed to spawn system audio capture thread");
                        None
                    }
                }
            };
            Self {
                enabled,
                stop,
                finished: Some(finished),
                thread,
            }
        }

        pub fn set_enabled(&self, enabled: bool) {
            self.enabled.store(enabled, Ordering::Relaxed);
        }

        /// Signal the capture thread to stop and wait at most `timeout` for it
        /// to exit. Returns `false` when the driver is wedged and the thread
        /// had to be detached; teardown must not block on it forever.
        pub fn stop(mut self, timeout: std::time::Duration) -> bool {
            self.stop.store(true, Ordering::Release);
            super::join_with_timeout(self.finished.take(), self.thread.take(), timeout)
        }
    }

    impl Drop for AudioWorker {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::Release);
        }
    }

    /// Interleaved WASAPI mix format conversion.
    #[derive(Clone, Copy, Debug)]
    enum PcmFormat {
        F32,
        I16,
        I32,
        I24In32,
        I24,
    }

    impl PcmFormat {
        fn from_waveformat(format: &WaveFormat) -> anyhow::Result<Self> {
            let bits = format.get_bitspersample();
            let valid = format.get_validbitspersample();
            Ok(match (format.get_subformat()?, bits, valid) {
                (SampleType::Float, 32, _) => Self::F32,
                (SampleType::Int, 16, _) => Self::I16,
                (SampleType::Int, 32, 24) => Self::I24In32,
                (SampleType::Int, 32, _) => Self::I32,
                (SampleType::Int, 24, _) => Self::I24,
                _ => anyhow::bail!("unsupported WASAPI mix format: {format}"),
            })
        }

        fn bytes(self) -> usize {
            match self {
                Self::F32 | Self::I32 | Self::I24In32 => 4,
                Self::I16 => 2,
                Self::I24 => 3,
            }
        }

        fn sample(self, bytes: &[u8]) -> f32 {
            match self {
                Self::F32 => f32::from_le_bytes(bytes[..4].try_into().unwrap()),
                Self::I16 => i16::from_le_bytes(bytes[..2].try_into().unwrap()) as f32 / 32_768.0,
                Self::I32 | Self::I24In32 => {
                    i32::from_le_bytes(bytes[..4].try_into().unwrap()) as f32 / 2_147_483_648.0
                }
                Self::I24 => {
                    // Sign-extend packed 24-bit samples to 32 bits.
                    let raw = i32::from_le_bytes([0, bytes[0], bytes[1], bytes[2]]);
                    let signed = if raw & 0x0080_0000 != 0 {
                        raw - 0x0100_0000
                    } else {
                        raw
                    };
                    signed as f32 / 8_388_608.0
                }
            }
        }

        /// Downmix every frame to one f32 sample by averaging the channels.
        fn decode_mono(self, data: &[u8], channels: usize, out: &mut Vec<f32>) {
            let sample_bytes = self.bytes();
            let frame_bytes = sample_bytes * channels;
            for frame in data.chunks_exact(frame_bytes) {
                let mut sum = 0.0;
                for channel in 0..channels {
                    sum += self.sample(&frame[channel * sample_bytes..]);
                }
                out.push(sum / channels as f32);
            }
        }
    }

    fn sleep_interruptible(stop: &AtomicBool, duration: std::time::Duration) -> bool {
        let deadline = std::time::Instant::now() + duration;
        loop {
            if stop.load(Ordering::Acquire) {
                return false;
            }
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            if left.is_zero() {
                return true;
            }
            std::thread::sleep(left.min(std::time::Duration::from_millis(50)));
        }
    }

    fn capture_loop(
        session_id: u64,
        enabled: Arc<AtomicBool>,
        stop: Arc<AtomicBool>,
        tx: mpsc::Sender<AudioPacket>,
    ) {
        if let Err(error) = wasapi::initialize_mta().ok() {
            tracing::warn!(%error, "WASAPI COM initialization failed");
        }
        let mut seq = 0u64;
        while !stop.load(Ordering::Acquire) {
            match capture_once(session_id, &enabled, &stop, &tx, &mut seq) {
                Ok(()) => tracing::info!(session_id, "WASAPI loopback capture stopped"),
                Err(error) => {
                    tracing::warn!(session_id, %error, "WASAPI loopback capture failed; retrying")
                }
            }
            if !sleep_interruptible(&stop, RETRY_INTERVAL) {
                break;
            }
        }
    }

    fn capture_once(
        session_id: u64,
        enabled: &AtomicBool,
        stop: &AtomicBool,
        tx: &mpsc::Sender<AudioPacket>,
        seq: &mut u64,
    ) -> anyhow::Result<()> {
        let enumerator = DeviceEnumerator::new()?;
        let device = enumerator.get_default_device(Direction::Render)?;
        let mut client = device.get_iaudioclient()?;
        let format = client.get_mixformat()?;
        let channels = usize::from(format.get_nchannels()).max(1);
        let rate = format.get_samplespersec();
        let blockalign = format.get_blockalign() as usize;
        anyhow::ensure!(blockalign > 1, "WASAPI reported an invalid block alignment");
        let pcm = PcmFormat::from_waveformat(&format)?;
        let (period, _) = client.get_device_period()?;
        client.initialize_client(
            &format,
            Direction::Capture,
            StreamMode::PollingShared {
                autoconvert: false,
                buffer_duration_hns: period.max(0),
            },
            None,
        )?;
        let capture = client.get_audiocaptureclient()?;
        client.start_stream()?;
        tracing::info!(
            session_id,
            rate,
            channels,
            ?pcm,
            "WASAPI loopback capture started"
        );

        let mut resampler = Resampler::new(rate, SAMPLE_RATE);
        let mut splitter = FrameSplitter::default();
        let mut mono = Vec::with_capacity(1024);
        let mut resampled = Vec::with_capacity(1024);
        let mut converted = Vec::with_capacity(1024);
        let mut frames = Vec::new();
        let mut raw = Vec::new();
        let mut dropped = 0u64;

        while !stop.load(Ordering::Acquire) {
            let pending = capture.get_next_packet_size()?.unwrap_or(0);
            if pending == 0 {
                std::thread::sleep(POLL_INTERVAL);
                continue;
            }
            // Never size a buffer from a driver-reported frame count beyond one second.
            let packet_frames = (pending as usize).min(rate.max(1) as usize);
            let byte_len = packet_frames * blockalign;
            raw.resize(byte_len, 0);
            let (frames_read, _) = capture.read_from_device(&mut raw)?;
            if frames_read == 0 || !enabled.load(Ordering::Relaxed) {
                continue;
            }
            let byte_len = frames_read as usize * blockalign;
            mono.clear();
            pcm.decode_mono(&raw[..byte_len], channels, &mut mono);
            resampler.process(&mono, &mut resampled);
            converted.clear();
            converted.extend(resampled.iter().map(|&sample| to_i16(sample)));
            frames.clear();
            splitter.push(&converted, &mut frames);
            for samples in &frames {
                *seq = seq.wrapping_add(1);
                let packet = AudioPacket {
                    framed: super::frame(session_id, *seq, samples),
                };
                if tx.try_send(packet).is_err() {
                    dropped += 1;
                    if dropped == 1 || dropped % 250 == 0 {
                        tracing::debug!(
                            session_id,
                            dropped,
                            "dropping audio frames: write queue full"
                        );
                    }
                }
            }
        }
        client.stop_stream().ok();
        Ok(())
    }
}

#[cfg(not(windows))]
mod fallback {
    use super::*;

    /// Non-Windows stub: no system audio capture is implemented yet.
    pub struct AudioWorker {
        enabled: Arc<AtomicBool>,
    }

    impl AudioWorker {
        pub fn start(_session_id: u64, enabled: bool, _tx: mpsc::Sender<AudioPacket>) -> Self {
            Self {
                enabled: Arc::new(AtomicBool::new(enabled)),
            }
        }

        pub fn set_enabled(&self, enabled: bool) {
            self.enabled.store(enabled, Ordering::Relaxed);
        }

        pub fn stop(self, _timeout: std::time::Duration) -> bool {
            true
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resampler_converts_48k_to_16k_at_the_expected_rate() {
        let mut resampler = Resampler::new(48_000, SAMPLE_RATE);
        let mut out = Vec::new();
        let input: Vec<f32> = (0..4800).map(|n| n as f32).collect();
        resampler.process(&input, &mut out);
        // 100 ms in, 100 ms out; one input sample of interpolation latency.
        assert_eq!(out.len(), 1600);
        for (index, sample) in out.iter().enumerate() {
            assert!((sample - (index * 3) as f32).abs() <= 6.0);
        }
    }

    #[test]
    fn resampler_keeps_continuous_phase_across_batches() {
        let mut batched = Resampler::new(44_100, SAMPLE_RATE);
        let mut whole = Resampler::new(44_100, SAMPLE_RATE);
        let input: Vec<f32> = (0..4410).map(|n| (n as f32 * 0.01).sin()).collect();
        let mut batched_out = Vec::new();
        for chunk in input.chunks(123) {
            let mut part = Vec::new();
            batched.process(chunk, &mut part);
            batched_out.extend(part);
        }
        let mut whole_out = Vec::new();
        whole.process(&input, &mut whole_out);
        assert_eq!(batched_out.len(), whole_out.len());
        for (a, b) in batched_out.iter().zip(&whole_out) {
            assert!((a - b).abs() < 1e-6);
        }
    }

    #[test]
    fn framer_emits_fixed_20ms_frames_and_keeps_leftovers() {
        let mut splitter = FrameSplitter::default();
        let mut frames = Vec::new();

        let samples: Vec<i16> = (0..320).collect();
        splitter.push(&samples, &mut frames);
        assert_eq!(frames.len(), 1);
        assert_eq!(&frames[0][..], &samples[..]);

        frames.clear();
        let more: Vec<i16> = (1000..1480).collect();
        splitter.push(&more, &mut frames);
        assert_eq!(frames.len(), 1);
        assert_eq!((frames[0][0], frames[0][319]), (1000, 1319));

        frames.clear();
        let tail: Vec<i16> = (1480..1640).collect();
        splitter.push(&tail, &mut frames);
        assert_eq!(frames.len(), 1);
        assert_eq!((frames[0][0], frames[0][319]), (1320, 1639));
    }

    #[test]
    fn audio_packet_layout_matches_the_ipc_contract() {
        let pcm = vec![1i16; FRAME_SAMPLES];
        let framed = frame(42, 7, &pcm);
        let payload_len = 8 + 4 + AUDIO_HEADER_LEN + FRAME_BYTES;
        assert_eq!(framed.len(), IPC_HEADER_LEN + payload_len);
        assert_eq!(&framed[..4], &((payload_len + 1) as u32).to_le_bytes());
        assert_eq!(framed[4], AUDIO_KIND);

        let payload = &framed[IPC_HEADER_LEN..];
        assert_eq!(&payload[..8], &42u64.to_le_bytes());
        assert_eq!(
            &payload[8..12],
            &((AUDIO_HEADER_LEN + FRAME_BYTES) as u32).to_le_bytes()
        );
        assert_eq!(&payload[12..20], &7u64.to_le_bytes());
        assert_eq!(&payload[20..24], &16_000u32.to_le_bytes());
        assert_eq!(&payload[24..26], &1u16.to_le_bytes());
        assert_eq!(payload[26], 0);
        assert_eq!(payload[27], 0);
        assert_eq!(&payload[28..30], &1i16.to_le_bytes());
        assert_eq!(payload.len(), payload_len);
    }

    #[test]
    fn sample_conversion_clamps_and_rounds() {
        assert_eq!(to_i16(0.0), 0);
        assert_eq!(to_i16(1.0), i16::MAX);
        assert_eq!(to_i16(-1.0), -i16::MAX);
        assert_eq!(to_i16(2.0), i16::MAX);
        assert_eq!(to_i16(-2.0), -i16::MAX);
    }

    #[cfg(windows)]
    #[test]
    #[ignore = "requires a Windows audio endpoint"]
    fn wasapi_loopback_produces_audio_packets() {
        let (tx, mut rx) = mpsc::channel(32);
        let worker = AudioWorker::start(7, true, tx);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(3);
        let mut packet = None;
        while std::time::Instant::now() < deadline {
            if let Ok(received) = rx.try_recv() {
                packet = Some(received);
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }
        assert!(worker.stop(std::time::Duration::from_secs(2)));
        let packet = packet.expect("WASAPI loopback produced no audio packets");
        assert_eq!(packet.framed[4], AUDIO_KIND);
        assert_eq!(
            packet.framed.len(),
            IPC_HEADER_LEN + 8 + 4 + AUDIO_HEADER_LEN + FRAME_BYTES
        );
        assert_eq!(&packet.framed[5..13], &7u64.to_le_bytes());
    }

    #[cfg(windows)]
    #[test]
    fn join_with_timeout_joins_prompt_threads_and_detaches_stuck_ones() {
        // A thread that exits promptly is joined and reported as stopped.
        let done = Arc::new(FinishSignal::new());
        let done_for_thread = Arc::clone(&done);
        let prompt = std::thread::spawn(move || {
            done_for_thread.signal();
        });
        assert!(join_with_timeout(
            Some(done),
            Some(prompt),
            std::time::Duration::from_secs(1)
        ));

        // A thread wedged in a driver call must not hold the caller past the
        // timeout; the handle is dropped (detached) instead of joined.
        let stuck_gate = Arc::new(FinishSignal::new());
        let release = Arc::new(AtomicBool::new(false));
        let release_for_thread = Arc::clone(&release);
        let stuck = std::thread::spawn(move || {
            while !release_for_thread.load(Ordering::Acquire) {
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
        });
        let started = std::time::Instant::now();
        let stopped = join_with_timeout(
            Some(Arc::clone(&stuck_gate)),
            Some(stuck),
            std::time::Duration::from_millis(50),
        );
        let elapsed = started.elapsed();
        assert!(!stopped, "a stuck thread must be reported as not stopped");
        assert!(
            elapsed < std::time::Duration::from_secs(1),
            "stop waited {elapsed:?} for a stuck thread"
        );
        assert!(!stuck_gate.wait(std::time::Duration::from_millis(1)));
        release.store(true, Ordering::Release);
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
}
