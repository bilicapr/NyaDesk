use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::time::{Duration, Instant};
use std::{env, io, os::fd::OwnedFd};

use anyhow::{Context, Result, ensure};
use ashpd::desktop::remote_desktop::{
    Axis, DeviceType, KeyState, RemoteDesktop, SelectDevicesOptions,
};
use ashpd::desktop::screencast::{
    CursorMode, Screencast, SelectSourcesOptions, SourceType, Stream,
};
use ashpd::desktop::{Session, SessionPortal};
use ashpd::zbus::Connection;
use futures_util::StreamExt;
use pipewire as pw;
use pw::spa::param::{
    ParamType,
    format::*,
    video::{VideoFormat, VideoInfoRaw},
};
use pw::spa::pod::{Pod, Value, object, property, serialize::PodSerializer};
use pw::spa::utils::{Direction, Fraction, Rectangle, SpaTypes};
use tokio::{sync::oneshot, task::JoinHandle};

use super::{
    Desktop, FRAME_TIMEOUT, Pixels, Source, evdev_key, input_denied, invalid_input,
    permission_label, valid_pixels,
};
use crate::input::Event;
use crate::media::Queue;

const INPUT_DEVICES: DeviceType = DeviceType::KEYBOARD.union(DeviceType::POINTER);

pub(super) fn is_session() -> bool {
    env::var("XDG_SESSION_TYPE").is_ok_and(|kind| kind.eq_ignore_ascii_case("wayland"))
        || ["WAYLAND_DISPLAY", "WAYLAND_SOCKET"]
            .iter()
            .any(|name| env::var_os(name).is_some_and(|value| !value.is_empty()))
}

pub(super) async fn check_permissions() -> Result<()> {
    tokio::time::timeout(Duration::from_secs(3), async {
        let screen = Screencast::new()
            .await
            .context("Wayland ScreenCast portal is unavailable")?;
        let monitor = screen
            .available_source_types()
            .await?
            .contains(SourceType::MONITOR);
        let input = available_remote(Connection::session().await?)
            .await
            .is_some();
        println!(
            "Wayland monitor sharing portal: {}",
            permission_label(monitor)
        );
        println!(
            "Wayland keyboard and pointer portal: {}",
            permission_label(input)
        );
        println!("Wayland permissions are requested for each sharing session.");
        Ok(())
    })
    .await
    .context("Wayland portal permission check timed out")?
}

async fn available_remote(connection: Connection) -> Option<RemoteDesktop> {
    let remote = RemoteDesktop::with_connection(connection).await.ok()?;
    remote
        .available_device_types()
        .await
        .ok()?
        .contains(INPUT_DEVICES)
        .then_some(remote)
}

enum Portal {
    View(Arc<Session<Screencast>>),
    Control(RemoteDesktop, Arc<Session<RemoteDesktop>>),
}

pub(crate) struct Capture {
    fd: OwnedFd,
    node: u32,
    serial: Option<u64>,
    sharing: Arc<AtomicBool>,
}

pub(crate) struct Access {
    portal: Portal,
    watch: SessionWatch,
    node: u32,
    input_size: Option<(i32, i32)>,
}

struct SessionWatch {
    sharing: Arc<AtomicBool>,
    task: JoinHandle<()>,
}

impl SessionWatch {
    async fn start<T: SessionPortal + Send + Sync + 'static>(
        session: Arc<Session<T>>,
    ) -> Result<Self> {
        let sharing = Arc::new(AtomicBool::new(true));
        let active = sharing.clone();
        let (ready_tx, ready_rx) = oneshot::channel();
        let task = tokio::spawn(async move {
            match session.receive_closed().await {
                Ok(signals) => {
                    let _ = ready_tx.send(Ok(()));
                    let _ = std::pin::pin!(signals).next().await;
                }
                Err(err) => {
                    let _ = ready_tx.send(Err(err));
                }
            }
            active.store(false, Ordering::Release);
        });
        let watch = Self { sharing, task };
        // Install the watch before starting the portal request. If the request
        // is canceled or times out, dropping the watch releases its session ref.
        ready_rx.await.context("Wayland permission watch ended")??;
        Ok(watch)
    }
}

impl Drop for SessionWatch {
    fn drop(&mut self) {
        self.sharing.store(false, Ordering::Release);
        self.task.abort();
    }
}

