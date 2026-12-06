use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use nyadesk_core::capture::DesktopCapture;
use nyadesk_core::convert::bgra_to_i420;
use nyadesk_core::encode::h264::{AccessUnit, H264Encoder, MAX_HEIGHT, MAX_WIDTH};
use nyadesk_core::frame::{Frame, FrameData};

use crate::CaptureOptions;
use crate::media::{Packet, Queue};

const IDR_INTERVAL: Duration = Duration::from_secs(2);

pub struct Clock {
    start: Instant,
    seq: AtomicU64,
}

impl Default for Clock {
    fn default() -> Self {
        Self {
            start: Instant::now(),
            seq: AtomicU64::new(0),
        }
    }
}

impl Clock {
    fn stamp(&self, frame: &mut Frame) {
        frame.seq = self.seq.fetch_add(1, Ordering::Relaxed);
        frame.pts_us = self.start.elapsed().as_micros() as u64;
    }
}

pub fn stream(
    id: u64,
    options: CaptureOptions,
    queue: Arc<Queue>,
    clock: Arc<Clock>,
) -> Result<()> {
    let mut pipeline = Pipeline::new(options);
    let mut last_idr = None;
    let mut errors = 0;
    while !queue.is_closed() {
        let began = Instant::now();
        let changed = match pipeline.grab() {
            Ok(changed) => changed,
            Err(error) => {
                // Core first attempts to recover DXGI duplication internally.
                // If it still fails, drop all desktop-dependent state and reopen.
                pipeline.reset();
                if errors == 0 || errors % 12 == 0 {
                    tracing::warn!(session_id = id, error = %format_args!("{error:#}"), "reopening desktop capture");
                }
                errors += 1;
                if errors >= 60 {
                    return Err(error.context("desktop capture did not recover"));
                }
                std::thread::sleep(Duration::from_millis(250));
                continue;
            }
        };
        if changed {
            errors = 0;
        }
        let periodic_idr = last_idr.is_none_or(|time: Instant| time.elapsed() >= IDR_INTERVAL);
        if pipeline.frame.is_some() && (changed || periodic_idr || queue.waiting_for_idr()) {
            let Some(needs_idr) = queue.begin_encode() else {
                break;
            };
            match pipeline.encode(&clock, periodic_idr || needs_idr) {
                Ok(Some(unit)) => {
                    let recovery_frame = unit.keyframe && unit.has_config;
                    // The queue's deadline measures IPC backlog, independent of how
                    // long DXGI and the software encoder took to produce this unit.
                    match Packet::new(id, unit, Instant::now()) {
                        Ok(packet) => {
                            if queue.publish(packet, recovery_frame) && recovery_frame {
                                last_idr = Some(Instant::now());
                            }
                        }
                        Err(error) => {
                            tracing::warn!(%error, "discarding video frame");
                            queue.request_idr();
                        }
                    }
                }
                Ok(None) => {}
                Err(error) => return Err(error),
            }
        }
        std::thread::sleep(pipeline.period.saturating_sub(began.elapsed()));
    }
    Ok(())
}

struct Pipeline {
    options: CaptureOptions,
    period: Duration,
    capture: Option<DesktopCapture>,
    encoder: Option<H264Encoder>,
    dimensions: Option<(u32, u32)>,
    frame: Option<Frame>,
    /// DXGI can hand out an initial all-black texture while duplication
    /// starts; skip those until the first visible frame becomes the codec
    /// reference (same rule the core self-test uses).
    accepted_first_frame: bool,
}

impl Pipeline {
    fn new(options: CaptureOptions) -> Self {
        Self {
            options,
            period: Duration::from_nanos(1_000_000_000 / u64::from(options.fps)),
            capture: None,
            encoder: None,
            dimensions: None,
            frame: None,
            accepted_first_frame: false,
        }
    }

    fn reset(&mut self) {
        self.capture = None;
        self.encoder = None;
        self.dimensions = None;
        self.frame = None;
        self.accepted_first_frame = false;
    }

    fn grab(&mut self) -> Result<bool> {
        if self.capture.is_none() {
            self.capture = Some(DesktopCapture::new().context("open DXGI primary display")?);
        }
        let Some(frame) = self
            .capture
            .as_mut()
            .unwrap()
            .next_frame(self.period)
            .context("capture desktop")?
        else {
            return Ok(false);
        };
        if !self.accepted_first_frame {
            if !frame_is_visible(&frame) {
                tracing::debug!("skipping all-black initial DXGI frame");
                return Ok(false);
            }
            self.accepted_first_frame = true;
        }
        let dimensions = (frame.width, frame.height);
        if self.dimensions != Some(dimensions) {
            self.encoder = None;
            self.dimensions = Some(dimensions);
        }
        let frame = fit_encoder(frame, self.options.max_width, self.options.max_height)?;
        self.frame = Some(bgra_to_i420(&frame).context("convert BGRA to I420")?);
        Ok(true)
    }

    fn encode(&mut self, clock: &Clock, force_idr: bool) -> Result<Option<AccessUnit>> {
        let frame = self.frame.as_mut().context("no captured frame")?;
        if self.encoder.is_none() {
            tracing::info!(
                width = frame.width,
                height = frame.height,
                fps = self.options.fps,
                "starting H.264 encoder"
            );
            let encoder = H264Encoder::new_with_codec(
                self.options.bitrate_bps,
                self.options.fps,
                self.options.codec,
            )
            .context("initialize video encoder")?;
            tracing::info!(
                hardware = encoder.is_hardware(),
                codec = ?encoder.codec(),
                "video encoder backend selected"
            );
            self.encoder = Some(encoder);
        }
        clock.stamp(frame);
        let encoder = self.encoder.as_mut().unwrap();
        if force_idr {
            encoder.force_intra_frame();
        }
        encoder.encode(frame).context("encode H.264 access unit")
    }
}

