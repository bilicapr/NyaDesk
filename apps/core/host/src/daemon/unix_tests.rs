use std::time::Duration;

use clap::Parser;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::sync::{mpsc, watch};
use tokio::time::{sleep, timeout};
use x11rb::connection::Connection;
use x11rb::protocol::xproto::ConnectionExt;

use super::{CaptureOptions, Cli, pending, serve};
use crate::ipc::{self, CONTROL, INPUT, VIDEO};

async fn event(pipe: &mut (impl AsyncWrite + Unpin), name: &str, data: Value) {
    ipc::send_json(pipe, json!({"event": name, "data": data}))
        .await
        .unwrap();
}

async fn request(pipe: &mut (impl AsyncRead + Unpin)) -> Value {
    let (kind, payload) = ipc::read_frame(pipe).await.unwrap().unwrap();
    assert_eq!(kind, CONTROL);
    serde_json::from_slice(&payload).unwrap()
}

fn unix_host(cli: &Cli) -> super::Host<'_> {
    let (active_queue, _queue_rx) = watch::channel(None);
    let (stats_tx, _stats_rx) = mpsc::channel(8);
    let (audio_tx, _audio_rx) = mpsc::channel(1);
    super::Host {
        cli,
        options: CaptureOptions {
            fps: 15,
            bitrate_bps: 1_000_000,
            max_width: 640,
            fixed_canvas: false,
            max_height: 360,
            codec: nyadesk_core::encode::h264::Codec::H264,
            screen: 0,
        },
        preparation: None,
        desktop: None,
        session: None,
        pending_offer: None,
        capture: None,
        audio: None,
        audio_tx,
        inputs: Default::default(),
        active_queue,
        stats_tx,
        files: Default::default(),
    }
}

fn offer(id: &str, auto_accept: bool, requires_approval: bool) -> Value {
    json!({
        "session_id": id,
        "from_device_id": "CTRL12345",
        "fingerprint": "a".repeat(64),
        "auto_accept": auto_accept,
        "requires_approval": requires_approval,
        "allow_control": true,
    })
}

// Pure lifecycle tests: no X server or desktop portal is opened because the
// preparation future is only created here, never polled.
#[tokio::test]
async fn pairing_code_auto_accept_is_not_rejected_on_unix() {
    let cli = Cli::parse_from(["nyadesk-host"]);
    let mut host = unix_host(&cli);
    let (mut host_pipe, mut test_pipe) = tokio::io::duplex(4096);

    host.incoming(&mut host_pipe, offer("420", true, false))
        .await
        .unwrap();
    let active = host.session.as_ref().expect("auto-accepted session");
    assert_eq!(active.state.id, 420);
    assert!(active.state.allows_control());
    assert!(host.pending_offer.is_none());
    // Unix still waits for the local desktop portal before sending any
    // session.accept; the important contract is that the pairing-code offer
    // enters that preparation path instead of being rejected outright.
    assert!(host.preparation.is_some());
    assert!(host.desktop.is_none());
    assert!(
        timeout(Duration::from_millis(50), ipc::read_frame(&mut test_pipe))
            .await
            .is_err(),
        "the host must not reject or pre-approve before desktop preparation"
    );
    host.teardown().await;
    assert!(host.preparation.is_none());
}

#[tokio::test]
async fn manual_unix_approval_is_still_required_and_respects_view_only() {
    let cli = Cli::parse_from(["nyadesk-host"]);
    let mut host = unix_host(&cli);
    let (mut host_pipe, mut test_pipe) = tokio::io::duplex(4096);

    host.incoming(&mut host_pipe, offer("430", true, true))
        .await
        .unwrap();
    assert!(host.session.is_none());
    assert!(host.preparation.is_none());
    assert!(host.pending_offer.is_some());
    assert!(
        timeout(Duration::from_millis(50), ipc::read_frame(&mut test_pipe))
            .await
            .is_err(),
        "requires_approval must wait for the local UI even with auto_accept"
    );

    host.approved(json!({
        "session_id": "430",
        "allow": {"view": true, "control": false},
    }))
    .await;
    assert!(host.pending_offer.is_none());
    let active = host.session.as_ref().expect("approved session");
    assert_eq!(active.state.id, 430);
    assert!(!active.state.allows_control());
    assert!(host.preparation.is_some());
    host.teardown().await;
}

async fn key_down(pipe: &mut (impl AsyncWrite + Unpin), id: &str) {
    let data = json!({"session_id": id, "event": {"kind": "key", "code": 4, "down": true}});
    ipc::write_frame(pipe, INPUT, &serde_json::to_vec(&data).unwrap())
        .await
        .unwrap();
}

