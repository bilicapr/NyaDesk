use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use anyhow::Result;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use tokio::io::{AsyncWrite, AsyncWriteExt};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;
use tokio::time::Instant;

use crate::ipc;

pub const MAX_FILE_SIZE: u64 = 2 << 30;
pub const MAX_NAME_BYTES: usize = 255;
pub const MAX_TRANSFER_ID_BYTES: usize = 64;
pub const IDLE_TIMEOUT: Duration = Duration::from_secs(60);

const DOWNLOAD_SUBDIR: &str = "NyaDesk";
const COMMAND_QUEUE: usize = 64;
const EVENT_QUEUE: usize = 32;
const MAX_COLLISION_SUFFIX: u32 = 9_999;
const MAX_TEMP_CREATION_ATTEMPTS: usize = 16;

static NEXT_REQUEST_ID: AtomicU64 = AtomicU64::new(1);
static NEXT_TEMP_TOKEN: AtomicU64 = AtomicU64::new(1);

pub enum Command {
    Start {
        session: u64,
        transfer_id: String,
        name: String,
        size: u64,
        sha256: [u8; 32],
    },
    Data {
        session: u64,
        chunk: Vec<u8>,
    },
    Eof {
        session: u64,
    },
    Cancel {
        session: u64,
        transfer_id: Option<String>,
    },
}

#[derive(Debug)]
pub enum Event {
    Accepted {
        session: u64,
        transfer_id: String,
    },
    Rejected {
        session: u64,
        transfer_id: String,
        reason: String,
    },
    Cancelled {
        session: u64,
        transfer_id: String,
        reason: String,
    },
    Done {
        session: u64,
        transfer_id: String,
        saved_name: String,
    },
}

/// `Default` yields a detached sender; only tests and pre-session host states
/// use it.
#[derive(Clone, Default)]
pub struct Sender {
    tx: Option<mpsc::Sender<Command>>,
}

impl Sender {
    pub async fn send(&self, command: Command) {
        if let Some(tx) = &self.tx {
            let _ = tx.send(command).await;
        }
    }
}

#[cfg(test)]
impl Sender {
    pub fn test_channel() -> (Self, mpsc::Receiver<Command>) {
        let (tx, rx) = mpsc::channel(COMMAND_QUEUE);
        (Self { tx: Some(tx) }, rx)
    }
}

pub fn spawn() -> (Sender, mpsc::Receiver<Event>, JoinHandle<()>) {
    let (tx, rx) = mpsc::channel(COMMAND_QUEUE);
    let (events, event_rx) = mpsc::channel(EVENT_QUEUE);
    let task = tokio::spawn(run(rx, events, IDLE_TIMEOUT, None));
    (Sender { tx: Some(tx) }, event_rx, task)
}

#[cfg(test)]
pub fn spawn_in(root: PathBuf) -> (Sender, mpsc::Receiver<Event>, JoinHandle<()>) {
    let (tx, rx) = mpsc::channel(COMMAND_QUEUE);
    let (events, event_rx) = mpsc::channel(EVENT_QUEUE);
    let task = tokio::spawn(run(rx, events, IDLE_TIMEOUT, Some(root)));
    (Sender { tx: Some(tx) }, event_rx, task)
}

/// Splits a media IPC file frame payload into its session number and data.
/// An empty data slice is the end-of-file marker.
pub fn parse_frame(payload: &[u8]) -> Option<(u64, &[u8])> {
    let header: [u8; 8] = payload.get(..8)?.try_into().ok()?;
    Some((u64::from_le_bytes(header), &payload[8..]))
}

pub struct Request {
    pub transfer_id: String,
    pub name: String,
    pub size: u64,
    pub sha256: [u8; 32],
}

pub enum FileSendOutcome {
    Start(Request),
    Reject {
        transfer_id: String,
        reason: &'static str,
    },
    /// No usable `transfer_id`: there is nothing to correlate a reply with.
    Ignore,
}

