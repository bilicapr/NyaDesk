use std::io;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use nyadesk_core::convert::bgra_to_i420_scaled_into;
use nyadesk_core::encode::h264::H264Encoder;
use nyadesk_core::frame::{ColorRange, ColorSpace, Frame, FrameData};
use tokio::sync::watch;

use crate::CaptureOptions;
use crate::input::Event;
use crate::media::{Packet, Queue};

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "linux")]
mod wayland;
#[cfg(target_os = "linux")]
mod x11;

const AUTH_TIMEOUT: Duration = Duration::from_secs(30);
const FRAME_TIMEOUT: Duration = Duration::from_secs(8);
const MAX_CAPTURE_PIXELS: usize = 7680 * 4320;
#[cfg(target_os = "linux")]
const INPUT_TIMEOUT: Duration = Duration::from_millis(400);

pub(crate) struct Desktop {
    pub source: Option<Source>,
    pub access: Access,
    visible: Arc<AtomicBool>,
}

pub(crate) enum Source {
    #[cfg(target_os = "macos")]
    Mac(macos::Capture),
    #[cfg(target_os = "linux")]
    X11(x11::Capture),
    #[cfg(target_os = "linux")]
    Wayland(wayland::Capture),
}

/// The authorization and input handle live on the host loop, not on the
/// video worker. Keep the portal alive for view-only sessions too.
pub(crate) enum Access {
    #[cfg(target_os = "macos")]
    Mac(macos::Input),
    #[cfg(target_os = "linux")]
    X11(x11::Input),
    #[cfg(target_os = "linux")]
    Wayland(wayland::Access),
}

impl Desktop {
    fn new(source: Source, access: Access) -> Self {
        Self {
            source: Some(source),
            access,
            visible: Arc::new(AtomicBool::new(false)),
        }
    }

    pub fn video_ready(&self) -> bool {
        self.visible.load(Ordering::Acquire)
    }

    pub fn video_state(&self) -> Arc<AtomicBool> {
        self.visible.clone()
    }

    pub async fn open(control: bool) -> Result<Self> {
        #[cfg(target_os = "macos")]
        {
            // TCC can present a system dialog. Only a locally approved request
            // may prompt. An abandoned probe cannot start capture or post input.
            tokio::time::timeout(
                AUTH_TIMEOUT,
                tokio::task::spawn_blocking(move || macos::open(control)),
            )
            .await
            .context("timed out waiting for macOS desktop permission")?
            .context("check macOS desktop permission")?
        }
        #[cfg(target_os = "linux")]
        {
            if wayland::is_session() {
                tokio::time::timeout(AUTH_TIMEOUT, wayland::open(control))
                    .await
                    .context("timed out waiting for Wayland desktop permission")?
            } else {
                tokio::time::timeout(
                    AUTH_TIMEOUT,
                    tokio::task::spawn_blocking(move || x11::open(control)),
                )
                .await
                .context("timed out opening the X11 desktop")?
                .context("open local X11 desktop")?
            }
        }
    }
}

impl Access {
    pub fn control_allowed(&self) -> bool {
        match self {
            #[cfg(target_os = "macos")]
            Self::Mac(input) => input.control_allowed(),
            #[cfg(target_os = "linux")]
            Self::X11(input) => input.control_allowed(),
            #[cfg(target_os = "linux")]
            Self::Wayland(access) => access.control_allowed(),
        }
    }

    pub fn sharing_active(&self) -> bool {
        match self {
            #[cfg(target_os = "linux")]
            Self::Wayland(access) => access.sharing_active(),
            #[cfg(target_os = "linux")]
            Self::X11(_) => true,
            #[cfg(target_os = "macos")]
            Self::Mac(input) => input.sharing_active(),
        }
    }