// Runs on an isolated Xvfb display only, never on the user's active desktop.
#[tokio::test]
#[ignore = "requires an isolated Xvfb display"]
async fn x11_ipc_session_requires_approval_and_releases_held_input() {
    let (observer, _) = x11rb::connect(None).unwrap();
    // HID usage 4 (A) maps to the Xorg evdev keycode 30 + 8.
    let held =
        || observer.query_keymap().unwrap().reply().unwrap().keys[38 / 8] & (1 << (38 % 8)) != 0;
    let (host_ctrl, mut ctrl) = tokio::io::duplex(65536);
    let (host_media, mut media) = tokio::io::duplex(1 << 20);
    let cli = Cli::parse_from(["nyadesk-host", "--auto-accept"]);
    let options = CaptureOptions {
        fps: 15,
        bitrate_bps: 1_000_000,
        max_width: 640,
        fixed_canvas: false,
        max_height: 360,
        codec: nyadesk_core::encode::h264::Codec::H264,
        screen: 0,
    };
    let scenario = async {
        for (id, allow_input) in [("42", false), ("43", true)] {
            event(
                &mut ctrl,
                "session.incoming",
                json!({
                    "session_id": id, "from_device_id": "TESTPEER2", "fingerprint": "a".repeat(64),
                    "requires_approval": true, "auto_accept": true, "allow_control": true,
                }),
            )
            .await;
            key_down(&mut ctrl, id).await;
            assert!(
                timeout(Duration::from_millis(40), ipc::read_frame(&mut ctrl))
                    .await
                    .is_err()
            );
            assert!(!held());
            event(
                &mut ctrl,
                "session.approved",
                json!({
                    "session_id": id, "allow": {"view": true, "control": allow_input},
                }),
            )
            .await;
            assert_eq!(
                request(&mut ctrl).await,
                json!({
                    "id": format!("accept-{id}"), "method": "session.accept",
                    "params": {"session_id": id, "allow": {"view": true, "control": allow_input}},
                })
            );

            event(
                &mut ctrl,
                "session.state",
                json!({"session_id": id, "state": "connected"}),
            )
            .await;
            ipc::send_json(&mut ctrl, json!({"id": format!("accept-{id}"), "ok": true}))
                .await
                .unwrap();
            assert!(
                timeout(Duration::from_millis(40), ipc::read_frame(&mut media))
                    .await
                    .is_err()
            );
            // A broad network grant still cannot override the local UI choice.
            event(
                &mut ctrl,
                "session.permission",
                json!({
                    "session_id": id, "view": true, "control": true,
                }),
            )
            .await;
            loop {
                let (kind, packet) = ipc::read_frame(&mut media).await.unwrap().unwrap();
                assert_eq!(kind, VIDEO);
                if packet[..8] == id.parse::<u64>().unwrap().to_le_bytes() {
                    assert!(packet[30..].starts_with(&[0, 0, 0, 1]));
                    break;
                }
            }
            key_down(&mut ctrl, id).await;
            if allow_input {
                timeout(Duration::from_secs(2), async {
                    while !held() {
                        sleep(Duration::from_millis(8)).await;
                    }
                })
                .await
                .expect("authorized key press was not injected");
                event(
                    &mut ctrl,
                    "session.permission",
                    json!({
                        "session_id": id, "view": true, "control": false,
                    }),
                )
                .await;
                timeout(Duration::from_secs(2), async {
                    while held() {
                        sleep(Duration::from_millis(8)).await;
                    }
                })
                .await
                .expect("control revocation did not release the key");
                event(
                    &mut ctrl,
                    "session.permission",
                    json!({
                        "session_id": id, "view": true, "control": true,
                    }),
                )
                .await;
                key_down(&mut ctrl, id).await;
            }
            sleep(Duration::from_millis(60)).await;
            assert!(!held(), "view-only session injected a key");
            event(
                &mut ctrl,
                "session.state",
                json!({"session_id": id, "state": "closed"}),
            )
            .await;
            // Drain any last frames already in the IPC buffer at close.
            while let Ok(Ok(Some(frame))) =
                timeout(Duration::from_millis(150), ipc::read_frame(&mut media)).await
            {
                assert_eq!(frame.0, VIDEO);
            }
        }
        event(&mut ctrl, "session.close", json!({})).await;
    };
    timeout(Duration::from_secs(10), async {
        let (result, ()) = tokio::join!(
            serve(host_ctrl, host_media, &cli, options, pending()),
            scenario
        );
        result.unwrap();
    })
    .await
    .expect("X11 host session timed out");
}
