use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use clap::Parser;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::sync::{mpsc, watch};

use crate::file_transfer;
use crate::input::{Event, InputState};
use crate::ipc::{self, CONTROL, INPUT};
use crate::session::{Permission, RemoteState};
use crate::{CaptureOptions, Cli};

use super::Host;

fn test_host<'a>(cli: &'a Cli) -> Host<'a> {
    let (active_queue, _queue_rx) = watch::channel(None);
    let (stats_tx, _stats_rx) = mpsc::channel(8);
    let (audio_tx, _audio_rx) = mpsc::channel(1);
    Host {
        cli,
        options: CaptureOptions {
            fps: 60,
            bitrate_bps: 8_000_000,
            max_width: 1920,
            fixed_canvas: false,
            max_height: 1200,
            codec: nyadesk_core::encode::h264::Codec::H264,
            screen: 0,
        },
        session: None,
        pending_offer: None,
        capture: None,
        audio: None,
        audio_tx,
        inputs: InputState::default(),
        active_queue,
        stats_tx,
        files: Default::default(),
    }
}

fn offer_event(session_id: &str, auto_accept: bool, requires_approval: bool) -> Vec<u8> {
    offer_event_with_control(session_id, auto_accept, requires_approval, true)
}

fn offer_event_with_control(
    session_id: &str,
    auto_accept: bool,
    requires_approval: bool,
    allow_control: bool,
) -> Vec<u8> {
    serde_json::to_vec(&json!({
        "event": "session.incoming",
        "data": {
            "session_id": session_id,
            "from_device_id": "CTRL12345",
            "fingerprint": "a".repeat(64),
            "auto_accept": auto_accept,
            "requires_approval": requires_approval,
            "allow_control": allow_control,
        }
    }))
    .unwrap()
}

#[tokio::test]
async fn manual_approval_waits_for_session_approved_and_activates() {
    // Even with --auto-accept on CLI, requires_approval=true must wait for UI approval.
    let cli = Cli::try_parse_from(["nyadesk-host", "--auto-accept"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, mut reader) = tokio::io::duplex(4096);

    let payload = offer_event("100", false, true);
    assert!(!host.control_message(&mut writer, &payload).await.unwrap());
    assert!(host.session.is_none());
    assert!(host.pending_offer.is_some());

    // Second concurrent offer must be rejected while pending_offer is held.
    let second = offer_event("101", true, false);
    assert!(!host.control_message(&mut writer, &second).await.unwrap());
    let (kind, frame) = ipc::read_frame(&mut reader).await.unwrap().unwrap();
    assert_eq!(kind, CONTROL);
    let msg: Value = serde_json::from_slice(&frame).unwrap();
    assert_eq!(msg["method"], "session.reject");
    assert_eq!(msg["params"]["session_id"], "101");

    // UI approves session 100 with control=true.
    let approved = serde_json::to_vec(&json!({
        "event": "session.approved",
        "data": {
            "session_id": "100",
            "allow": {"view": true, "control": true}
        }
    }))
    .unwrap();
    assert!(!host.control_message(&mut writer, &approved).await.unwrap());
    assert!(host.pending_offer.is_none());
    let active = host.session.as_mut().expect("session should be active");
    assert_eq!(active.state.id, 100);
    // accept_reply(true) was already called; once connected + permission arrives, control is enabled.
    assert!(active.state.state(RemoteState::Connected));
    active.state.update_permission(Permission {
        view: true,
        control: true,
    });
    assert_eq!(
        active.state.effective(),
        Permission {
            view: true,
            control: true
        }
    );
}

#[tokio::test]
async fn manual_approval_respects_view_only_and_cli_mode_cap() {
    let cli = Cli::try_parse_from(["nyadesk-host", "--mode", "view"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, _reader) = tokio::io::duplex(4096);

    let payload = offer_event("200", false, true);
    host.control_message(&mut writer, &payload).await.unwrap();
    let approved = serde_json::to_vec(&json!({
        "event": "session.approved",
        "data": {
            "session_id": "200",
            "allow": {"view": true, "control": true}
        }
    }))
    .unwrap();
    host.control_message(&mut writer, &approved).await.unwrap();

    let active = host.session.as_mut().expect("session should be active");
    assert!(active.state.state(RemoteState::Connected));
    active.state.update_permission(Permission {
        view: true,
        control: true,
    });
    assert_eq!(
        active.state.effective(),
        Permission {
            view: true,
            control: false
        }
    );
}

#[tokio::test]
async fn manual_approval_cannot_elevate_view_only_local_policy() {
    let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, _reader) = tokio::io::duplex(4096);

    // Local UI policy is view-only: nyadesk-net forwards allow_control=false.
    let payload = offer_event_with_control("210", false, true, false);
    host.control_message(&mut writer, &payload).await.unwrap();
    assert!(host.pending_offer.is_some());

    // Even a control=true approval (misbehaving net daemon or forged IPC)
    // must be capped by the local view-only policy.
    let approved = serde_json::to_vec(&json!({
        "event": "session.approved",
        "data": {
            "session_id": "210",
            "allow": {"view": true, "control": true}
        }
    }))
    .unwrap();
    host.control_message(&mut writer, &approved).await.unwrap();

    let active = host.session.as_mut().expect("session should be active");
    assert!(active.state.state(RemoteState::Connected));
    active.state.update_permission(Permission {
        view: true,
        control: true,
    });
    assert_eq!(
        active.state.effective(),
        Permission {
            view: true,
            control: false
        },
        "approved control must be ANDed with the local allow_control policy"
    );
}

#[tokio::test]
async fn manual_approval_requires_matching_id_and_view_permission() {
    let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, _reader) = tokio::io::duplex(4096);

    let offer = offer_event("202", false, true);
    host.control_message(&mut writer, &offer).await.unwrap();
    let approval = |session_id, view| {
        serde_json::to_vec(&json!({
            "event": "session.approved",
            "data": {"session_id": session_id, "allow": {"view": view, "control": true}}
        }))
        .unwrap()
    };
    for unrelated_id in ["203", "0202"] {
        host.control_message(&mut writer, &approval(unrelated_id, true))
            .await
            .unwrap();
        assert!(host.session.is_none());
        assert_eq!(host.pending_offer.as_ref().unwrap().session_id, "202");
    }

    host.control_message(&mut writer, &approval("202", false))
        .await
        .unwrap();
    assert!(host.session.is_none());
    assert!(host.pending_offer.is_none());
}