pub fn evaluate_file_send(data: &Value, control: bool, busy: bool) -> FileSendOutcome {
    let Some(transfer_id) = data.get("transfer_id").and_then(Value::as_str) else {
        return FileSendOutcome::Ignore;
    };
    if transfer_id.is_empty() || transfer_id.len() > MAX_TRANSFER_ID_BYTES {
        return FileSendOutcome::Ignore;
    }
    let transfer_id = transfer_id.to_owned();
    if !control {
        return FileSendOutcome::Reject {
            transfer_id,
            reason: "control permission required",
        };
    }
    if busy {
        return FileSendOutcome::Reject {
            transfer_id,
            reason: "another file transfer is already in progress",
        };
    }
    let Some(name) = data
        .get("name")
        .and_then(Value::as_str)
        .and_then(clean_file_name)
    else {
        return FileSendOutcome::Reject {
            transfer_id,
            reason: "invalid file name",
        };
    };
    let Some(size) = data.get("size").and_then(Value::as_u64) else {
        return FileSendOutcome::Reject {
            transfer_id,
            reason: "invalid file size",
        };
    };
    if size == 0 || size > MAX_FILE_SIZE {
        return FileSendOutcome::Reject {
            transfer_id,
            reason: "file size out of range",
        };
    }
    let Some(sha256) = data
        .get("sha256")
        .and_then(Value::as_str)
        .and_then(parse_sha256)
    else {
        return FileSendOutcome::Reject {
            transfer_id,
            reason: "invalid sha256",
        };
    };
    FileSendOutcome::Start(Request {
        transfer_id,
        name,
        size,
        sha256,
    })
}

/// Keeps only the basename, strips control characters and Windows-ambiguous
/// trailing dots/spaces, and rejects traversal, empty and oversized names.
pub fn clean_file_name(raw: &str) -> Option<String> {
    let base = raw.rsplit(['/', '\\']).next().unwrap_or(raw);
    let mut name: String = base.chars().filter(|c| !c.is_control()).collect();
    while name.ends_with([' ', '.']) {
        name.pop();
    }
    if name.is_empty() || name == "." || name == ".." || name.len() > MAX_NAME_BYTES {
        return None;
    }
    // Writing to a reserved DOS device name has surprising side effects.
    if is_reserved_device_name(&name) {
        name.insert(0, '_');
    }
    Some(name)
}

pub fn parse_sha256(text: &str) -> Option<[u8; 32]> {
    let bytes = text.as_bytes();
    if bytes.len() != 64 {
        return None;
    }
    let mut digest = [0u8; 32];
    for (slot, pair) in digest.iter_mut().zip(bytes.chunks_exact(2)) {
        *slot = (hex_digit(pair[0])? << 4) | hex_digit(pair[1])?;
    }
    Some(digest)
}

pub async fn send_control(
    writer: &mut (impl AsyncWrite + Unpin),
    session: u64,
    action: &str,
    fields: Value,
) -> Result<()> {
    let mut params = json!({
        "session_id": session.to_string(),
        "action": action,
    });
    if let Value::Object(fields) = fields
        && let Value::Object(params) = &mut params
    {
        params.extend(fields);
    }
    ipc::send_json(
        writer,
        json!({
            "id": format!("ctrl-file-{}", NEXT_REQUEST_ID.fetch_add(1, Ordering::Relaxed)),
            "method": "session.control",
            "params": params,
        }),
    )
    .await
}

async fn run(
    mut commands: mpsc::Receiver<Command>,
    events: mpsc::Sender<Event>,
    idle: Duration,
    root: Option<PathBuf>,
) {
    let mut transfer: Option<Transfer> = None;
    loop {
        let deadline = transfer.as_ref().map(|transfer| transfer.last_activity + idle);
        tokio::select! {
            command = commands.recv() => {
                let Some(command) = command else {
                    if let Some(transfer) = transfer.take() {
                        transfer.discard().await;
                    }
                    return;
                };
                handle(command, &mut transfer, &events, root.as_deref()).await;
            }
            _ = wait_until(deadline) => {
                if let Some(transfer) = transfer.take() {
                    tracing::warn!(session = transfer.session, "file transfer idle timeout; discarding partial download");
                    let (session, transfer_id) = (transfer.session, transfer.transfer_id.clone());
                    transfer.discard().await;
                    let _ = events.send(Event::Cancelled {
                        session,
                        transfer_id,
                        reason: "transfer timed out".into(),
                    }).await;
                }
            }
        }
    }
}

async fn wait_until(deadline: Option<Instant>) {
    match deadline {
        Some(deadline) => tokio::time::sleep_until(deadline).await,
        None => std::future::pending().await,
    }
}

