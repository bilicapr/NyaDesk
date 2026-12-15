use std::io;
use std::time::Duration;

use anyhow::{Context, Result, bail, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::time::timeout;

pub const CONTROL: u8 = 1;
pub const VIDEO: u8 = 2;
pub const INPUT: u8 = 3;
pub const FILE: u8 = 6;
pub const MAX_FRAME: usize = 16 << 20;
pub(crate) const MAX_CONTROL: usize = 64 << 10;
/// File frames carry an 8-byte session header plus at most 64 KiB of data.
const MAX_FILE_DATA: usize = 64 << 10;
pub const IO_TIMEOUT: Duration = Duration::from_secs(5);

#[cfg(windows)]
pub(crate) type Connection = tokio::net::windows::named_pipe::NamedPipeClient;
#[cfg(unix)]
pub(crate) type Connection = tokio::net::UnixStream;

pub async fn connect(profile: &str, media: bool) -> Result<Connection> {
    #[cfg(windows)]
    {
        use tokio::net::windows::named_pipe::ClientOptions;

        let suffix = if media { "-media" } else { "" };
        let path = format!(r"\\.\pipe\nyadesk-net-{profile}{suffix}");
        use windows::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_PIPE_BUSY};

        let client = timeout(IO_TIMEOUT, async {
            loop {
                // Tokio defaults to SECURITY_IDENTIFICATION, disallowing impersonation.
                match ClientOptions::new().open(&path) {
                    Err(error)
                        if error.raw_os_error().is_some_and(|code| {
                            code as u32 == ERROR_FILE_NOT_FOUND.0
                                || code as u32 == ERROR_PIPE_BUSY.0
                        }) =>
                    {
                        tokio::time::sleep(Duration::from_millis(100)).await
                    }
                    result => return result,
                }
            }
        })
        .await
        .with_context(|| format!("timed out waiting for IPC pipe {path}"))?
        .with_context(|| format!("open IPC pipe {path}"))?;
        check_pipe_peer(&client).with_context(|| format!("verify IPC pipe server {path}"))?;
        Ok(client)
    }
    #[cfg(unix)]
    {
        // SAFETY: geteuid takes no arguments and has no preconditions.
        let uid = unsafe { libc::geteuid() };
        let runtime = std::env::var_os("XDG_RUNTIME_DIR");
        let path = unix_socket_path(runtime.as_deref(), uid, profile, media);
        let connection = timeout(IO_TIMEOUT, tokio::net::UnixStream::connect(&path))
            .await
            .with_context(|| format!("timed out connecting to {}", path.display()))?
            .with_context(|| format!("connect to {}", path.display()))?;
        ensure!(
            connection.peer_cred()?.uid() == uid,
            "IPC peer has another UID"
        );
        Ok(connection)
    }
}

#[cfg(unix)]
fn unix_socket_path(
    runtime: Option<&std::ffi::OsStr>,
    uid: u32,
    profile: &str,
    media: bool,
) -> std::path::PathBuf {
    use std::os::unix::ffi::OsStrExt;
    use std::path::{Component, Path, PathBuf};

    // Same contract as net/internal/ipc/endpoint_unix.go and ui/src/localipc.cpp.
    const MAX_SOCKET_PATH_BYTES: usize = 103;
    let dir = runtime
        .map(Path::new)
        .filter(|path| {
            path.is_absolute()
                && path
                    .as_os_str()
                    .as_bytes()
                    .iter()
                    .all(|b| (b' '..=b'~').contains(b))
                && !path.components().any(|c| c == Component::ParentDir)
        })
        .map(|path| {
            path.components()
                .collect::<PathBuf>()
                .join("nyadesk")
                .join(profile)
        })
        .filter(|dir| {
            dir.join("net-media.sock").as_os_str().as_bytes().len() <= MAX_SOCKET_PATH_BYTES
        })
        .unwrap_or_else(|| PathBuf::from(format!("/tmp/nyadesk-{uid}")).join(profile));
    dir.join(if media { "net-media.sock" } else { "net.sock" })
}