#[tokio::test]
async fn pending_offer_cleared_on_failed_or_closed_state() {
    let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, _reader) = tokio::io::duplex(4096);

    let payload = offer_event("300", false, true);
    host.control_message(&mut writer, &payload).await.unwrap();
    assert!(host.pending_offer.is_some());

    let failed = serde_json::to_vec(&json!({
        "event": "session.state",
        "data": {"session_id": "300", "state": "failed"}
    }))
    .unwrap();
    host.control_message(&mut writer, &failed).await.unwrap();
    assert!(host.pending_offer.is_none());

    // Subsequent offer is accepted as a new pending offer.
    let payload2 = offer_event("301", false, true);
    host.control_message(&mut writer, &payload2).await.unwrap();
    assert_eq!(
        host.pending_offer.as_ref().map(|o| o.session_id.as_str()),
        Some("301")
    );
    host.teardown().await;
    assert!(host.pending_offer.is_none());
}

#[tokio::test]
async fn auto_accept_without_requires_approval_sends_session_accept_immediately() {
    let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, mut reader) = tokio::io::duplex(4096);

    let payload = offer_event("400", true, false);
    host.control_message(&mut writer, &payload).await.unwrap();
    assert!(host.pending_offer.is_none());
    assert_eq!(host.session.as_ref().map(|s| s.state.id), Some(400));

    let (kind, frame) = ipc::read_frame(&mut reader).await.unwrap().unwrap();
    assert_eq!(kind, CONTROL);
    let msg: Value = serde_json::from_slice(&frame).unwrap();
    assert_eq!(msg["method"], "session.accept");
    assert_eq!(msg["params"]["session_id"], "400");
    assert_eq!(
        msg["params"]["allow"],
        json!({"view": true, "control": true})
    );
}