async fn handle(
    command: Command,
    transfer: &mut Option<Transfer>,
    events: &mpsc::Sender<Event>,
    root: Option<&Path>,
) {
    match command {
        Command::Start {
            session,
            transfer_id,
            name,
            size,
            sha256,
        } => {
            if transfer.is_some() {
                let _ = events
                    .send(Event::Rejected {
                        session,
                        transfer_id,
                        reason: "another file transfer is already in progress".into(),
                    })
                    .await;
                return;
            }
            match Transfer::start(session, transfer_id.clone(), name, size, sha256, root).await {
                Ok(started) => {
                    *transfer = Some(started);
                    let _ = events
                        .send(Event::Accepted {
                            session,
                            transfer_id,
                        })
                        .await;
                }
                Err(reason) => {
                    let _ = events
                        .send(Event::Rejected {
                            session,
                            transfer_id,
                            reason,
                        })
                        .await;
                }
            }
        }
        Command::Data { session, chunk } => {
            let result = {
                let Some(active) = transfer.as_mut().filter(|t| t.session == session) else {
                    return;
                };
                active.last_activity = Instant::now();
                active.write(&chunk).await
            };
            if let Err(reason) = result {
                let Some(active) = transfer.take() else {
                    return;
                };
                tracing::warn!(session, reason, "file transfer aborted");
                let (session, transfer_id) = (active.session, active.transfer_id.clone());
                active.discard().await;
                let _ = events
                    .send(Event::Cancelled {
                        session,
                        transfer_id,
                        reason,
                    })
                    .await;
            }
        }
        Command::Eof { session } => {
            // A stray EOF from another session must leave the active transfer
            // untouched; only take ownership after confirming the session.
            if !transfer.as_ref().is_some_and(|t| t.session == session) {
                return;
            }
            let Some(active) = transfer.take() else {
                return;
            };
            let transfer_id = active.transfer_id.clone();
            match active.finish().await {
                Ok(saved_name) => {
                    let _ = events
                        .send(Event::Done {
                            session,
                            transfer_id,
                            saved_name,
                        })
                        .await;
                }
                Err(reason) => {
                    tracing::warn!(session, reason, "file transfer verification failed");
                    let _ = events
                        .send(Event::Cancelled {
                            session,
                            transfer_id,
                            reason,
                        })
                        .await;
                }
            }
        }
        Command::Cancel {
            session,
            transfer_id,
        } => {
            let matches = transfer.as_ref().is_some_and(|active| {
                active.session == session
                    && transfer_id
                        .as_deref()
                        .is_none_or(|id| active.transfer_id == id)
            });
            if matches && let Some(active) = transfer.take() {
                tracing::info!(session, "file transfer cancelled");
                active.discard().await;
            }
        }
    }
}

struct Transfer {
    session: u64,
    transfer_id: String,
    name: String,
    size: u64,
    sha256: [u8; 32],
    file: tokio::fs::File,
    hasher: Sha256,
    written: u64,
    last_activity: Instant,
    download_dir: PathBuf,
    temp_path: PathBuf,
}

