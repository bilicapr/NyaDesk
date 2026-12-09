use std::env;
use std::io;
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use x11rb::NONE;
use x11rb::connection::Connection;
use x11rb::protocol::xproto::{
    BUTTON_PRESS_EVENT, BUTTON_RELEASE_EVENT, ConnectionExt as _, ImageFormat, ImageOrder,
    KEY_PRESS_EVENT, KEY_RELEASE_EVENT, MOTION_NOTIFY_EVENT, Window,
};
use x11rb::protocol::xtest::ConnectionExt as _;
use x11rb::rust_connection::RustConnection;

use super::{
    Access, Desktop, Pixels, Source, evdev_key, input_denied, invalid_input, permission_label,
    valid_pixels,
};
use crate::input::Event;
use crate::media::Queue;

pub(crate) struct Capture {
    connection: RustConnection,
    root: Window,
    width: u16,
    height: u16,
}

pub(crate) struct Input {
    connection: Option<RustConnection>,
    root: Window,
    width: u16,
    height: u16,
}

fn connect() -> Result<(RustConnection, usize)> {
    let display = env::var("DISPLAY").context("X11 DISPLAY is unset")?;
    let local = display.strip_prefix(':').is_some_and(|name| {
        let (number, screen) = name.split_once('.').unwrap_or((&name, "0"));
        !number.is_empty()
            && !screen.is_empty()
            && number
                .bytes()
                .chain(screen.bytes())
                .all(|b| b.is_ascii_digit())
    });
    ensure!(local, "a local X11 display is required");
    x11rb::connect(Some(&display)).context("connect to the current user's X11 display")
}

fn supports_input(conn: &RustConnection) -> bool {
    conn.xtest_get_version(2, 2)
        .ok()
        .and_then(|cookie| cookie.reply().ok())
        .is_some_and(|version| version.major_version >= 2)
}

pub(super) fn check_permissions() -> Result<()> {
    let (conn, _) = connect()?;
    println!("Linux X11 display access: available");
    println!(
        "Linux XTEST (keyboard and pointer): {}",
        permission_label(supports_input(&conn))
    );
    Ok(())
}

pub(super) fn open(control: bool) -> Result<Desktop> {
    let (connection, screen_index) = connect()?;
    let setup = connection.setup();
    let screen = setup
        .roots
        .get(screen_index)
        .context("X11 screen not present")?;
    let root = screen.root;
    let geometry = connection.get_geometry(root)?.reply()?;
    let (width, height) = (geometry.width, geometry.height);
    ensure!(
        valid_pixels(width.into(), height.into())
            && width <= i16::MAX as u16
            && height <= i16::MAX as u16,
        "X11 display dimensions are unsupported"
    );
    let visual = screen
        .allowed_depths
        .iter()
        .flat_map(|d| d.visuals.iter())
        .find(|v| v.visual_id == screen.root_visual)
        .context("missing X11 root visual")?;
    ensure!(
        setup.image_byte_order == ImageOrder::LSB_FIRST
            && setup
                .pixmap_formats
                .iter()
                .any(|f| f.depth == geometry.depth && f.bits_per_pixel == 32)
            && (visual.red_mask, visual.green_mask, visual.blue_mask) == (0xff0000, 0xff00, 0xff),
        "X11 display requires a 32-bit BGRX image layout"
    );
    let input_connection = if control {
        connect()
            .ok()
            .filter(|(conn, i)| {
                supports_input(conn) && conn.setup().roots.get(*i).is_some_and(|s| s.root == root)
            })
            .map(|(conn, _)| conn)
    } else {
        None
    };

    Ok(Desktop::new(
        Source::X11(Capture {
            connection,
            root,
            width,
            height,
        }),
        Access::X11(Input {
            connection: input_connection,
            root,
            width,
            height,
        }),
    ))
}

impl Capture {
    pub(super) fn run(
        self,
        queue: &Queue,
        push: &mut impl FnMut(Pixels) -> Result<()>,
    ) -> Result<()> {
        // Portable first pass for local X11. Bound full-root copies and use the
        // same root geometry for capture and absolute input.
        let frame_period = Duration::from_millis(33);
        while !queue.is_closed() {
            let started = std::time::Instant::now();
            ensure!(
                self.connection
                    .get_geometry(self.root)?
                    .reply()
                    .is_ok_and(|g| (g.width, g.height) == (self.width, self.height)),
                "X11 desktop geometry changed"
            );
            let image = self
                .connection
                .get_image(
                    ImageFormat::Z_PIXMAP,
                    self.root,
                    0,
                    0,
                    self.width,
                    self.height,
                    u32::MAX,
                )?
                .reply()
                .context("read the X11 desktop")?;
            let stride = usize::from(self.width) * 4;
            ensure!(
                image.data.len() == stride * usize::from(self.height),
                "unexpected X11 image stride"
            );
            push(Pixels {
                width: self.width.into(),
                height: self.height.into(),
                stride,
                bgra: image.data,
            })?;
            std::thread::sleep(frame_period.saturating_sub(started.elapsed()));
        }
        Ok(())
    }
}

impl Input {
    pub(super) fn control_allowed(&self) -> bool {
        self.connection.is_some()
    }