    pub async fn inject(&mut self, event: Event) -> io::Result<()> {
        match self {
            #[cfg(target_os = "macos")]
            Self::Mac(input) => input.inject(event),
            #[cfg(target_os = "linux")]
            Self::X11(input) => input.inject(event),
            #[cfg(target_os = "linux")]
            Self::Wayland(access) => tokio::time::timeout(INPUT_TIMEOUT, access.inject(event))
                .await
                .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "Wayland input timed out"))?,
        }
    }

    pub async fn close(self) {
        #[cfg(target_os = "macos")]
        let _ = self;
        #[cfg(target_os = "linux")]
        if let Self::Wayland(access) = self {
            let _ = tokio::time::timeout(INPUT_TIMEOUT, access.close()).await;
        }
    }
}

pub(crate) async fn check_permissions() -> Result<()> {
    #[cfg(target_os = "macos")]
    {
        let screen = macos::screen_allowed();
        let input = macos::post_allowed();
        println!("macOS Screen Recording: {}", permission_label(screen));
        println!(
            "macOS Accessibility (keyboard and pointer): {}",
            permission_label(input)
        );
    }
    #[cfg(target_os = "linux")]
    if wayland::is_session() {
        wayland::check_permissions().await?;
    } else {
        x11::check_permissions()?;
    }
    Ok(())
}

fn permission_label(available: bool) -> &'static str {
    if available {
        "available"
    } else {
        "not granted or unavailable"
    }
}

pub(super) fn invalid_input(detail: &'static str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, detail)
}

pub(super) fn input_denied() -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        "desktop input permission unavailable",
    )
}

#[cfg(target_os = "linux")]
fn evdev_key(usage: u16) -> Option<u8> {
    const LETTERS: [u8; 26] = [
        30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17,
        45, 21, 44,
    ];
    const MODIFIERS: [u8; 8] = [29, 42, 56, 125, 97, 54, 100, 126];
    Some(match usage {
        0x04..=0x1d => LETTERS[(usage - 0x04) as usize],
        0x1e..=0x27 => (usage - 0x1c) as u8,
        0x28 => 28,
        0x29 => 1,
        0x2a => 14,
        0x2b => 15,
        0x2c => 57,
        0x2d..=0x2e => (usage - 0x21) as u8,
        0x2f..=0x30 => (usage - 0x15) as u8,
        0x31 | 0x32 => 43,
        0x33..=0x35 => (usage - 0x0c) as u8,
        0x36..=0x38 => (usage - 0x03) as u8,
        0x39 => 58,
        0x3a..=0x43 => (usage + 1) as u8,
        0x44 => 87,
        0x45 => 88,
        0x46 => 99,
        0x47 => 70,
        0x48 => 119,
        0x49 => 110,
        0x4a => 102,
        0x4b => 104,
        0x4c => 111,
        0x4d => 107,
        0x4e => 109,
        0x4f => 106,
        0x50 => 105,
        0x51 => 108,
        0x52 => 103,
        0x53 => 69,
        0x54 => 98,
        0x55 => 55,
        0x56 => 74,
        0x57 => 78,
        0x58 => 96,
        0x59..=0x5b => (usage - 0x0a) as u8,
        0x5c..=0x5e => (usage - 0x11) as u8,
        0x5f..=0x61 => (usage - 0x18) as u8,
        0x62 => 82,
        0x63 => 83,
        0x64 => 86,
        0x65 => 127,
        0x68..=0x73 => (usage - 0x68 + 183) as u8,
        0xe0..=0xe7 => MODIFIERS[(usage - 0xe0) as usize],
        _ => return None,
    })
}

pub(super) fn valid_pixels(width: usize, height: usize) -> bool {
    width >= 2
        && height >= 2
        && width
            .checked_mul(height)
            .is_some_and(|pixels| pixels <= MAX_CAPTURE_PIXELS)
}

pub(super) struct Pixels {
    pub width: u32,
    pub height: u32,
    pub stride: usize,
    pub bgra: Vec<u8>,
}