impl Transfer {
    async fn start(
        session: u64,
        transfer_id: String,
        name: String,
        size: u64,
        sha256: [u8; 32],
        root: Option<&Path>,
    ) -> std::result::Result<Self, String> {
        let root = match root {
            Some(root) => root.to_owned(),
            None => download_root().ok_or("download directory is unavailable")?,
        };
        let download_dir = root.join(DOWNLOAD_SUBDIR);
        tokio::fs::create_dir_all(&download_dir)
            .await
            .map_err(|error| format!("create download directory: {error}"))?;
        // The temporary name is random and created with create_new (O_EXCL /
        // CREATE_NEW), so a pre-planted file or symlink can neither be followed
        // nor overwritten. Retry only on an actual name collision.
        let mut created = None;
        let mut last_error = None;
        for _ in 0..MAX_TEMP_CREATION_ATTEMPTS {
            let candidate = download_dir.join(temp_name());
            match tokio::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&candidate)
                .await
            {
                Ok(file) => {
                    created = Some((candidate, file));
                    break;
                }
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => {
                    last_error = Some(error);
                }
                Err(error) => return Err(format!("create temporary file: {error}")),
            }
        }
        let Some((temp_path, file)) = created else {
            return Err(format!(
                "create temporary file: too many name collisions: {}",
                last_error.map_or_else(|| "unknown error".to_owned(), |error| error.to_string())
            ));
        };
        Ok(Self {
            session,
            transfer_id,
            name,
            size,
            sha256,
            file,
            hasher: Sha256::new(),
            written: 0,
            last_activity: Instant::now(),
            download_dir,
            temp_path,
        })
    }

    async fn write(&mut self, chunk: &[u8]) -> std::result::Result<(), String> {
        if chunk.len() as u64 > self.size.saturating_sub(self.written) {
            return Err("received more data than the declared size".into());
        }
        self.file
            .write_all(chunk)
            .await
            .map_err(|error| format!("write file: {error}"))?;
        self.hasher.update(chunk);
        self.written += chunk.len() as u64;
        Ok(())
    }

    async fn finish(mut self) -> std::result::Result<String, String> {
        if self.written != self.size {
            let reason = format!(
                "size mismatch: expected {}, received {}",
                self.size, self.written
            );
            self.discard().await;
            return Err(reason);
        }
        let actual: [u8; 32] = self.hasher.clone().finalize().into();
        if actual != self.sha256 {
            self.discard().await;
            return Err("sha256 mismatch".into());
        }
        if let Err(error) = self.file.flush().await {
            self.discard().await;
            return Err(format!("flush file: {error}"));
        }
        drop(self.file);
        let (stem, extension) = split_name(&self.name);
        // Publish with a same-directory hard link: it fails with AlreadyExists
        // instead of replacing a file or symlink that appeared at the target,
        // eliminating the check-then-rename race.
        for suffix in 0..=MAX_COLLISION_SUFFIX {
            let candidate = if suffix == 0 {
                self.name.clone()
            } else {
                suffix_name(stem, extension, suffix)
            };
            let target = self.download_dir.join(&candidate);
            match tokio::fs::hard_link(&self.temp_path, &target).await {
                Ok(()) => {
                    if let Err(error) = tokio::fs::remove_file(&self.temp_path).await {
                        tracing::warn!(%error, "could not remove linked temporary file");
                    }
                    return Ok(candidate);
                }
                Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(error) => {
                    let _ = tokio::fs::remove_file(&self.temp_path).await;
                    return Err(format!("save file: {error}"));
                }
            }
        }
        let _ = tokio::fs::remove_file(&self.temp_path).await;
        Err("too many files with the same name".into())
    }

    async fn discard(self) {
        drop(self.file);
        let _ = tokio::fs::remove_file(&self.temp_path).await;
    }
}

fn download_root() -> Option<PathBuf> {
    dirs::download_dir().or_else(dirs::home_dir)
}

/// Random, unguessable temporary file name. `RandomState` is seeded from OS
/// entropy by the standard library, so no extra dependency is needed.
fn temp_name() -> String {
    use std::collections::hash_map::RandomState;
    use std::hash::{BuildHasher, Hasher};

    let counter = NEXT_TEMP_TOKEN.fetch_add(1, Ordering::Relaxed);
    let mut token = String::with_capacity(32);
    for _ in 0..2 {
        let mut hasher = RandomState::new().build_hasher();
        hasher.write_u32(std::process::id());
        hasher.write_u64(counter);
        token.push_str(&format!("{:016x}", hasher.finish()));
    }
    format!(".nyadesk-{token}.part")
}

fn split_name(name: &str) -> (&str, Option<&str>) {
    match name.rfind('.') {
        Some(index) if index > 0 && index + 1 < name.len() => {
            (&name[..index], Some(&name[index + 1..]))
        }
        _ => (name, None),
    }
}

fn suffix_name(stem: &str, extension: Option<&str>, suffix: u32) -> String {
    let suffix = match extension {
        Some(extension) => format!(" ({suffix}).{extension}"),
        None => format!(" ({suffix})"),
    };
    let budget = MAX_NAME_BYTES.saturating_sub(suffix.len());
    let mut end = stem.len().min(budget);
    while !stem.is_char_boundary(end) {
        end -= 1;
    }
    truncate_utf8(&format!("{}{suffix}", &stem[..end]), MAX_NAME_BYTES)
}

fn truncate_utf8(text: &str, max: usize) -> String {
    let mut end = text.len().min(max);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_owned()
}

