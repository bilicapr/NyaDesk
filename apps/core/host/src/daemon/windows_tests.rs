use std::time::Duration;

use clap::Parser;
use serde_json::json;
use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
use tokio::net::windows::named_pipe::ServerOptions;
use tokio::time::timeout;

use super::*;
use crate::ipc::VIDEO;

async fn request(pipe: &mut (impl AsyncRead + Unpin)) -> Value {
    let (kind, payload) = ipc::read_frame(pipe).await.unwrap().unwrap();
    assert_eq!(kind, CONTROL);
    serde_json::from_slice(&payload).unwrap()
}

async fn event(pipe: &mut (impl AsyncWrite + Unpin), name: &str, data: Value) {
    ipc::send_json(pipe, json!({"event":name,"data":data}))
        .await
        .unwrap();
}

#[tokio::test(flavor = "multi_thread")]
#[ignore = "requires an unlocked interactive Windows desktop with DXGI"]
async fn windows_pipe_view_session() {
    let profile = format!("host-test-{}", std::process::id());
    let path = format!(r"\\.\pipe\nyadesk-net-{profile}");
    let mut control = ServerOptions::new()
        .first_pipe_instance(true)
        .create(&path)
        .unwrap();
    let mut media = ServerOptions::new()
        .first_pipe_instance(true)
        .create(format!("{path}-media"))
        .unwrap();
    let cli =
        Cli::try_parse_from(["nyadesk-host", "--profile", &profile, "--auto-accept"]).unwrap();
    let host = tokio::spawn(async move {
        run(
            &cli,
            CaptureOptions {
                fps: 30,
                bitrate_bps: 4_000_000,
                max_width: nyadesk_core::encode::h264::MAX_WIDTH,
                fixed_canvas: false,
                max_height: nyadesk_core::encode::h264::MAX_HEIGHT,
                codec: nyadesk_core::encode::h264::Codec::H264,
                screen: 0,
            },
        )
        .await
    });
    timeout(Duration::from_secs(20), async {
        control.connect().await.unwrap();
        assert_eq!(request(&mut control).await, json!({"id":"h1","method":"hello","params":{"role":"host","profile":profile,"proto":1}}));
        ipc::send_json(&mut control, json!({"id":"h1","ok":true})).await.unwrap();
        media.connect().await.unwrap();
        assert_eq!(request(&mut media).await, json!({"id":"m1","method":"media.hello","params":{"role":"host"}}));
        ipc::send_json(&mut media, json!({"id":"m1","ok":true})).await.unwrap();

        event(&mut control, "session.incoming", json!({"session_id":"42","from_device_id":"HOSTTEST2","fingerprint":"a".repeat(64),"auto_accept":false,"allow_control":false})).await;
        let request_id = request(&mut control).await;
        assert_eq!(request_id, json!({"id":"accept-42","method":"session.accept","params":{"session_id":"42","allow":{"view":true,"control":false}}}));
        event(&mut control, "session.state", json!({"session_id":"42","state":"connected"})).await;
        // Even this permission update cannot elevate the local view policy.
        event(&mut control, "session.permission", json!({"session_id":"42","view":true,"control":true})).await;
        ipc::send_json(&mut control, json!({"id":"accept-42","ok":true})).await.unwrap();
        let (kind, bytes) = ipc::read_frame(&mut media).await.unwrap().unwrap();
        assert_eq!(kind, VIDEO);
        assert_eq!(&bytes[..8], &42u64.to_le_bytes());
        assert_eq!(bytes[16] & 0b111, 0b111);
        assert!(bytes[30..].starts_with(&[0, 0, 0, 1]));

        // Zero detents are inert even if validation regresses.
        ipc::write_frame(&mut control, INPUT, br#"{"session_id":"42","event":{"kind":"wheel","dx":0,"dy":0}}"#).await.unwrap();
        event(&mut control, "session.state", json!({"session_id":"42","state":"closed"})).await;
        event(&mut control, "session.close", json!({})).await;
        control.flush().await.unwrap();
        host.await.unwrap().unwrap();
    }).await.expect("named-pipe scenario timed out");
}
