//! Hot-path benchmark for the capture → convert → encode pipeline.
//!
//! Run with: cargo run --release --example hotpath -- [iterations]
//!
//! Measures the per-frame CPU cost of the pieces that run for every captured
//! frame, so a change can be judged against a number instead of a feeling.

use std::time::Instant;

use nyadesk_core::convert::{bgra_to_nv12_scaled_into, nv12_to_i420_into};
use nyadesk_core::encode::h264::H264Encoder;
use nyadesk_core::frame::{ColorRange, ColorSpace, Frame, FrameData};

fn make_bgra(w: u32, h: u32) -> Frame {
    let stride = w as usize * 4;
    let mut pixels = vec![0u8; stride * h as usize];
    // Deterministic non-uniform content so the luma path cannot be optimised
    // away and so cache behaviour resembles a real desktop.
    for (i, px) in pixels.chunks_exact_mut(4).enumerate() {
        let v = (i as u32).wrapping_mul(2654435761) >> 24;
        px[0] = v as u8;
        px[1] = (v >> 1) as u8;
        px[2] = (v >> 2) as u8;
        px[3] = 0xff;
    }
    Frame {
        width: w,
        height: h,
        screen: 0,
        pts_us: 0,
        seq: 0,
        color_space: ColorSpace::Bt709,
        color_range: ColorRange::Limited,
        data: FrameData::Bgra { stride, pixels },
    }
}

fn bench<F: FnMut()>(label: &str, iters: u32, mut f: F) {
    // Warm up: first call pays page faults and pool thread spawn.
    for _ in 0..3 {
        f();
    }
    let start = Instant::now();
    for _ in 0..iters {
        f();
    }
    let total = start.elapsed();
    let per = total.as_secs_f64() * 1000.0 / f64::from(iters);
    println!("{label:<46} {per:8.3} ms/frame  ({:.1} fps ceiling)", 1000.0 / per);
}

fn main() {
    let iters: u32 = std::env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(200);

    let native = make_bgra(1920, 1080);
    let hidpi = make_bgra(2560, 1440);

    let mut y = Vec::new();
    let mut uv = Vec::new();

    println!("--- BGRA -> NV12, 1:1 ---");
    bench("1920x1080 -> 1920x1080", iters, || {
        bgra_to_nv12_scaled_into(
            &native,
            1920,
            1080,
            ColorSpace::Bt709,
            &mut y,
            &mut uv,
        )
        .unwrap();
    });
    bench("2560x1440 -> 2560x1440", iters, || {
        bgra_to_nv12_scaled_into(
            &hidpi,
            2560,
            1440,
            ColorSpace::Bt709,
            &mut y,
            &mut uv,
        )
        .unwrap();
    });

    println!("--- BGRA -> NV12, downscale ---");
    bench("2560x1440 -> 1280x720", iters, || {
        bgra_to_nv12_scaled_into(
            &hidpi,
            1280,
            720,
            ColorSpace::Bt709,
            &mut y,
            &mut uv,
        )
        .unwrap();
    });
    bench("1920x1080 -> 960x540", iters, || {
        bgra_to_nv12_scaled_into(
            &native,
            960,
            540,
            ColorSpace::Bt709,
            &mut y,
            &mut uv,
        )
        .unwrap();
    });

    println!("--- NV12 -> I420 (software H.264 fallback) ---");
    bgra_to_nv12_scaled_into(&native, 1920, 1080, ColorSpace::Bt709, &mut y, &mut uv).unwrap();
    let nv12 = Frame {
        width: 1920,
        height: 1080,
        screen: 0,
        pts_us: 0,
        seq: 0,
        color_space: ColorSpace::Bt709,
        color_range: ColorRange::Limited,
        data: FrameData::Nv12 {
            y_stride: 1920,
            uv_stride: 1920,
            y: y.clone(),
            uv: uv.clone(),
        },
    };
    let (mut iy, mut iu, mut iv) = (Vec::new(), Vec::new(), Vec::new());
    bench("1920x1080", iters, || {
        nv12_to_i420_into(&nv12, &mut iy, &mut iu, &mut iv).unwrap();
    });

    println!("--- full frame: BGRA -> NV12 -> H.264 encode ---");
    let mut enc = H264Encoder::new(8_000_000, 60).unwrap();
    println!("backend = {}", enc.backend_name());
    let mut y2 = Vec::new();
    let mut uv2 = Vec::new();
    let mut seq = 0u64;
    bench("1920x1080 @ 8Mbps (NV12 in)", iters, || {
        bgra_to_nv12_scaled_into(&native, 1920, 1080, ColorSpace::Bt709, &mut y2, &mut uv2)
            .unwrap();
        seq += 1;
        let f = Frame {
            width: 1920,
            height: 1080,
            screen: 0,
            pts_us: seq * 16_667,
            seq,
            color_space: ColorSpace::Bt709,
            color_range: ColorRange::Limited,
            data: FrameData::Nv12 {
                y_stride: 1920,
                uv_stride: 1920,
                y: std::mem::take(&mut y2),
                uv: std::mem::take(&mut uv2),
            },
        };
        let unit = enc.encode(&f).unwrap();
        if let FrameData::Nv12 { y, uv, .. } = f.data {
            y2 = y;
            uv2 = uv;
        }
        std::hint::black_box(unit);
    });
}