#[tokio::test]
async fn input_burst_requires_effective_control_and_stops_at_control_frame() {
    let cli = Cli::try_parse_from(["nyadesk-host", "--dry-run-input"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, _reader) = tokio::io::duplex(4096);
    host.control_message(&mut writer, &offer_event("401", true, false))
        .await
        .unwrap();

    let key_down = |session_id, code| {
        serde_json::to_vec(&json!({
            "session_id": session_id,
            "event": {"kind": "key", "code": code, "down": true}
        }))
        .unwrap()
    };
    let release_events = |host: &mut Host<'_>| {
        let mut events = Vec::new();
        host.inputs.release(|event| {
            events.push(event);
            Ok(())
        });
        events
    };
    let (frames, mut inbox) = mpsc::channel(4);
    let mut pending_control = VecDeque::new();
    let active = host.session.as_mut().unwrap();
    active.state.update_permission(Permission {
        view: true,
        control: true,
    });
    host.handle_input_burst(key_down("401", 4), &mut inbox, &mut pending_control)
        .await;
    assert!(release_events(&mut host).is_empty());

    // Set readiness directly so this test does not start desktop capture.
    let active = host.session.as_mut().unwrap();
    assert!(active.state.accept_reply(true));
    assert!(active.state.state(RemoteState::Connected));
    let revoke = br#"{"event":"session.permission","data":{"session_id":"401","view":true,"control":false}}"#.to_vec();
    let later = key_down("401", 6);
    frames.try_send((INPUT, key_down("401", 5))).unwrap();
    frames.try_send((CONTROL, revoke.clone())).unwrap();
    frames.try_send((INPUT, later.clone())).unwrap();

    host.handle_input_burst(key_down("402", 7), &mut inbox, &mut pending_control)
        .await;
    assert_eq!(
        release_events(&mut host),
        [Event::Key {
            code: 5,
            down: false
        }]
    );
    assert_eq!(pending_control.pop_front(), Some(revoke));
    assert_eq!(inbox.try_recv().unwrap(), (INPUT, later));
}

#[tokio::test]
async fn control_actions_respect_effective_permission_and_clipboard_setting() {
    let view_cli = Cli::try_parse_from(["nyadesk-host", "--mode", "view"]).unwrap();
    let mut view_host = test_host(&view_cli);
    let (mut view_writer, _view_reader) = tokio::io::duplex(4096);
    view_host
        .control_message(&mut view_writer, &offer_event("700", true, false))
        .await
        .unwrap();

    let view_session = view_host.session.as_mut().unwrap();
    view_session.state.accept_reply(true);
    view_session.state.state(RemoteState::Connected);
    view_session.state.update_permission(Permission {
        view: true,
        control: true,
    });
    assert!(!view_session.state.effective().control);

    view_host
        .handle_remote_control(
            &mut view_writer,
            &json!({
                "session_id": "700",
                "action": "lock_on_disconnect",
                "enabled": true,
            }),
        )
        .await
        .unwrap();
    assert!(
        !view_host.session.as_ref().unwrap().lock_on_disconnect,
        "view-only control cannot enable the disconnect lock"
    );
    view_host.session.as_mut().unwrap().lock_on_disconnect = true;
    view_host
        .handle_remote_control(
            &mut view_writer,
            &json!({
                "session_id": "700",
                "action": "lock_on_disconnect",
                "enabled": false,
            }),
        )
        .await
        .unwrap();
    view_host
        .handle_remote_control(
            &mut view_writer,
            &json!({
                "session_id": "700",
                "action": "clipboard_sync",
                "enabled": false,
            }),
        )
        .await
        .unwrap();
    let view_session = view_host.session.as_ref().unwrap();
    assert!(
        view_session.lock_on_disconnect,
        "view-only control cannot enable or clear the disconnect lock"
    );
    assert!(view_session.clipboard_sync.enabled());

    let control_cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
    let mut control_host = test_host(&control_cli);
    let (mut control_writer, _control_reader) = tokio::io::duplex(4096);
    control_host
        .control_message(&mut control_writer, &offer_event("701", true, false))
        .await
        .unwrap();
    let control_session = control_host.session.as_mut().unwrap();
    control_session.state.accept_reply(true);
    control_session.state.state(RemoteState::Connected);
    control_session.state.update_permission(Permission {
        view: true,
        control: true,
    });
    assert!(control_session.state.effective().control);

    control_host
        .handle_remote_control(
            &mut control_writer,
            &json!({
                "session_id": "701",
                "action": "lock_on_disconnect",
                "enabled": true,
            }),
        )
        .await
        .unwrap();
    assert!(control_host.session.as_ref().unwrap().lock_on_disconnect);
    control_host
        .handle_remote_control(
            &mut control_writer,
            &json!({
                "session_id": "701",
                "action": "lock_on_disconnect",
                "enabled": false,
            }),
        )
        .await
        .unwrap();
    assert!(!control_host.session.as_ref().unwrap().lock_on_disconnect);

    control_host
        .handle_remote_control(
            &mut control_writer,
            &json!({
                "session_id": "701",
                "action": "clipboard_sync",
                "enabled": false,
            }),
        )
        .await
        .unwrap();
    assert!(
        !control_host
            .session
            .as_ref()
            .unwrap()
            .clipboard_sync
            .enabled()
    );
}