#[cfg(windows)]
fn check_pipe_peer(client: &Connection) -> Result<()> {
    use std::mem::{MaybeUninit, size_of};
    use std::os::windows::io::AsRawHandle;
    use windows::Win32::Foundation::{CloseHandle, HANDLE};
    use windows::Win32::Security::{
        EqualSid, GetTokenInformation, SECURITY_MAX_SID_SIZE, TOKEN_QUERY, TOKEN_USER, TokenUser,
    };
    use windows::Win32::System::Pipes::GetNamedPipeServerProcessId;
    use windows::Win32::System::Threading::{
        GetCurrentProcess, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION,
    };

    struct OwnedHandle(HANDLE);
    impl Drop for OwnedHandle {
        fn drop(&mut self) {
            // SAFETY: these are owned process or token handles obtained from Win32.
            let _ = unsafe { CloseHandle(self.0) };
        }
    }

    #[repr(C)]
    struct TokenBuffer {
        user: TOKEN_USER,
        sid: [u8; SECURITY_MAX_SID_SIZE as usize],
    }

    fn read_token(process: HANDLE, buffer: &mut MaybeUninit<TokenBuffer>) -> Result<()> {
        let mut token = HANDLE::default();
        let mut length = 0;
        // SAFETY: process is valid; the aligned output buffer lives through SID comparison.
        unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) }?;
        let token = OwnedHandle(token);
        unsafe {
            GetTokenInformation(
                token.0,
                TokenUser,
                Some(buffer.as_mut_ptr().cast()),
                size_of::<TokenBuffer>() as u32,
                &mut length,
            )
        }?;
        ensure!(
            length as usize >= size_of::<TOKEN_USER>(),
            "missing pipe peer SID"
        );
        Ok(())
    }

    let mut pid = 0;
    // SAFETY: the borrowed pipe handle remains valid and pid is writable.
    unsafe { GetNamedPipeServerProcessId(HANDLE(client.as_raw_handle()), &mut pid) }?;
    let peer = OwnedHandle(unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid) }?);
    let (mut local_info, mut peer_info) = (
        MaybeUninit::<TokenBuffer>::uninit(),
        MaybeUninit::<TokenBuffer>::uninit(),
    );
    read_token(unsafe { GetCurrentProcess() }, &mut local_info)?;
    read_token(peer.0, &mut peer_info)?;
    // SAFETY: TokenUser initialized both headers and points into their live buffers.
    unsafe {
        EqualSid(
            (*local_info.as_ptr()).user.User.Sid,
            (*peer_info.as_ptr()).user.User.Sid,
        )
    }
    .context("IPC peer has another user SID")
}

fn check_size(kind: u8, length: usize) -> io::Result<()> {
    if length >= MAX_FRAME
        || (matches!(kind, CONTROL | INPUT) && length > MAX_CONTROL)
        || (kind == FILE && length > 8 + MAX_FILE_DATA)
    {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "invalid IPC payload length",
        ));
    }
    Ok(())
}

/// Await the first byte without a deadline so the control connection can idle.
/// Bound the rest of the read and validate the type-specific limit before allocating.
pub async fn read_frame(
    reader: &mut (impl AsyncRead + Unpin),
) -> io::Result<Option<(u8, Vec<u8>)>> {
    let mut header = [0; 5];
    if reader.read(&mut header[..1]).await? == 0 {
        return Ok(None);
    }
    timeout(IO_TIMEOUT, async {
        reader.read_exact(&mut header[1..]).await?;
        let length = u32::from_le_bytes(header[..4].try_into().unwrap()) as usize;
        let payload_len = length.checked_sub(1).ok_or_else(|| {
            io::Error::new(
                io::ErrorKind::InvalidData,
                "IPC length excludes required type byte",
            )
        })?;
        let kind = header[4];
        check_size(kind, payload_len)?;
        if !matches!(kind, CONTROL | VIDEO | INPUT | FILE) {
            // Drain unknown types without allocating up to 16 MiB for them.
            let mut remaining = payload_len;
            let mut scratch = [0; 8192];
            while remaining > 0 {
                let count = remaining.min(scratch.len());
                reader.read_exact(&mut scratch[..count]).await?;
                remaining -= count;
            }
            return Ok(Some((kind, Vec::new())));
        }
        let mut payload = vec![0; payload_len];
        reader.read_exact(&mut payload).await?;
        Ok(Some((kind, payload)))
    })
    .await?
}