pub(super) async fn open(control: bool) -> Result<Desktop> {
    // Losing this dedicated D-Bus owner closes outstanding portal
    // requests and sessions when authorization is canceled.
    let connection = Connection::session()
        .await
        .context("connect to the user's Wayland portal")?;
    let screen = Screencast::with_connection(connection.clone())
        .await
        .context("Wayland ScreenCast portal unavailable")?;
    let cursor = if screen
        .available_cursor_modes()
        .await?
        .contains(CursorMode::EMBEDDED)
    {
        CursorMode::EMBEDDED
    } else {
        CursorMode::HIDDEN
    };
    let sources = SelectSourcesOptions::default()
        .set_sources(SourceType::MONITOR)
        .set_multiple(false)
        .set_cursor_mode(cursor);
    if control && let Some(remote) = available_remote(connection).await {
        let session = Arc::new(remote.create_session(Default::default()).await?);
        let watch = SessionWatch::start(session.clone()).await?;
        remote
            .select_devices(
                &session,
                SelectDevicesOptions::default().set_devices(INPUT_DEVICES),
            )
            .await?
            .response()?;
        screen.select_sources(&session, sources).await?.response()?;
        let request = remote.start(&session, None, Default::default()).await?;
        let selection = request
            .response()
            .context("Wayland desktop sharing was not approved")?;
        let (stream, node) = selected_stream(selection.streams())?;
        let input_size = stream
            .size()
            .filter(|&(w, h)| w > 0 && h > 0)
            .filter(|_| selection.devices().contains(INPUT_DEVICES));
        let fd = screen
            .open_pipe_wire_remote(&session, Default::default())
            .await?;
        return Ok(desktop(
            fd,
            node,
            stream.pipewire_serial(),
            Portal::Control(remote, session),
            watch,
            input_size,
        ));
    }

    // The local user selected view only, or the portal has no input
    // backend. A denial from a previous picker never triggers a new picker.
    let session = Arc::new(screen.create_session(Default::default()).await?);
    let watch = SessionWatch::start(session.clone()).await?;
    screen.select_sources(&session, sources).await?.response()?;
    let request = screen.start(&session, None, Default::default()).await?;
    let selection = request
        .response()
        .context("Wayland screen sharing was not approved")?;
    let (stream, node) = selected_stream(selection.streams())?;
    let fd = screen
        .open_pipe_wire_remote(&session, Default::default())
        .await?;
    Ok(desktop(
        fd,
        node,
        stream.pipewire_serial(),
        Portal::View(session),
        watch,
        None,
    ))
}

fn selected_stream(streams: &[Stream]) -> Result<(&Stream, u32)> {
    let [stream] = streams else {
        anyhow::bail!("select one monitor in the Wayland sharing dialog");
    };
    Ok((stream, stream.pipe_wire_node_id()))
}

fn desktop(
    fd: OwnedFd,
    node: u32,
    serial: Option<u64>,
    portal: Portal,
    watch: SessionWatch,
    input_size: Option<(i32, i32)>,
) -> Desktop {
    let sharing = watch.sharing.clone();
    Desktop::new(
        Source::Wayland(Capture {
            fd,
            node,
            serial,
            sharing: sharing.clone(),
        }),
        super::Access::Wayland(Access {
            portal,
            watch,
            node,
            input_size,
        }),
    )
}

impl Access {
    pub(super) fn sharing_active(&self) -> bool {
        self.watch.sharing.load(Ordering::Acquire)
    }

    pub(super) fn control_allowed(&self) -> bool {
        self.sharing_active() && self.input_size.is_some()
    }

    pub(super) async fn close(self) {
        self.watch.sharing.store(false, Ordering::Release);
        match &self.portal {
            Portal::View(session) => {
                let _ = session.close().await;
            }
            Portal::Control(_, session) => {
                let _ = session.close().await;
            }
        }
    }

    pub(super) async fn inject(&self, event: Event) -> io::Result<()> {
        let Portal::Control(portal, session) = &self.portal else {
            return Err(input_denied());
        };
        let (w, h) = self
            .input_size
            .filter(|_| self.sharing_active())
            .ok_or_else(input_denied)?;
        let state = |down| {
            if down {
                KeyState::Pressed
            } else {
                KeyState::Released
            }
        };
        let result = match event {
            Event::Key { code, down } => {
                let key = evdev_key(code)
                    .ok_or_else(|| invalid_input("unsupported Wayland HID usage"))?;
                portal
                    .notify_keyboard_keycode(
                        session,
                        i32::from(key),
                        state(down),
                        Default::default(),
                    )
                    .await
            }
            Event::MouseMove { x, y, screen: 0 } => {
                // Portal coordinates are logical pixels relative to the granted stream.
                portal
                    .notify_pointer_motion_absolute(
                        session,
                        self.node,
                        x * f64::from(w - 1),
                        y * f64::from(h - 1),
                        Default::default(),
                    )
                    .await
            }
            Event::MouseButton { button, down } => {
                let button = [0x110, 0x111, 0x112, 0x113, 0x114]
                    .get(usize::from(button.saturating_sub(1)))
                    .copied()
                    .filter(|_| button != 0)
                    .ok_or_else(|| invalid_input("unsupported Wayland mouse button"))?;
                portal
                    .notify_pointer_button(session, button, state(down), Default::default())
                    .await
            }
            Event::Wheel { dx, dy } => {
                for (axis, delta) in [(Axis::Horizontal, dx), (Axis::Vertical, -dy)] {
                    if delta != 0.0 {
                        portal
                            .notify_pointer_axis_discrete(
                                session,
                                axis,
                                delta.clamp(-120.0, 120.0) as i32,
                                Default::default(),
                            )
                            .await
                            .map_err(io::Error::other)?;
                    }
                }
                Ok(())
            }
            _ => return Err(invalid_input("input is outside the shared Wayland display")),
        };
        result.map_err(io::Error::other)
    }
}