#[tokio::test]
async fn relay_session_caps_initial_capture_quality_only_once() {
    let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, _reader) = tokio::io::duplex(4096);

    let offer = offer_event("600", true, false);
    host.control_message(&mut writer, &offer).await.unwrap();
    let active = host.session.as_ref().expect("session active");
    assert_eq!(active.options.fps, 60);
    assert_eq!(active.options.bitrate_bps, 8_000_000);
    assert_eq!(
        (active.options.max_width, active.options.max_height),
        (1920, 1200)
    );

    let connected = serde_json::to_vec(&json!({
        "event": "session.state",
        "data": {"session_id": "600", "state": "connected", "transport": "relay"}
    }))
    .unwrap();
    host.control_message(&mut writer, &connected).await.unwrap();

    let active = host.session.as_ref().expect("session active");
    assert_eq!(active.options.fps, 30);
    assert_eq!(active.options.bitrate_bps, 1_200_000);
    assert_eq!(
        (active.options.max_width, active.options.max_height),
        (1280, 720)
    );
    assert_eq!(active.live_options.borrow().bitrate_bps, 1_200_000);

    // A later UI quality choice must not be clobbered by repeated state.
    let mut chosen = *active.live_options.borrow();
    chosen.fps = 60;
    chosen.bitrate_bps = 4_000_000;
    active.live_options.send_replace(chosen);
    host.control_message(&mut writer, &connected).await.unwrap();
    let active = host.session.as_ref().expect("session active");
    assert_eq!(active.live_options.borrow().fps, 60);
    assert_eq!(active.live_options.borrow().bitrate_bps, 4_000_000);

    // Direct QUIC sessions keep the user's quality untouched.
    let (mut writer2, _reader2) = tokio::io::duplex(4096);
    let mut host2 = test_host(&cli);
    let offer2 = offer_event("601", true, false);
    host2.control_message(&mut writer2, &offer2).await.unwrap();
    let quic = serde_json::to_vec(&json!({
        "event": "session.state",
        "data": {"session_id": "601", "state": "connected", "transport": "quic"}
    }))
    .unwrap();
    host2.control_message(&mut writer2, &quic).await.unwrap();
    let active = host2.session.as_ref().expect("session active");
    assert_eq!(active.options.fps, 60);
    assert_eq!(active.options.bitrate_bps, 8_000_000);
}

#[tokio::test]
async fn parses_float_net_feedback_and_updates_channel() {
    let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, _reader) = tokio::io::duplex(4096);

    let offer = offer_event("500", true, false);
    host.control_message(&mut writer, &offer).await.unwrap();
    let fb_rx = host
        .session
        .as_ref()
        .expect("session active")
        .net_feedback
        .subscribe();

    // Exact wire shape emitted by nyadesk-net (float rtt_ms/write_ms + cumulative dropped).
    let payload = br#"{"event":"session.net_feedback","data":{"session_id":"500","rtt_ms":12.5,"write_ms":0.4,"video_queue_len":2,"dropped":3,"congested":false}}"#;
    assert!(!host.control_message(&mut writer, payload).await.unwrap());

    let got = *fb_rx.borrow();
    assert_eq!(got.seq, 1);
    assert!((got.rtt_ms - 12.5).abs() < 1e-6);
    assert!((got.write_ms - 0.4).abs() < 1e-6);
    assert_eq!(got.video_queue_len, 2);
    assert_eq!(got.dropped, 3);
    assert!(!got.congested);
}

