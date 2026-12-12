#[cfg(windows)]
fn main() -> std::process::ExitCode {
    match windows_test::run() {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("NyaDesk selftest failed: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(not(windows))]
fn main() -> std::process::ExitCode {
    eprintln!("NyaDesk selftest requires an interactive Windows desktop");
    std::process::ExitCode::FAILURE
}

#[cfg(windows)]
mod windows_test {
    use std::fs;
    use std::io::{self, Write};
    use std::path::Path;
    use std::time::{Duration, Instant};

    use nyadesk_core::capture::DesktopCapture;
    use nyadesk_core::convert::bgra_to_i420;
    use nyadesk_core::decode::h264::H264Decoder;
    use nyadesk_core::encode::h264::H264Encoder;
    use nyadesk_core::frame::{Frame, FrameData};
    use nyadesk_core::input;

    pub fn run() -> Result<(), Box<dyn std::error::Error>> {
        let mut inject = false;
        for arg in std::env::args().skip(1) {
            match arg.as_str() {
                "--inject-test" => inject = true,
                "--help" | "-h" => {
                    println!("usage: selftest [--inject-test]");
                    return Ok(());
                }
                _ => return Err(format!("unknown argument: {arg}").into()),
            }
        }
        let mut capture = DesktopCapture::new()?;
        let mut encoder = H264Encoder::new(4_000_000, 10)?;
        // DXGI can produce an initial black texture while the desktop starts.
        // Use the first visible frame as the codec reference.
        let deadline = Instant::now() + Duration::from_secs(2);
        let first = loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err("no visible frame received in 2 seconds; unlock Windows and display a visible window".into());
            }
            if let Some(frame) = capture.next_frame(remaining)? {
                let FrameData::Bgra { pixels, .. } = &frame.data else {
                    return Err("DXGI returned a non-BGRA frame".into());
                };
                if pixels.as_chunks::<4>().0.iter().any(is_nonblack) {
                    break frame;
                }
            }
        };
        let output = Path::new(env!("CARGO_MANIFEST_DIR"))
            .parent()
            .ok_or("core is not inside the workspace")?
            .join("target")
            .join("selftest");
        fs::create_dir_all(&output)?;
        let ppm = output.join("first.ppm");
        let h264 = output.join("first.h264");
        let (first_width, first_height) = (first.width, first.height);
        let nonblack = write_ppm(&ppm, &first)?;
        let mut latest = bgra_to_i420(&first)?;

        let interval = Duration::from_millis(100);
        let start = Instant::now();
        let mut captured = 1;
        let (mut encoded, mut bytes, mut keyframes) = (0, 0, 0);
        let mut encode_time = Duration::ZERO;
        let mut encode_calls = 0;
        let mut saved = false;
        let base_pts = latest.pts_us;
        encoder.force_intra_frame();
        for tick in 0..30 {
            let next_tick = start + interval * tick;
            std::thread::sleep(next_tick.saturating_duration_since(Instant::now()));
            if start.elapsed() >= Duration::from_secs(3) {
                break;
            }
            if tick != 0 {
                if let Some(frame) = capture.next_frame(Duration::from_millis(1))? {
                    latest = bgra_to_i420(&frame)?;
                    captured += 1;
                }
                // DXGI can time out on a static desktop. Re-encode the latest
                // owned image at the sample time to exercise the codec anyway.
                latest.pts_us = base_pts + start.elapsed().as_micros() as u64;
                latest.seq = u64::from(tick);
            }
            let before = Instant::now();
            let unit = encoder.encode(&latest)?;
            encode_time += before.elapsed();
            encode_calls += 1;
            if let Some(unit) = unit {
                encoded += 1;
                bytes += unit.annex_b.len();
                keyframes += usize::from(unit.keyframe);
                if !saved {
                    fs::write(&h264, &unit.annex_b)?;
                    saved = true;
                }
            }
        }
        if !saved {
            return Err("encoder did not produce a frame".into());
        }

        let mut decoder = H264Decoder::new()?;
        let first_unit = fs::read(&h264)?;
        let decoded = decoder
            .decode(&first_unit)?
            .ok_or("no frame decoded from saved Annex-B access unit")?;
        if (decoded.width, decoded.height) != (first_width, first_height) {
            return Err("decoded dimensions differ from the first captured frame".into());
        }
        let decoded_nonblack = decoded
            .rgba
            .as_chunks::<4>()
            .0
            .iter()
            .filter(|pixel| is_nonblack(pixel))
            .count();
        let pixel_count = first_width as usize * first_height as usize;
        println!(
            "DXGI: {first_width}x{first_height}, {captured} captured frames, {:.2}% non-black RGB pixels in the first frame",
            percentage(nonblack, pixel_count)
        );
        println!(
            "H.264: {encoded} encoded frames, {bytes} total bytes, {keyframes} keyframes, {:.2} ms average encode time",
            encode_time.as_secs_f64() * 1000.0 / f64::from(encode_calls)
        );
        println!(
            "PPM: {} ({} bytes)",
            ppm.display(),
            fs::metadata(&ppm)?.len()
        );
        println!("Annex-B: {} ({} bytes)", h264.display(), first_unit.len());
        println!(
            "Decode: {}x{} RGBA, stride {}, {:.2}% non-black RGB pixels",
            decoded.width,
            decoded.height,
            decoded.stride,
            percentage(decoded_nonblack, pixel_count)
        );
        if nonblack == 0 || decoded_nonblack == 0 {
            return Err("capture or decode is all black; unlock Windows and display a visible window before rerunning".into());
        }
        if inject {
            let down = input::key(0x73, true);
            let up = input::key(0x73, false);
            down.and(up)?;
            println!("Input: F24 down/up injected");
        } else {
            println!("Input: injection disabled");
        }
        Ok(())
    }

    fn is_nonblack(pixel: &[u8; 4]) -> bool {
        pixel[..3] != [0, 0, 0]
    }

    fn percentage(count: usize, total: usize) -> f64 {
        count as f64 * 100.0 / total as f64
    }

    fn write_ppm(path: &Path, frame: &Frame) -> io::Result<usize> {
        let FrameData::Bgra { stride, pixels } = &frame.data else {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "PPM expects a BGRA frame",
            ));
        };
        let width = frame.width as usize;
        let mut file = io::BufWriter::new(fs::File::create(path)?);
        write!(file, "P6\n{} {}\n255\n", width, frame.height)?;
        let mut nonblack = 0;
        let mut rgb = vec![0; width * 3];
        for row in pixels.chunks(*stride).take(frame.height as usize) {
            let source = row[..width * 4].as_chunks::<4>().0;
            let dest = rgb.as_chunks_mut::<3>().0;
            for (source, dest) in source.iter().zip(dest) {
                *dest = [source[2], source[1], source[0]];
                nonblack += usize::from(*dest != [0, 0, 0]);
            }
            file.write_all(&rgb)?;
        }
        file.flush()?;
        Ok(nonblack)
    }
}