/// A Unix session sends only the display/source it authorized. Video is
/// committed to the IPC queue only after QUIC grants view permission.
pub(crate) fn stream(
    source: Source,
    session_id: u64,
    mut options: watch::Receiver<CaptureOptions>,
    queue: Arc<Queue>,
    visible: Arc<AtomicBool>,
) -> Result<()> {
    let start = Instant::now();
    let mut next_frame = start;
    let mut seq = 0;
    let mut encoder = None;
    let mut encoder_config = None;
    let mut scaled = Frame {
        width: 0,
        height: 0,
        screen: 0,
        pts_us: 0,
        seq: 0,
        color_space: ColorSpace::Bt601,
        color_range: ColorRange::Limited,
        data: FrameData::I420 {
            strides: [0; 3],
            planes: [Vec::new(), Vec::new(), Vec::new()],
        },
    };
    let mut consume = |pixels: Pixels| -> Result<()> {
        let now = Instant::now();
        let cfg = *options.borrow_and_update();
        let fps = cfg.fps.clamp(1, 30);
        if now < next_frame || !queue.wait_for_space(Duration::ZERO) {
            return Ok(());
        }
        next_frame = now + Duration::from_secs_f64(1.0 / f64::from(fps));
        let dimensions = scaled_size(pixels.width, pixels.height, cfg.max_width, cfg.max_height);
        let config = (fps, cfg.bitrate_bps, dimensions);
        if encoder_config != Some(config) {
            encoder = Some(H264Encoder::new(cfg.bitrate_bps, fps)?);
            encoder_config = Some(config);
            queue.request_idr();
        }
        let Some(idr) = queue.begin_encode() else {
            return Ok(());
        };
        let encoder = encoder.as_mut().context("missing encoder")?;
        if idr {
            encoder.force_intra_frame();
        }
        seq += 1;
        let frame = Frame {
            width: pixels.width,
            height: pixels.height,
            screen: 0,
            pts_us: start.elapsed().as_micros() as u64,
            seq,
            color_space: ColorSpace::for_dimensions(dimensions.0, dimensions.1),
            color_range: ColorRange::Limited,
            data: FrameData::Bgra {
                stride: pixels.stride,
                pixels: pixels.bgra,
            },
        };
        let FrameData::I420 {
            strides,
            planes: [y, u, v],
        } = &mut scaled.data
        else {
            unreachable!()
        };
        bgra_to_i420_scaled_into(
            &frame,
            dimensions.0,
            dimensions.1,
            frame.color_space,
            y,
            u,
            v,
        )?;
        *strides = [
            dimensions.0 as usize,
            (dimensions.0 / 2) as usize,
            (dimensions.0 / 2) as usize,
        ];
        scaled.width = dimensions.0;
        scaled.height = dimensions.1;
        scaled.seq = seq;
        scaled.pts_us = frame.pts_us;
        scaled.color_space = frame.color_space;
        if let Some(unit) = encoder.encode(&scaled)? {
            let recovery = unit.keyframe && unit.has_config;
            if queue.publish(Packet::new(session_id, unit, Instant::now())?, recovery) {
                visible.store(true, Ordering::Release);
            }
        }
        Ok(())
    };

    let result = match source {
        #[cfg(target_os = "macos")]
        Source::Mac(capture) => capture.run(&queue, &mut consume),
        #[cfg(target_os = "linux")]
        Source::X11(capture) => capture.run(&queue, &mut consume),
        #[cfg(target_os = "linux")]
        Source::Wayland(capture) => capture.run(&queue, &mut consume),
    };
    visible.store(false, Ordering::Release);
    let already_closed = queue.is_closed();
    queue.close();
    result?;
    ensure!(already_closed, "desktop stream stopped");
    Ok(())
}

fn scaled_size(width: u32, height: u32, cap_w: u32, cap_h: u32) -> (u32, u32) {
    let ratio = (f64::from(cap_w) / f64::from(width))
        .min(f64::from(cap_h) / f64::from(height))
        .min(1.0);
    let even = |dimension| ((f64::from(dimension) * ratio) as u32 & !1).max(2);
    (even(width), even(height))
}