fn file_transfer_root() -> std::path::PathBuf {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    let root = std::env::temp_dir().join(format!(
        "nyadesk-host-file-transfer-{}-{}",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ));
    std::fs::create_dir_all(&root).unwrap();
    root
}

async fn next_control(reader: &mut (impl tokio::io::AsyncRead + Unpin)) -> Value {
    let (kind, frame) = tokio::time::timeout(Duration::from_secs(5), ipc::read_frame(reader))
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(kind, CONTROL);
    serde_json::from_slice(&frame).unwrap()
}

async fn next_file_event(events: &mut mpsc::Receiver<file_transfer::Event>) -> file_transfer::Event {
    tokio::time::timeout(Duration::from_secs(5), events.recv())
        .await
        .expect("file transfer worker went silent")
        .expect("file transfer worker stopped")
}

#[tokio::test]
async fn file_send_is_auto_accepted_and_reports_the_saved_name() {
    let cli = Cli::try_parse_from(["nyadesk-host"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, mut reader) = tokio::io::duplex(64 * 1024);

    let offer = offer_event("700", true, false);
    host.control_message(&mut writer, &offer).await.unwrap();
    let accept = next_control(&mut reader).await;
    assert_eq!(accept["method"], "session.accept");

    let active = host.session.as_mut().expect("session active");
    assert!(active.state.accept_reply(true));
    assert!(active.state.state(RemoteState::Connected));
    active.state.update_permission(Permission {
        view: true,
        control: true,
    });
    assert!(active.state.effective().control);

    let root = file_transfer_root();
    let (files, mut events, worker) = file_transfer::spawn_in(root.clone());
    host.files = files;

    let content = b"hello from the sender";
    let mut hasher = Sha256::new();
    hasher.update(content);
    let sha256: String = hasher
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let file_send = serde_json::to_vec(&json!({
        "event": "session.control",
        "data": {
            "session_id": "700",
            "action": "file_send",
            "transfer_id": "tx-1",
            "name": "../报告.txt",
            "size": content.len(),
            "sha256": sha256,
        }
    }))
    .unwrap();
    host.control_message(&mut writer, &file_send).await.unwrap();
    assert_eq!(
        host.session.as_ref().unwrap().file_transfer.as_deref(),
        Some("tx-1")
    );

    // A second request while the first is in flight is rejected immediately.
    let duplicate = serde_json::to_vec(&json!({
        "event": "session.control",
        "data": {
            "session_id": "700",
            "action": "file_send",
            "transfer_id": "tx-2",
            "name": "other.bin",
            "size": 1,
            "sha256": "0".repeat(64),
        }
    }))
    .unwrap();
    host.control_message(&mut writer, &duplicate).await.unwrap();
    let rejected = next_control(&mut reader).await;
    assert_eq!(rejected["params"]["action"], "file_reject");
    assert_eq!(rejected["params"]["transfer_id"], "tx-2");

    let event = next_file_event(&mut events).await;
    host.handle_file_event(&mut writer, event).await.unwrap();
    let accepted = next_control(&mut reader).await;
    assert_eq!(accepted["method"], "session.control");
    assert_eq!(accepted["params"]["action"], "file_accept");
    assert_eq!(accepted["params"]["transfer_id"], "tx-1");

    host.files
        .send(file_transfer::Command::Data {
            session: 700,
            chunk: content.to_vec(),
        })
        .await;
    host.files
        .send(file_transfer::Command::Eof { session: 700 })
        .await;
    let event = next_file_event(&mut events).await;
    host.handle_file_event(&mut writer, event).await.unwrap();
    let done = next_control(&mut reader).await;
    assert_eq!(done["params"]["action"], "file_done");
    assert_eq!(done["params"]["ok"], true);
    assert_eq!(done["params"]["saved_name"], "报告.txt");
    assert_eq!(
        std::fs::read(root.join("NyaDesk").join("报告.txt")).unwrap(),
        content
    );
    assert!(
        host.session
            .as_ref()
            .unwrap()
            .file_transfer
            .is_none()
    );

    host.teardown().await;
    drop(host);
    drop(events);
    let _ = worker.await;
    let _ = std::fs::remove_dir_all(&root);
}

#[tokio::test]
async fn control_class_actions_require_effective_control_on_the_host() {
    let cli = Cli::try_parse_from(["nyadesk-host", "--dry-run-input"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, mut reader) = tokio::io::duplex(64 * 1024);

    host.control_message(&mut writer, &offer_event("760", true, false))
        .await
        .unwrap();
    let accept = next_control(&mut reader).await;
    assert_eq!(accept["method"], "session.accept");

    let active = host.session.as_mut().expect("session active");
    assert!(active.state.accept_reply(true));
    assert!(active.state.state(RemoteState::Connected));
    active.state.update_permission(Permission {
        view: true,
        control: false,
    });
    assert!(active.state.effective().view);
    assert!(!active.state.effective().control);
    let before_fps = active.live_options.borrow().fps;
    let before_bitrate = active.live_options.borrow().bitrate_bps;
    let before_screen = active.options.screen;

    // A view-only session must not be able to change video quality, switch
    // screens, or enumerate monitors even if the peer sends control frames.
    for action in [
        json!({"session_id": "760", "action": "quality", "fps": 17, "bitrate_kbps": 900}),
        json!({"session_id": "760", "action": "screen", "next": true}),
        json!({"session_id": "760", "action": "screen", "index": 1}),
        json!({"session_id": "760", "action": "list_monitors"}),
    ] {
        host.handle_remote_control(&mut writer, &action)
            .await
            .unwrap();
    }
    let active = host.session.as_ref().expect("session active");
    assert_eq!(active.live_options.borrow().fps, before_fps);
    assert_eq!(active.live_options.borrow().bitrate_bps, before_bitrate);
    assert_eq!(active.options.fps, before_fps);
    assert_eq!(active.options.screen, before_screen);
    assert!(
        tokio::time::timeout(Duration::from_millis(100), ipc::read_frame(&mut reader))
            .await
            .is_err(),
        "view-only session must not receive a monitors response"
    );

    let active = host.session.as_mut().expect("session active");
    active.state.update_permission(Permission {
        view: true,
        control: true,
    });
    assert!(active.state.effective().control);
    host.handle_remote_control(
        &mut writer,
        &json!({"session_id": "760", "action": "quality", "fps": 17, "bitrate_kbps": 900}),
    )
    .await
    .unwrap();
    let active = host.session.as_ref().expect("session active");
    assert_eq!(active.live_options.borrow().fps, 17);
    assert_eq!(active.live_options.borrow().bitrate_bps, 900_000);
    assert_eq!(active.options.fps, 17);

    host.handle_remote_control(
        &mut writer,
        &json!({"session_id": "760", "action": "screen", "next": true}),
    )
    .await
    .unwrap();
    host.handle_remote_control(
        &mut writer,
        &json!({"session_id": "760", "action": "list_monitors"}),
    )
    .await
    .unwrap();
    let monitors = next_control(&mut reader).await;
    assert_eq!(monitors["method"], "session.control");
    assert_eq!(monitors["params"]["action"], "monitors");
    assert_eq!(monitors["params"]["session_id"], "760");
    assert_eq!(
        monitors["params"]["current"],
        host.session.as_ref().unwrap().options.screen
    );
    assert!(monitors["params"]["monitors"].is_array());

    host.teardown().await;
}

#[tokio::test]
async fn revoking_control_cancels_the_inflight_transfer_and_frees_the_host() {
    let cli = Cli::try_parse_from(["nyadesk-host", "--dry-run-input"]).unwrap();
    let mut host = test_host(&cli);
    let (mut writer, mut reader) = tokio::io::duplex(64 * 1024);

    host.control_message(&mut writer, &offer_event("710", true, false))
        .await
        .unwrap();
    let accept = next_control(&mut reader).await;
    assert_eq!(accept["method"], "session.accept");
    let active = host.session.as_mut().expect("session active");
    assert!(active.state.accept_reply(true));
    assert!(active.state.state(RemoteState::Connected));
    active.state.update_permission(Permission {
        view: true,
        control: true,
    });
    assert!(active.state.effective().control);

    let root = file_transfer_root();
    let (files, mut events, worker) = file_transfer::spawn_in(root.clone());
    host.files = files;
    let download_dir = root.join("NyaDesk");
    let content = b"transfer revoked by a local control downgrade";
    let sha256 = Sha256::digest(content)
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect::<String>();

    let file_send = |transfer_id: &str, name: &str| {
        serde_json::to_vec(&json!({
            "event": "session.control",
            "data": {
                "session_id": "710",
                "action": "file_send",
                "transfer_id": transfer_id,
                "name": name,
                "size": content.len(),
                "sha256": sha256,
            }
        }))
        .unwrap()
    };
    host.control_message(&mut writer, &file_send("tx-revoke", "revoked.bin"))
        .await
        .unwrap();
    let event = next_file_event(&mut events).await;
    assert!(
        matches!(event, file_transfer::Event::Accepted { ref transfer_id, .. } if transfer_id == "tx-revoke")
    );
    host.handle_file_event(&mut writer, event).await.unwrap();
    assert_eq!(next_control(&mut reader).await["params"]["action"], "file_accept");

    // Leave a real .part file on disk before the control permission ends.
    host.files
        .send(file_transfer::Command::Data {
            session: 710,
            chunk: content[..10].to_vec(),
        })
        .await;
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        let partial = std::fs::read_dir(&download_dir)
            .map(|dir| {
                dir.filter_map(Result::ok)
                    .any(|entry| entry.file_name().to_string_lossy().ends_with(".part"))
            })
            .unwrap_or(false);
        if partial {
            break;
        }
        assert!(std::time::Instant::now() < deadline, "worker never created a .part file");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // Withdraw control while keeping view access. The host must clear its
    // busy marker immediately and tell the worker to abandon the transfer.
    let active = host.session.as_mut().expect("session active");
    active.state.update_permission(Permission {
        view: true,
        control: false,
    });
    assert!(active.state.effective().view);
    assert!(!active.state.effective().control);
    host.cancel_transfer_without_control().await;
    assert!(host.session.as_ref().unwrap().file_transfer.is_none());

    // Late Data/Eof from the revoked transfer must not resurrect it or emit
    // an event, and the worker must remove the temporary file.
    host.files
        .send(file_transfer::Command::Data {
            session: 710,
            chunk: b"late data".to_vec(),
        })
        .await;
    host.files
        .send(file_transfer::Command::Eof { session: 710 })
        .await;
    let deadline = std::time::Instant::now() + Duration::from_secs(5);
    loop {
        let leftovers = std::fs::read_dir(&download_dir)
            .map(|dir| {
                dir.filter_map(Result::ok)
                    .filter(|entry| entry.file_name().to_string_lossy().ends_with(".part"))
                    .count()
            })
            .unwrap_or(0);
        if leftovers == 0 {
            break;
        }
        assert!(std::time::Instant::now() < deadline, "revoked .part file was not cleaned up");
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
    assert!(tokio::time::timeout(Duration::from_millis(100), events.recv()).await.is_err());
    assert!(!download_dir.join("revoked.bin").exists());

    // The host must be reusable after the revocation rather than stuck busy.
    let active = host.session.as_mut().expect("session active");
    active.state.update_permission(Permission {
        view: true,
        control: true,
    });
    assert!(active.state.effective().control);
    host.control_message(&mut writer, &file_send("tx-after", "after.bin"))
        .await
        .unwrap();
    assert_eq!(
        host.session.as_ref().unwrap().file_transfer.as_deref(),
        Some("tx-after")
    );
    let event = next_file_event(&mut events).await;
    assert!(
        matches!(event, file_transfer::Event::Accepted { ref transfer_id, .. } if transfer_id == "tx-after")
    );
    host.handle_file_event(&mut writer, event).await.unwrap();
    assert_eq!(next_control(&mut reader).await["params"]["action"], "file_accept");

    host.teardown().await;
    drop(host);
    drop(events);
    let _ = worker.await;
    let _ = std::fs::remove_dir_all(&root);
}