fn encoder_size(w: u32, h: u32, cap_width: u32, cap_height: u32) -> Result<(usize, usize)> {
    ensure!(w > 0 && h > 0, "empty capture dimensions");
    let (w, h) = (u64::from(w), u64::from(h));
    let max_w = u64::from(cap_width.min(MAX_WIDTH).max(2));
    let max_h = u64::from(cap_height.min(MAX_HEIGHT).max(2));
    let (w, h) = if w <= max_w && h <= max_h {
        (w, h)
    } else if w * max_h > h * max_w {
        (max_w, h * max_w / w)
    } else {
        (w * max_h / h, max_h)
    };
    Ok(((w as usize & !1).max(2), (h as usize & !1).max(2)))
}

fn frame_is_visible(frame: &Frame) -> bool {
    let FrameData::Bgra { stride, pixels } = &frame.data else {
        return true;
    };
    let height = frame.height as usize;
    let width = frame.width as usize;
    // Sampled scan: enough to tell a black texture from a lit desktop
    // without touching every one of the 16 MiB.
    let mut y = 0;
    while y < height {
        let row = y * *stride;
        let mut x = 0;
        while x < width {
            let i = row + x * 4;
            if i + 2 < pixels.len() && pixels[i] as u32 + pixels[i + 1] as u32 + pixels[i + 2] as u32 > 24 {
                return true;
            }
            x += 16;
        }
        y += 16;
    }
    false
}

fn fit_encoder(mut frame: Frame, max_width: u32, max_height: u32) -> Result<Frame> {
    let (width, height) = encoder_size(frame.width, frame.height, max_width, max_height)?;
    let (src_w, src_h) = (frame.width as usize, frame.height as usize);
    if (src_w, src_h) == (width, height) {
        return Ok(frame);
    }
    let FrameData::Bgra { stride, pixels } = &frame.data else {
        anyhow::bail!("capture returned a non-BGRA frame");
    };
    let row_bytes = src_w.checked_mul(4).context("BGRA row overflows")?;
    let required = stride
        .checked_mul(src_h - 1)
        .and_then(|offset| offset.checked_add(row_bytes));
    ensure!(
        *stride >= row_bytes && required.is_some_and(|bytes| pixels.len() >= bytes),
        "invalid BGRA layout"
    );
    let dest_stride = width * 4;
    let mut dest = vec![0; dest_stride * height];
    let columns: Vec<_> = (0..width)
        .map(|x| (x as u64 * src_w as u64 / width as u64) as usize * 4)
        .collect();
    for (y, row) in dest.chunks_exact_mut(dest_stride).enumerate() {
        let source_y = (y as u64 * src_h as u64 / height as u64) as usize;
        let source_row = &pixels[source_y * stride..][..row_bytes];
        for (pixel, &offset) in row.as_chunks_mut::<4>().0.iter_mut().zip(&columns) {
            pixel.copy_from_slice(&source_row[offset..offset + 4]);
        }
    }
    frame.width = width as u32;
    frame.height = height as u32;
    frame.data = FrameData::Bgra {
        stride: dest_stride,
        pixels: dest,
    };
    Ok(frame)
}

pub fn self_test(options: CaptureOptions) -> Result<()> {
    const TARGET: u32 = 30;
    let mut pipeline = Pipeline::new(options);
    let clock = Clock::default();
    let start = Instant::now();
    let mut frames = 0;
    let mut captures = 0;
    let mut bytes = 0;
    let mut keyframes = 0;
    let mut processing = Duration::ZERO;
    while frames < TARGET && start.elapsed() < Duration::from_secs(45) {
        let began = Instant::now();
        let changed = pipeline.grab()?;
        captures += u32::from(changed);
        // A static desktop yields DXGI timeouts. Exercise the encoder using
        // the latest actual desktop frame when there is no new frame.
        if pipeline.frame.is_some()
            && let Some(unit) = pipeline.encode(&clock, false)?
        {
            frames += 1;
            bytes += unit.annex_b.len();
            keyframes += u32::from(unit.keyframe);
            processing += began.elapsed();
        }
        std::thread::sleep(pipeline.period.saturating_sub(began.elapsed()));
    }
    println!(
        "self-test: frames={frames} captured={captures} bytes={bytes} keyframes={keyframes} avg_ms={:.2}",
        processing.as_secs_f64() * 1_000.0 / f64::from(frames.max(1)),
    );
    ensure!(
        frames == TARGET && keyframes > 0,
        "self-test expected {TARGET} encoded frames and at least one keyframe"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fits_encoder_without_upscaling_normal_displays() {
        assert_eq!(encoder_size(1920, 1080, MAX_WIDTH, MAX_HEIGHT).unwrap(), (1920, 1080));
        assert_eq!(encoder_size(2560, 1440, MAX_WIDTH, MAX_HEIGHT).unwrap(), (2560, 1440));
        assert_eq!(encoder_size(7680, 4320, MAX_WIDTH, MAX_HEIGHT).unwrap(), (3840, 2160));
        assert_eq!(encoder_size(2560, 1600, 1280, 720).unwrap(), (1152, 720));
        assert_eq!(encoder_size(1280, 720, 1280, 720).unwrap(), (1280, 720));
        assert_eq!(encoder_size(2560, 3840, MAX_WIDTH, MAX_HEIGHT).unwrap(), (1440, 2160));
        assert_eq!(encoder_size(1919, 1079, MAX_WIDTH, MAX_HEIGHT).unwrap(), (1918, 1078));
        assert!(encoder_size(0, 1080, MAX_WIDTH, MAX_HEIGHT).is_err());
    }
}