/// A cancelled or failed write can leave a partial frame. Close the connection in that case.
/// Coalesces the 5-byte IPC header and payload into a single `write_all` call to
/// halve Named Pipe / Unix socket syscalls.
pub async fn write_frame(
    writer: &mut (impl AsyncWrite + Unpin),
    kind: u8,
    payload: &[u8],
) -> io::Result<()> {
    check_size(kind, payload.len())?;
    let total = 5 + payload.len();
    let len_bytes = ((payload.len() + 1) as u32).to_le_bytes();
    if total <= 4096 {
        let mut stack = [0u8; 4096];
        stack[..4].copy_from_slice(&len_bytes);
        stack[4] = kind;
        stack[5..total].copy_from_slice(payload);
        writer.write_all(&stack[..total]).await
    } else {
        let mut buf = Vec::with_capacity(total);
        buf.extend_from_slice(&len_bytes);
        buf.push(kind);
        buf.extend_from_slice(payload);
        writer.write_all(&buf).await
    }
}

pub async fn send_json(writer: &mut (impl AsyncWrite + Unpin), value: Value) -> Result<()> {
    let bytes = serde_json::to_vec(&value)?;
    timeout(IO_TIMEOUT, write_frame(writer, CONTROL, &bytes))
        .await
        .context("IPC control write timed out")??;
    Ok(())
}

#[derive(Debug, Deserialize)]
pub struct Response {
    pub id: String,
    pub ok: bool,
    pub error: Option<Fault>,
}

#[derive(Debug, Deserialize)]
pub struct Fault {
    pub code: String,
    pub message: String,
}

