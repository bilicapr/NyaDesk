mod audio;
#[cfg(windows)]
mod canvas;
#[cfg(windows)]
mod capture;
mod daemon;
mod file_transfer;
mod input;
mod ipc;
mod media;
mod session;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod unix_desktop;

use anyhow::{Context, Result};
use clap::{Parser, ValueEnum};

#[derive(Parser)]
#[command(version, about = "NyaDesk remote desktop host")]
struct Cli {
    #[arg(long, default_value = "default", value_parser = parse_profile)]
    profile: String,
    /// Automatically authorize incoming sessions. Otherwise, reject requests.
    #[arg(long)]
    auto_accept: bool,
    /// Session permission ceiling. Omit to follow the net daemon's policy.
    #[arg(long, value_enum)]
    mode: Option<Mode>,
    /// Capture frame rate (1–60). Omit to follow the net daemon's setting.
    #[arg(long, value_parser = clap::value_parser!(u32).range(1..=240))]
    fps: Option<u32>,
    /// Capture bitrate in kbps (1–500000). Omit to follow the net daemon.
    #[arg(long, value_parser = clap::value_parser!(u32).range(1..=500_000))]
    bitrate_kbps: Option<u32>,
    /// Capture and encode 30 frames locally without IPC or input injection.
    #[arg(long)]
    self_test: bool,
    /// Log incoming input events instead of injecting them (safe link testing).
    #[arg(long)]
    dry_run_input: bool,
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    /// Check local desktop permissions without prompting or injecting input.
    #[arg(long)]
    check_permissions: bool,
    #[arg(long, default_value = "info")]
    log_level: tracing::level_filters::LevelFilter,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
enum Mode {
    Auto,
    View,
    Control,
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct CaptureOptions {
    fps: u32,
    bitrate_bps: u32,
    /// Upper bound for the encoded frame (policy "resolution" setting).
    max_width: u32,
    fixed_canvas: bool,
    max_height: u32,
    /// Requested codec; NVENC HEVC falls back to H.264 software without it.
    codec: nyadesk_core::encode::h264::Codec,
    /// Selected monitor index (0 = primary).
    screen: u8,
}

fn parse_profile(profile: &str) -> std::result::Result<String, String> {
    let basic = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit();
    let mut bytes = profile.bytes();
    if profile.len() <= 32
        && !profile.ends_with("-media")
        && bytes.next().is_some_and(basic)
        && bytes.all(|b| basic(b) || matches!(b, b'_' | b'-'))
    {
        return Ok(profile.to_owned());
    }
    Err("use 1–32 lowercase letters, digits, underscores or hyphens, beginning with a letter or digit, with no -media suffix".into())
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();
    tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .with_ansi(std::io::IsTerminal::is_terminal(&std::io::stderr()))
        // Local time keeps host lines in the same clock as the UI and the Go
        // daemon logs; the default RFC 3339 UTC stamps are 8 hours off here.
        .with_timer(tracing_subscriber::fmt::time::LocalTime::rfc_3339())
        .with_max_level(cli.log_level)
        .with_target(false)
        .try_init()
        .map_err(anyhow::Error::msg)
        .context("initialize logging")?;

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    if cli.check_permissions {
        return unix_desktop::check_permissions().await;
    }

    let options = CaptureOptions {
        fps: cli.fps.unwrap_or(60),
        bitrate_bps: cli.bitrate_kbps.unwrap_or(8000) * 1000,
        max_width: nyadesk_core::encode::h264::MAX_WIDTH,
        fixed_canvas: false,
        max_height: nyadesk_core::encode::h264::MAX_HEIGHT,
        codec: nyadesk_core::encode::h264::Codec::H264,
        screen: 0,
    };
    #[cfg(windows)]
    input::init_platform();
    if cli.self_test {
        #[cfg(windows)]
        return capture::self_test(options);
        #[cfg(not(windows))]
        anyhow::bail!("desktop self-test requires the Windows capture backend in nyadesk-core");
    }
    tracing::info!(profile = cli.profile, mode = ?cli.mode, auto_accept = cli.auto_accept,
        fps = options.fps, bitrate_bps = options.bitrate_bps, "starting nyadesk-host");
    if cli.auto_accept && cli.mode != Some(Mode::View) {
        tracing::warn!(
            "policy automatically allows both viewing and remote keyboard/mouse control"
        );
    }
    daemon::run(&cli, options).await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn profiles_match_net_and_cli_defaults_to_view() {
        assert!(parse_profile("test-01_x").is_ok());
        for bad in ["", "A", "../x", "a-media", "_test", &"a".repeat(33)] {
            assert!(parse_profile(bad).is_err());
        }
        let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
        assert!(!cli.auto_accept);
        assert_eq!(cli.mode, None);
    }
}