impl Capture {
    pub(super) fn run(
        self,
        queue: &Queue,
        push: &mut impl FnMut(Pixels) -> Result<()>,
    ) -> Result<()> {
        pw::init();
        let loop_ = pw::main_loop::MainLoopRc::new(None)?;
        let context = pw::context::ContextRc::new(&loop_, None)?;
        let core = context.connect_fd_rc(self.fd, None)?;
        let mut props = pw::properties::properties! {
            *pw::keys::MEDIA_TYPE => "Video",
            *pw::keys::MEDIA_CATEGORY => "Capture",
            *pw::keys::MEDIA_ROLE => "Screen",
            *pw::keys::NODE_DONT_RECONNECT => "true",
        };
        if let Some(serial) = self.serial {
            props.insert("target.object", serial.to_string());
        }
        let stream = pw::stream::StreamBox::new(&core, "NyaDesk screen sharing", props)?;
        let (sender, receiver) = std::sync::mpsc::sync_channel(1);
        let _listener = stream
            .add_local_listener_with_user_data(VideoInfoRaw::default())
            .param_changed(|_, format, id, param| {
                if id == ParamType::Format.as_raw() {
                    *format = VideoInfoRaw::default();
                    if let Some(param) = param {
                        let _ = format.parse(param);
                    }
                }
            })
            .process(move |stream, format| {
                if let Some(pixels) = read_pixels(stream, format) {
                    let _ = sender.try_send(pixels);
                }
            })
            .register()?;
        let obj = object!(
            SpaTypes::ObjectParamFormat,
            ParamType::EnumFormat,
            property!(FormatProperties::MediaType, Id, MediaType::Video),
            property!(FormatProperties::MediaSubtype, Id, MediaSubtype::Raw),
            property!(
                FormatProperties::VideoFormat,
                Choice,
                Enum,
                Id,
                VideoFormat::BGRx,
                VideoFormat::BGRx,
                VideoFormat::BGRA
            ),
            property!(
                FormatProperties::VideoSize,
                Choice,
                Range,
                Rectangle,
                Rectangle {
                    width: 1920,
                    height: 1080
                },
                Rectangle {
                    width: 2,
                    height: 2
                },
                Rectangle {
                    width: 7680,
                    height: 4320
                }
            ),
            property!(
                FormatProperties::VideoFramerate,
                Choice,
                Range,
                Fraction,
                Fraction { num: 30, denom: 1 },
                Fraction { num: 0, denom: 1 },
                Fraction { num: 60, denom: 1 }
            ),
        );
        let pod = PodSerializer::serialize(std::io::Cursor::new(Vec::new()), &Value::Object(obj))?
            .0
            .into_inner();
        let mut params = [Pod::from_bytes(&pod).context("invalid PipeWire video params")?];
        stream.connect(
            Direction::Input,
            self.serial.is_none().then_some(self.node),
            pw::stream::StreamFlags::AUTOCONNECT | pw::stream::StreamFlags::MAP_BUFFERS,
            &mut params,
        )?;
        let start = Instant::now();
        let mut received = false;
        while !queue.is_closed() {
            ensure!(
                self.sharing.load(Ordering::Acquire),
                "Wayland sharing session ended"
            );
            let iterations = loop_
                .loop_()
                .iterate(pw::loop_::Timeout::Finite(Duration::from_millis(150)));
            ensure!(
                iterations >= 0 || iterations == -libc::EINTR,
                "PipeWire loop stopped ({iterations})"
            );
            match stream.state() {
                pw::stream::StreamState::Error(message) => {
                    anyhow::bail!("PipeWire screen stream: {message}")
                }
                pw::stream::StreamState::Unconnected if received => {
                    anyhow::bail!("PipeWire screen stream disconnected")
                }
                _ => {}
            }
            if let Ok(pixels) = receiver.try_recv() {
                push(pixels)?;
                received = true;
            }
            ensure!(
                received || start.elapsed() < FRAME_TIMEOUT,
                "Wayland sharing did not produce a frame"
            );
        }
        Ok(())
    }
}

fn read_pixels(stream: &pw::stream::Stream, format: &VideoInfoRaw) -> Option<Pixels> {
    // Return every dequeued buffer to PipeWire, even before negotiation
    // completes or if the producer supplied an unsupported pixel format.
    let mut buffer = stream.dequeue_buffer()?;
    let size = format.size();
    let (w, h) = (size.width as usize, size.height as usize);
    if !valid_pixels(w, h) || !matches!(format.format(), VideoFormat::BGRx | VideoFormat::BGRA) {
        return None;
    }
    let data = buffer.datas_mut().first_mut()?;
    let chunk = data.chunk();
    let stride = usize::try_from(chunk.stride()).ok()?;
    let length = stride.checked_mul(h)?;
    if stride < w * 4 || stride > w * 4 + 4096 || length > chunk.size() as usize {
        return None;
    }
    let start = chunk.offset() as usize;
    let pixels = data.data()?.get(start..start.checked_add(length)?)?;
    Some(Pixels {
        width: size.width,
        height: size.height,
        stride,
        bgra: pixels.to_vec(),
    })
}