pub async fn handshake(
    stream: &mut (impl AsyncRead + AsyncWrite + Unpin),
    profile: &str,
    media: bool,
) -> Result<()> {
    let (id, method, params) = if media {
        ("m1", "media.hello", json!({"role":"host"}))
    } else {
        (
            "h1",
            "hello",
            json!({"role":"host","profile":profile,"proto":1}),
        )
    };
    send_json(stream, json!({"id":id,"method":method,"params":params})).await?;
    let (kind, payload) = timeout(IO_TIMEOUT, read_frame(stream))
        .await
        .with_context(|| format!("{method} reply timed out"))??
        .with_context(|| format!("IPC closed during {method}"))?;
    ensure!(kind == CONTROL, "{method} reply must be type 1");
    let response: Response = serde_json::from_slice(&payload).context("parse handshake reply")?;
    ensure!(response.id == id, "unexpected {method} reply ID");
    if !response.ok {
        if let Some(fault) = response.error {
            bail!("{method} rejected: {}: {}", fault.code, fault.message);
        }
        bail!("{method} rejected");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::duplex;

    #[cfg(unix)]
    #[test]
    fn selects_a_pair_of_short_unix_socket_paths() {
        use std::ffi::OsStr;
        use std::path::Path;

        let profile = "p".repeat(32);
        let exact = format!(
            "/{}",
            "x".repeat(103 - format!("//nyadesk/{profile}/net-media.sock").len())
        );
        for (runtime, dir) in [
            (
                "/run/user/1000/./".to_owned(),
                format!("/run/user/1000/nyadesk/{profile}"),
            ),
            (exact.clone(), format!("{exact}/nyadesk/{profile}")),
            (format!("{exact}x"), format!("/tmp/nyadesk-1000/{profile}")),
            (
                "relative".to_owned(),
                format!("/tmp/nyadesk-1000/{profile}"),
            ),
            (
                "/runtime/../run".to_owned(),
                format!("/tmp/nyadesk-1000/{profile}"),
            ),
            ("/tmp/猫".to_owned(), format!("/tmp/nyadesk-1000/{profile}")),
        ] {
            for (media, name) in [(false, "net.sock"), (true, "net-media.sock")] {
                assert_eq!(
                    unix_socket_path(Some(OsStr::new(&runtime)), 1000, &profile, media),
                    Path::new(&dir).join(name),
                );
            }
        }
    }

    #[tokio::test]
    async fn reads_fragmented_and_coalesced_frames() {
        let (mut tx, mut rx) = duplex(32);
        let write = tokio::spawn(async move {
            tx.write_all(&[3, 0]).await.unwrap();
            tokio::task::yield_now().await;
            tx.write_all(&[0, 0, CONTROL, b'{', b'}', 1, 0, 0, 0, INPUT])
                .await
                .unwrap();
            write_frame(&mut tx, VIDEO, &[1, 2]).await.unwrap();
        });
        assert_eq!(
            read_frame(&mut rx).await.unwrap(),
            Some((CONTROL, b"{}".to_vec()))
        );
        assert_eq!(read_frame(&mut rx).await.unwrap(), Some((INPUT, vec![])));
        assert_eq!(
            read_frame(&mut rx).await.unwrap(),
            Some((VIDEO, vec![1, 2]))
        );
        assert_eq!(read_frame(&mut rx).await.unwrap(), None);
        write.await.unwrap();
    }

    #[tokio::test]
    async fn rejects_bad_lengths_and_truncated_frames() {
        for (kind, length) in [
            (CONTROL, 0u32),
            (VIDEO, MAX_FRAME as u32 + 1),
            (INPUT, MAX_CONTROL as u32 + 2),
        ] {
            let (mut tx, mut rx) = duplex(16);
            tx.write_all(&length.to_le_bytes()).await.unwrap();
            tx.write_u8(kind).await.unwrap();
            assert_eq!(
                read_frame(&mut rx).await.unwrap_err().kind(),
                io::ErrorKind::InvalidData
            );
        }
        let mut truncated: &[u8] = &[3, 0, 0, 0, CONTROL, b'{'];
        assert_eq!(
            read_frame(&mut truncated).await.unwrap_err().kind(),
            io::ErrorKind::UnexpectedEof
        );
        assert!(check_size(VIDEO, MAX_FRAME - 1).is_ok());
        assert!(check_size(VIDEO, MAX_FRAME).is_err());
        assert!(check_size(CONTROL, MAX_CONTROL).is_ok());
    }

    #[tokio::test]
    async fn drains_unknown_frames_without_consuming_the_next_frame() {
        let mut bytes: &[u8] = &[3, 0, 0, 0, 99, 7, 8, 1, 0, 0, 0, CONTROL];
        assert_eq!(read_frame(&mut bytes).await.unwrap(), Some((99, vec![])));
        assert_eq!(
            read_frame(&mut bytes).await.unwrap(),
            Some((CONTROL, vec![]))
        );
    }

    #[tokio::test]
    async fn reads_file_frames_and_limits_chunks_to_64_kib() {
        let (mut tx, mut rx) = duplex(256);
        let mut payload = 42u64.to_le_bytes().to_vec();
        payload.extend_from_slice(&[1, 2, 3]);
        let expected = payload.clone();
        write_frame(&mut tx, FILE, &payload).await.unwrap();
        assert_eq!(
            read_frame(&mut rx).await.unwrap(),
            Some((FILE, expected))
        );
        // EOF markers carry only the session header.
        write_frame(&mut tx, FILE, &42u64.to_le_bytes()).await.unwrap();
        assert_eq!(
            read_frame(&mut rx).await.unwrap(),
            Some((FILE, 42u64.to_le_bytes().to_vec()))
        );
        assert!(check_size(FILE, 8 + MAX_FILE_DATA).is_ok());
        assert!(check_size(FILE, 8 + MAX_FILE_DATA + 1).is_err());
    }
}