    pub(super) fn inject(&self, event: Event) -> io::Result<()> {
        let connection = self.connection.as_ref().ok_or_else(input_denied)?;
        let fake = |kind, detail, root, x, y| -> io::Result<()> {
            connection
                .xtest_fake_input(kind, detail, 0, root, x, y, 0)
                .map_err(io::Error::other)?
                .check()
                .map_err(io::Error::other)
        };
        match event {
            Event::Key { code, down } => {
                // Xorg's evdev keymap offsets kernel keycodes by eight.
                let setup = connection.setup();
                let key = evdev_key(code)
                    .and_then(|code| code.checked_add(8))
                    .filter(|k| (setup.min_keycode..=setup.max_keycode).contains(k))
                    .ok_or_else(|| invalid_input("unsupported X11 HID usage"))?;
                fake(
                    if down {
                        KEY_PRESS_EVENT
                    } else {
                        KEY_RELEASE_EVENT
                    },
                    key,
                    NONE,
                    0,
                    0,
                )
            }
            Event::MouseMove { x, y, screen: 0 } => fake(
                MOTION_NOTIFY_EVENT,
                0,
                self.root,
                (x * f64::from(self.width - 1)).round() as i16,
                (y * f64::from(self.height - 1)).round() as i16,
            ),
            Event::MouseButton { button, down } => {
                let button = [1, 3, 2, 8, 9]
                    .get(usize::from(button.saturating_sub(1)))
                    .copied()
                    .filter(|_| button != 0)
                    .ok_or_else(|| invalid_input("unsupported X11 mouse button"))?;
                fake(
                    if down {
                        BUTTON_PRESS_EVENT
                    } else {
                        BUTTON_RELEASE_EVENT
                    },
                    button,
                    NONE,
                    0,
                    0,
                )
            }
            Event::Wheel { dx, dy } => {
                // XTEST has no smooth axes. Bound the number of paired button
                // requests per event even if an old peer sends a huge delta.
                for (delta, positive, negative) in [(dx, 7, 6), (dy, 4, 5)] {
                    let button = if delta > 0.0 { positive } else { negative };
                    for _ in 0..delta.abs().min(12.0) as u8 {
                        fake(BUTTON_PRESS_EVENT, button, NONE, 0, 0)?;
                        fake(BUTTON_RELEASE_EVENT, button, NONE, 0, 0)?;
                    }
                }
                Ok(())
            }
            _ => Err(invalid_input("input is outside the shared X11 screen")),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use x11rb::protocol::xproto::{ChangeWindowAttributesAux, EventMask, InputFocus};

    #[test]
    #[ignore = "requires an isolated Xvfb display"]
    fn local_x11_capture_and_xtest_injection_round_trip() {
        let (observer, screen_index) = connect().expect("connect to isolated X server");
        let screen = &observer.setup().roots[screen_index];
        observer
            .change_window_attributes(
                screen.root,
                &ChangeWindowAttributesAux::new()
                    .event_mask(EventMask::KEY_PRESS | EventMask::KEY_RELEASE),
            )
            .unwrap()
            .check()
            .unwrap();
        observer
            .set_input_focus(InputFocus::PARENT, screen.root, x11rb::CURRENT_TIME)
            .unwrap()
            .check()
            .unwrap();
        observer.flush().unwrap();

        let desktop = open(true).expect("open authorized local X11 desktop");
        assert!(desktop.access.control_allowed(), "XTEST must be available");
        let Desktop { source, access, .. } = desktop;
        let Some(Source::X11(capture)) = source else {
            panic!("expected the X11 capture backend");
        };
        let Access::X11(input) = access else {
            panic!("expected the X11 input backend");
        };

        let queue = Queue::new();
        let mut captured = false;
        capture
            .run(&queue, &mut |pixels| {
                assert!(pixels.width >= 320 && pixels.height >= 200);
                assert_eq!(pixels.stride, pixels.width as usize * 4);
                assert_eq!(pixels.bgra.len(), pixels.stride * pixels.height as usize);
                captured = true;
                queue.close();
                Ok(())
            })
            .expect("read a frame from the virtual X11 root");
        assert!(captured, "capture worker did not deliver a frame");

        let keycode = evdev_key(0x04).unwrap() + 8;
        input
            .inject(Event::Key {
                code: 0x04,
                down: true,
            })
            .unwrap();
        assert_key_event(&observer, keycode, true);
        input
            .inject(Event::Key {
                code: 0x04,
                down: false,
            })
            .unwrap();
        assert_key_event(&observer, keycode, false);
    }

    fn assert_key_event(connection: &RustConnection, keycode: u8, pressed: bool) {
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        loop {
            if let Some(event) = connection.poll_for_event().unwrap() {
                match event {
                    x11rb::protocol::Event::KeyPress(event) if pressed => {
                        assert_eq!(event.detail, keycode);
                        return;
                    }
                    x11rb::protocol::Event::KeyRelease(event) if !pressed => {
                        assert_eq!(event.detail, keycode);
                        return;
                    }
                    _ => {}
                }
            }
            assert!(
                std::time::Instant::now() < deadline,
                "timed out waiting for XTEST key {} event",
                if pressed { "press" } else { "release" }
            );
            std::thread::sleep(Duration::from_millis(5));
        }
    }
}