fn hex_digit(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn is_reserved_device_name(name: &str) -> bool {
    let stem = name.split('.').next().unwrap_or(name).trim_end();
    let stem = stem.to_ascii_uppercase();
    matches!(
        stem.as_str(),
        "CON" | "PRN" | "AUX" | "NUL"
            | "COM1" | "COM2" | "COM3" | "COM4" | "COM5" | "COM6" | "COM7" | "COM8" | "COM9"
            | "LPT1" | "LPT2" | "LPT3" | "LPT4" | "LPT5" | "LPT6" | "LPT7" | "LPT8" | "LPT9"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    struct TempDir(PathBuf);

    impl TempDir {
        fn new() -> Self {
            static NEXT: AtomicU64 = AtomicU64::new(1);
            let path = std::env::temp_dir().join(format!(
                "nyadesk-file-transfer-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }

        fn downloads(&self) -> PathBuf {
            self.0.join(DOWNLOAD_SUBDIR)
        }

        fn entries(&self) -> Vec<String> {
            let dir = self.downloads();
            let Ok(entries) = std::fs::read_dir(dir) else {
                return Vec::new();
            };
            let mut names: Vec<String> = entries
                .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
                .collect();
            names.sort();
            names
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    fn digest(data: &[u8]) -> [u8; 32] {
        let mut hasher = Sha256::new();
        hasher.update(data);
        hasher.finalize().into()
    }

    fn start_command(name: &str, size: u64, sha256: [u8; 32]) -> Command {
        Command::Start {
            session: 42,
            transfer_id: "t-1".into(),
            name: name.into(),
            size,
            sha256,
        }
    }

    fn worker(
        temp: &TempDir,
        idle: Duration,
    ) -> (
        mpsc::Sender<Command>,
        mpsc::Receiver<Event>,
        JoinHandle<()>,
    ) {
        let (commands, command_rx) = mpsc::channel(16);
        let (events, event_rx) = mpsc::channel(16);
        let task = tokio::spawn(run(command_rx, events, idle, Some(temp.0.clone())));
        (commands, event_rx, task)
    }

    async fn next_event(events: &mut mpsc::Receiver<Event>) -> Event {
        tokio::time::timeout(Duration::from_secs(5), events.recv())
            .await
            .expect("file transfer worker went silent")
            .expect("file transfer worker stopped")
    }

    #[test]
    fn cleans_names_and_rejects_traversal() {
        assert_eq!(
            clean_file_name("C:\\Users\\x\\..\\evil.txt").as_deref(),
            Some("evil.txt")
        );
        assert_eq!(
            clean_file_name("../../etc/passwd").as_deref(),
            Some("passwd")
        );
        assert_eq!(
            clean_file_name("bad\u{0}na\u{7}me.txt").as_deref(),
            Some("badname.txt")
        );
        assert_eq!(clean_file_name("报告 v1.pdf").as_deref(), Some("报告 v1.pdf"));
        assert_eq!(clean_file_name("name. ").as_deref(), Some("name"));
        assert_eq!(clean_file_name("CON.txt").as_deref(), Some("_CON.txt"));
        for bad in ["", ".", "..", "a/b/", &"a".repeat(MAX_NAME_BYTES + 1)] {
            assert_eq!(clean_file_name(bad), None, "{bad:?}");
        }
        assert_eq!(
            clean_file_name(&"a".repeat(MAX_NAME_BYTES)).map(|name| name.len()),
            Some(MAX_NAME_BYTES)
        );
    }

    #[test]
    fn parses_sha256_hex_case_insensitively() {
        let lower = "a".repeat(64);
        let upper = "A".repeat(64);
        assert_eq!(parse_sha256(&lower), parse_sha256(&upper));
        assert_eq!(parse_sha256(&"0".repeat(64)), Some([0u8; 32]));
        for bad in [
            "0".repeat(63),
            "0".repeat(65),
            format!("{}g", "0".repeat(63)),
        ] {
            assert_eq!(parse_sha256(&bad), None);
        }
    }

    #[test]
    fn file_send_policy_rejects_without_control_or_when_busy() {
        let data = json!({
            "transfer_id": "t-1",
            "name": "report.pdf",
            "size": 3,
            "sha256": "0".repeat(64),
        });
        match evaluate_file_send(&data, false, false) {
            FileSendOutcome::Reject { reason, .. } => {
                assert!(reason.contains("control permission"));
            }
            _ => panic!("view-only session must not start a transfer"),
        }
        match evaluate_file_send(&data, true, true) {
            FileSendOutcome::Reject { reason, .. } => {
                assert!(reason.contains("already in progress"));
            }
            _ => panic!("a second concurrent transfer must be rejected"),
        }
        for (field, value) in [
            ("size", json!(0)),
            ("size", json!(MAX_FILE_SIZE + 1)),
            ("sha256", json!("xyz")),
            ("name", json!("../")),
            ("size", json!(-1)),
        ] {
            let mut bad = data.clone();
            bad[field] = value;
            assert!(
                matches!(
                    evaluate_file_send(&bad, true, false),
                    FileSendOutcome::Reject { .. }
                ),
                "field {field} must reject {bad}"
            );
        }
        match evaluate_file_send(&data, true, false) {
            FileSendOutcome::Start(request) => {
                assert_eq!(request.transfer_id, "t-1");
                assert_eq!(request.name, "report.pdf");
                assert_eq!(request.size, 3);
            }
            _ => panic!("valid request must be accepted"),
        }
        let mut untagged = data;
        untagged.as_object_mut().unwrap().remove("transfer_id");
        assert!(matches!(
            evaluate_file_send(&untagged, true, false),
            FileSendOutcome::Ignore
        ));
    }

    #[test]
    fn parses_media_frames_with_eof_marker() {
        let mut payload = 42u64.to_le_bytes().to_vec();
        assert_eq!(parse_frame(&payload), Some((42, &[][..])));
        payload.extend_from_slice(b"abc");
        assert_eq!(parse_frame(&payload), Some((42, &b"abc"[..])));
        assert_eq!(parse_frame(&[1, 2, 3]), None);
    }

    #[tokio::test]
    async fn saves_verified_file_and_removes_temporary_file() {
        let temp = TempDir::new();
        let (commands, mut events, task) = worker(&temp, IDLE_TIMEOUT);
        let content = b"hello nyadesk file transfer";
        commands
            .send(start_command("报告.txt", content.len() as u64, digest(content)))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { session: 42, .. }));

        commands
            .send(Command::Data {
                session: 42,
                chunk: content[..5].to_vec(),
            })
            .await
            .unwrap();
        commands
            .send(Command::Data {
                session: 42,
                chunk: content[5..].to_vec(),
            })
            .await
            .unwrap();
        commands.send(Command::Eof { session: 42 }).await.unwrap();

        match next_event(&mut events).await {
            Event::Done { saved_name, .. } => assert_eq!(saved_name, "报告.txt"),
            other => panic!("unexpected event {other:?}"),
        }
        assert_eq!(
            std::fs::read(temp.downloads().join("报告.txt")).unwrap(),
            content
        );
        assert_eq!(temp.entries(), vec!["报告.txt".to_owned()]);
        drop(commands);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn appends_suffix_on_name_collision() {
        let temp = TempDir::new();
        std::fs::create_dir_all(temp.downloads()).unwrap();
        std::fs::write(temp.downloads().join("report.txt"), b"old").unwrap();
        let (commands, mut events, task) = worker(&temp, IDLE_TIMEOUT);
        let content = b"new content";
        commands
            .send(start_command("report.txt", content.len() as u64, digest(content)))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        commands
            .send(Command::Data {
                session: 42,
                chunk: content.to_vec(),
            })
            .await
            .unwrap();
        commands.send(Command::Eof { session: 42 }).await.unwrap();
        match next_event(&mut events).await {
            Event::Done { saved_name, .. } => assert_eq!(saved_name, "report (1).txt"),
            other => panic!("unexpected event {other:?}"),
        }
        assert_eq!(
            std::fs::read(temp.downloads().join("report (1).txt")).unwrap(),
            content
        );
        assert_eq!(std::fs::read(temp.downloads().join("report.txt")).unwrap(), b"old");
        drop(commands);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn aborts_when_more_data_than_declared_arrives() {
        let temp = TempDir::new();
        let (commands, mut events, task) = worker(&temp, IDLE_TIMEOUT);
        let content = b"12345";
        commands
            .send(start_command("a.bin", 4, digest(content)))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        commands
            .send(Command::Data {
                session: 42,
                chunk: content.to_vec(),
            })
            .await
            .unwrap();
        match next_event(&mut events).await {
            Event::Cancelled { reason, .. } => assert!(reason.contains("declared size")),
            other => panic!("unexpected event {other:?}"),
        }
        assert_eq!(temp.entries(), Vec::<String>::new());
        drop(commands);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn rejects_checksum_mismatch_and_removes_temporary_file() {
        let temp = TempDir::new();
        let (commands, mut events, task) = worker(&temp, IDLE_TIMEOUT);
        let content = b"payload";
        commands
            .send(start_command("a.bin", content.len() as u64, [7u8; 32]))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        commands
            .send(Command::Data {
                session: 42,
                chunk: content.to_vec(),
            })
            .await
            .unwrap();
        commands.send(Command::Eof { session: 42 }).await.unwrap();
        match next_event(&mut events).await {
            Event::Cancelled { reason, .. } => assert!(reason.contains("sha256")),
            other => panic!("unexpected event {other:?}"),
        }
        assert_eq!(temp.entries(), Vec::<String>::new());
        drop(commands);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn times_out_an_idle_transfer_and_removes_temporary_file() {
        let temp = TempDir::new();
        let (commands, mut events, task) = worker(&temp, Duration::from_millis(20));
        commands
            .send(start_command("a.bin", 10, [0u8; 32]))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        match next_event(&mut events).await {
            Event::Cancelled { reason, .. } => assert!(reason.contains("timed out")),
            other => panic!("unexpected event {other:?}"),
        }
        assert_eq!(temp.entries(), Vec::<String>::new());
        drop(commands);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn duplicate_start_is_rejected_until_the_first_transfer_ends() {
        let temp = TempDir::new();
        let (commands, mut events, task) = worker(&temp, IDLE_TIMEOUT);
        commands
            .send(start_command("one.bin", 3, [0u8; 32]))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        commands
            .send(Command::Start {
                session: 42,
                transfer_id: "t-2".into(),
                name: "two.bin".into(),
                size: 3,
                sha256: [0u8; 32],
            })
            .await
            .unwrap();
        match next_event(&mut events).await {
            Event::Rejected { reason, .. } => assert!(reason.contains("in progress")),
            other => panic!("unexpected event {other:?}"),
        }
        commands
            .send(Command::Cancel {
                session: 42,
                transfer_id: Some("t-1".into()),
            })
            .await
            .unwrap();
        commands
            .send(Command::Start {
                session: 42,
                transfer_id: "t-2".into(),
                name: "two.bin".into(),
                size: 3,
                sha256: [0u8; 32],
            })
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        // Only the second transfer's temporary file may remain.
        let entries = temp.entries();
        assert_eq!(entries.len(), 1, "unexpected entries: {entries:?}");
        assert!(entries[0].starts_with(".nyadesk-") && entries[0].ends_with(".part"));
        assert!(!entries[0].contains("two.bin"));
        drop(commands);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn cancel_cleans_the_partial_download() {
        let temp = TempDir::new();
        let (commands, mut events, task) = worker(&temp, IDLE_TIMEOUT);
        commands
            .send(start_command("a.bin", 10, [0u8; 32]))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        commands
            .send(Command::Data {
                session: 42,
                chunk: vec![1, 2, 3],
            })
            .await
            .unwrap();
        commands
            .send(Command::Cancel {
                session: 42,
                transfer_id: None,
            })
            .await
            .unwrap();
        // Force the worker to process the cancel before inspecting the directory.
        commands
            .send(Command::Start {
                session: 43,
                transfer_id: "t-9".into(),
                name: "b.bin".into(),
                size: 1,
                sha256: [0u8; 32],
            })
            .await
            .unwrap();
        assert!(matches!(
            next_event(&mut events).await,
            Event::Accepted { session: 43, .. }
        ));
        // The cancelled a.bin partial download is gone; only b.bin's remains.
        let entries = temp.entries();
        assert_eq!(entries.len(), 1, "unexpected entries: {entries:?}");
        assert!(entries[0].starts_with(".nyadesk-") && entries[0].ends_with(".part"));
        assert!(!entries[0].contains("b.bin"));
        drop(commands);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn eof_from_another_session_leaves_the_active_transfer_intact() {
        let temp = TempDir::new();
        let (commands, mut events, task) = worker(&temp, IDLE_TIMEOUT);
        let content = b"a transfer that another session must not end";
        commands
            .send(start_command("kept.bin", content.len() as u64, digest(content)))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        let split = content.len() / 2;
        commands
            .send(Command::Data {
                session: 42,
                chunk: content[..split].to_vec(),
            })
            .await
            .unwrap();
        commands.send(Command::Eof { session: 43 }).await.unwrap();
        assert!(
            tokio::time::timeout(Duration::from_millis(100), events.recv())
                .await
                .is_err(),
            "a foreign EOF must neither finish nor cancel the transfer"
        );
        assert_eq!(temp.entries().len(), 1, "partial data must be preserved");

        commands
            .send(Command::Data {
                session: 42,
                chunk: content[split..].to_vec(),
            })
            .await
            .unwrap();
        commands.send(Command::Eof { session: 42 }).await.unwrap();
        match next_event(&mut events).await {
            Event::Done { saved_name, .. } => assert_eq!(saved_name, "kept.bin"),
            other => panic!("unexpected event {other:?}"),
        }
        assert_eq!(std::fs::read(temp.downloads().join("kept.bin")).unwrap(), content);
        assert_eq!(temp.entries(), vec!["kept.bin".to_owned()]);
        drop(commands);
        task.await.unwrap();
    }

    #[tokio::test]
    async fn temporary_files_use_random_names_not_the_destination_name() {
        let temp = TempDir::new();
        let (commands, mut events, task) = worker(&temp, IDLE_TIMEOUT);
        commands
            .send(start_command("two.bin", 3, [0u8; 32]))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        let entries = temp.entries();
        assert_eq!(entries.len(), 1, "unexpected entries: {entries:?}");
        let staged = &entries[0];
        assert!(staged.starts_with(".nyadesk-") && staged.ends_with(".part"), "{staged}");
        assert_eq!(staged.len(), ".nyadesk-".len() + 32 + ".part".len());
        assert!(!staged.contains("two.bin"));
        assert_ne!(staged, &temp_name(), "names must not repeat");
        drop(commands);
        task.await.unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn planted_symlinks_are_neither_followed_nor_overwritten() {
        use std::os::unix::fs::symlink;

        let temp = TempDir::new();
        std::fs::create_dir_all(temp.downloads()).unwrap();
        let victim = temp.0.join("victim.txt");
        std::fs::write(&victim, b"victim").unwrap();
        // The old predictable temporary path and the requested destination are
        // both attacker-planted symlinks pointing at unrelated data.
        symlink(&victim, temp.downloads().join(".nyadesk-two.bin.part")).unwrap();
        symlink(&victim, temp.downloads().join("two.bin")).unwrap();

        let (commands, mut events, task) = worker(&temp, IDLE_TIMEOUT);
        let content = b"new content";
        commands
            .send(start_command("two.bin", content.len() as u64, digest(content)))
            .await
            .unwrap();
        assert!(matches!(next_event(&mut events).await, Event::Accepted { .. }));
        let entries = temp.entries();
        let staged: Vec<&String> = entries
            .iter()
            .filter(|name| {
                name.starts_with(".nyadesk-")
                    && name.ends_with(".part")
                    && name.as_str() != ".nyadesk-two.bin.part"
            })
            .collect();
        assert_eq!(staged.len(), 1, "unexpected entries: {entries:?}");
        assert!(
            std::fs::symlink_metadata(temp.downloads().join(staged[0]))
                .unwrap()
                .file_type()
                .is_file(),
            "the temporary file must be a fresh regular file"
        );
        assert_eq!(std::fs::read(&victim).unwrap(), b"victim");

        commands
            .send(Command::Data {
                session: 42,
                chunk: content.to_vec(),
            })
            .await
            .unwrap();
        commands.send(Command::Eof { session: 42 }).await.unwrap();
        match next_event(&mut events).await {
            Event::Done { saved_name, .. } => assert_eq!(saved_name, "two (1).bin"),
            other => panic!("unexpected event {other:?}"),
        }
        assert_eq!(std::fs::read(temp.downloads().join("two (1).bin")).unwrap(), content);
        assert_eq!(std::fs::read(&victim).unwrap(), b"victim");
        assert!(
            std::fs::symlink_metadata(temp.downloads().join("two.bin"))
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert!(
            std::fs::symlink_metadata(temp.downloads().join(".nyadesk-two.bin.part"))
                .unwrap()
                .file_type()
                .is_symlink()
        );
        drop(commands);
        task.await.unwrap();
    }
}
