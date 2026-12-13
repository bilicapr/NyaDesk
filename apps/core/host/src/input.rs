use std::collections::BTreeSet;
use std::io;
#[cfg(windows)]
use std::sync::{OnceLock, RwLock};

use serde::Deserialize;

#[derive(Debug, Deserialize)]
pub struct InputFrame {
    pub session_id: String,
    pub event: Event,
}

#[derive(Clone, Debug, Deserialize, PartialEq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum Event {
    Key {
        code: u16,
        down: bool,
    },
    MouseMove {
        x: f64,
        y: f64,
        screen: u8,
    },
    MouseButton {
        button: u8,
        down: bool,
    },
    Wheel {
        dx: f64,
        dy: f64,
    },
    /// Committed IME / compose text. Injected as Unicode key events on
    /// Windows; other platforms do not have a text injection backend yet.
    #[cfg(windows)]
    KeyText {
        text: String,
    },
    #[serde(other)]
    Unsupported,
}

const MAX_WHEEL: f64 = (i32::MAX / 120) as f64;
const MAX_SCREENS: u8 = 16;
/// Upper bound on committed text per event (UTF-16 code units). IME commits
/// are short; the cap keeps a hostile peer from flooding the injector.
#[cfg(windows)]
const MAX_TEXT_UNITS: usize = 1024;

impl Event {
    pub fn valid(&self) -> bool {
        match self {
            Self::Key { code, .. } => (4..=0xff).contains(code),
            Self::MouseMove { x, y, screen } => {
                screen < &MAX_SCREENS && (0.0..=1.0).contains(x) && (0.0..=1.0).contains(y)
            }
            Self::MouseButton { button, .. } => (1..=5).contains(button),
            Self::Wheel { dx, dy } => dx.abs() <= MAX_WHEEL && dy.abs() <= MAX_WHEEL,
            #[cfg(windows)]
            Self::KeyText { text } => {
                !text.is_empty() && text.encode_utf16().count() <= MAX_TEXT_UNITS
            }
            Self::Unsupported => false,
        }
    }
}

/// Physical desktop rectangle for a monitor (matching `DXGI_OUTPUT_DESC::DesktopCoordinates`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct MonitorRect {
    pub left: i32,
    pub top: i32,
    pub width: u32,
    pub height: u32,
}

#[cfg(windows)]
fn monitor_cache() -> &'static RwLock<Vec<MonitorRect>> {
    static CACHE: OnceLock<RwLock<Vec<MonitorRect>>> = OnceLock::new();
    CACHE.get_or_init(|| RwLock::new(Vec::new()))
}

/// Updates the cached monitor layout used to translate per-screen normalized
/// mouse coordinates into Windows virtual desktop coordinates.
#[cfg(windows)]
pub fn set_monitors(rects: Vec<MonitorRect>) {
    if let Ok(mut guard) = monitor_cache().write() {
        *guard = rects;
    }
}

#[cfg(windows)]
fn monitor_rect_for(screen: u8) -> Option<MonitorRect> {
    let guard = monitor_cache().read().ok()?;
    guard.get(screen as usize).copied()
}

#[derive(Default)]
pub struct InputState {
    keys: BTreeSet<u16>,
    buttons: BTreeSet<u8>,
    wheel_remainder: (f64, f64),
    // Buttons and wheel events have no coordinates. Only a successful move
    // inside the current screen's content establishes a valid click target.
    #[cfg(windows)]
    pointer_target: Option<(u8, crate::canvas::Canvas)>,
}

impl InputState {
    #[cfg(windows)]
    pub fn apply_fixed(
        &mut self,
        event: Event,
        screen: u8,
        w: u32,
        h: u32,
        inject: impl FnMut(Event) -> io::Result<()>,
    ) -> io::Result<()> {
        let canvas = monitor_rect_for(screen)
            .filter(|r| r.width > 0 && r.height > 0 && w >= 2 && h >= 2)
            .map(|r| crate::canvas::Canvas::fit(r.width, r.height, w, h));
        self.apply_on_canvas(event, screen, canvas, inject)
    }

    #[cfg(windows)]
    fn apply_on_canvas(
        &mut self,
        event: Event,
        screen: u8,
        canvas: Option<crate::canvas::Canvas>,
        inject: impl FnMut(Event) -> io::Result<()>,
    ) -> io::Result<()> {
        let target = canvas.map(|c| (screen, c));
        if self.pointer_target != target {
            self.pointer_target = None;
        }
        match event {
            Event::MouseMove { x, y, .. } => {
                self.pointer_target = None;
                if !event.valid() {
                    return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid pointer"));
                }
                let Some((x, y)) = canvas.and_then(|c| c.point(x, y)) else {
                    return Ok(());
                };
                self.apply(Event::MouseMove { x, y, screen }, inject)?;
                self.pointer_target = target;
                Ok(())
            }
            Event::MouseButton { down: true, .. } | Event::Wheel { .. }
                if self.pointer_target.is_none() => Ok(()),
            // prepare() already suppresses unmatched releases. A held button
            // must still be released at the last injected position in a bar.
            _ => self.apply(event, inject),
        }
    }

    #[cfg(any(windows, target_os = "linux", target_os = "macos", test))]
    pub fn prepare(&mut self, event: Event) -> io::Result<Option<Event>> {
        if !event.valid() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "unsupported or out-of-range input",
            ));
        }
        match &event {
            Event::Key { code, down: false } if !self.keys.contains(code) => Ok(None),
            Event::MouseButton {
                button,
                down: false,
            } if !self.buttons.contains(button) => Ok(None),
            Event::Wheel { dx, dy } => {
                let x = *dx + self.wheel_remainder.0;
                let y = *dy + self.wheel_remainder.1;
                let (dx, dy) = (x.trunc(), y.trunc());
                self.wheel_remainder = (x - dx, y - dy);
                Ok((dx != 0.0 || dy != 0.0).then_some(Event::Wheel { dx, dy }))
            }
            _ => Ok(Some(event)),
        }
    }

    #[cfg(any(windows, target_os = "linux", target_os = "macos", test))]
    pub fn record(&mut self, event: Event) {
        match event {
            Event::Key { code, down: true } => {
                self.keys.insert(code);
            }
            Event::Key { code, down: false } => {
                self.keys.remove(&code);
            }
            Event::MouseButton { button, down: true } => {
                self.buttons.insert(button);
            }
            Event::MouseButton {
                button,
                down: false,
            } => {
                self.buttons.remove(&button);
            }
            _ => {}
        }
    }

    #[cfg(any(windows, test))]
    pub fn apply(
        &mut self,
        event: Event,
        mut inject: impl FnMut(Event) -> io::Result<()>,
    ) -> io::Result<()> {
        #[cfg(windows)]
        if matches!(event, Event::MouseMove { .. }) {
            self.pointer_target = None;
        }
        let previous_wheel = self.wheel_remainder;
        if let Some(event) = self.prepare(event)? {
            if let Err(error) = inject(event.clone()) {
                self.wheel_remainder = previous_wheel;
                return Err(error);
            }
            self.record(event);
        }
        Ok(())
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    pub fn pending_releases(&mut self) -> Vec<Event> {
        self.wheel_remainder = (0.0, 0.0);
        self.buttons
            .iter()
            .map(|&button| Event::MouseButton {
                button,
                down: false,
            })
            .chain(
                self.keys
                    .iter()
                    .map(|&code| Event::Key { code, down: false }),
            )
            .collect()
    }

    #[cfg(any(not(any(target_os = "linux", target_os = "macos")), test))]
    pub fn release(&mut self, mut inject: impl FnMut(Event) -> io::Result<()>) {
        #[cfg(windows)]
        {
            self.pointer_target = None;
        }
        self.wheel_remainder = (0.0, 0.0);
        self.buttons.retain(|&button| {
            let error = inject(Event::MouseButton {
                button,
                down: false,
            })
            .err();
            if let Some(error) = &error {
                tracing::warn!(button, %error, "failed to release mouse button");
            }
            error.is_some()
        });
        self.keys.retain(|&code| {
            let error = inject(Event::Key { code, down: false }).err();
            if let Some(error) = &error {
                tracing::warn!(code, %error, "failed to release HID key");
            }
            error.is_some()
        });
    }
}

#[cfg(windows)]
pub fn init_platform() {
    use windows::Win32::UI::HiDpi::{
        DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
    };

    // Set before querying monitor geometry so the metrics are physical pixels.
    if let Err(error) =
        unsafe { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) }
    {
        tracing::debug!(%error, "unable to set process DPI awareness");
    }
}

#[cfg(windows)]
pub fn inject(event: Event) -> io::Result<()> {
    use nyadesk_core::input::{self, MouseButton};
    use windows::Win32::UI::WindowsAndMessaging::{
        GetSystemMetrics, SM_CXSCREEN, SM_CXVIRTUALSCREEN, SM_CYSCREEN, SM_CYVIRTUALSCREEN,
        SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN,
    };

    match event {
        Event::Key { code, down } => input::key(code, down),
        Event::MouseMove { x, y, screen } => {
            // Translate monitor-local normalized [0, 1] coordinates into the
            // Windows virtual desktop coordinate space using the target monitor's
            // DXGI DesktopCoordinates (falling back to primary screen metrics).
            let (mon_left, mon_top, mon_w, mon_h) = match monitor_rect_for(screen) {
                Some(r) if r.width > 0 && r.height > 0 => {
                    (r.left, r.top, r.width as i32, r.height as i32)
                }
                _ => unsafe {
                    (
                        0,
                        0,
                        GetSystemMetrics(SM_CXSCREEN),
                        GetSystemMetrics(SM_CYSCREEN),
                    )
                },
            };
            let (vx, vy) = unsafe {
                (
                    virtual_coordinate(
                        x,
                        mon_left,
                        mon_w,
                        GetSystemMetrics(SM_XVIRTUALSCREEN),
                        GetSystemMetrics(SM_CXVIRTUALSCREEN),
                    )?,
                    virtual_coordinate(
                        y,
                        mon_top,
                        mon_h,
                        GetSystemMetrics(SM_YVIRTUALSCREEN),
                        GetSystemMetrics(SM_CYVIRTUALSCREEN),
                    )?,
                )
            };
            input::mouse_move(vx, vy)
        }
        Event::MouseButton { button, down } => {
            let button = match button {
                1 => MouseButton::Left,
                2 => MouseButton::Right,
                3 => MouseButton::Middle,
                4 => MouseButton::Back,
                5 => MouseButton::Forward,
                _ => return Err(io::ErrorKind::InvalidInput.into()),
            };
            input::mouse_button(button, down)
        }
        Event::Wheel { dx, dy } => input::wheel(dx as i32, dy as i32),
        #[cfg(windows)]
        Event::KeyText { text } => input::text(&text),
        Event::Unsupported => Err(io::ErrorKind::Unsupported.into()),
    }
}

#[cfg(any(windows, test))]
fn virtual_coordinate(
    value: f64,
    monitor_origin: i32,
    monitor_size: i32,
    virtual_origin: i32,
    virtual_size: i32,
) -> io::Result<f64> {
    if monitor_size <= 0 || virtual_size < monitor_size {
        return Err(io::Error::other("invalid desktop dimensions"));
    }
    let pixel = f64::from(monitor_origin) + (value * f64::from(monitor_size - 1)).round()
        - f64::from(virtual_origin);
    Ok((pixel / f64::from((virtual_size - 1).max(1))).clamp(0.0, 1.0))
}

#[cfg(not(any(windows, target_os = "linux", target_os = "macos")))]
pub fn inject(_event: Event) -> io::Result<()> {
    Err(io::ErrorKind::Unsupported.into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(windows)]
    #[test]
    fn fixed_canvas_maps_content_and_rejects_bars() {
        use crate::canvas::Canvas;
        for (w, h) in [(3840, 2160), (2560, 1440)] {
            for (sw, sh) in [(2560, 1600), (3440, 1440)] {
                let c = Canvas::fit(sw, sh, w, h);
                let mut state = InputState::default();
                let mut sent = Vec::new();
                let motion = |x, y| Event::MouseMove { x, y, screen: 0 };
                let down = Event::MouseButton { button: 1, down: true };
                let up = Event::MouseButton { button: 1, down: false };
                let wheel = Event::Wheel { dx: 0.0, dy: 1.0 };
                let mut send = |event| {
                    state.apply_on_canvas(event, 1, Some(c), |e| {
                        sent.push(e);
                        Ok(())
                    }).unwrap();
                };
                let (near, far) = if c.x > 0 {
                    (motion(0.0, 0.5), motion(1.0, 0.5))
                } else {
                    (motion(0.5, 0.0), motion(0.5, 1.0))
                };
                send(near);
                send(down.clone());
                send(up.clone());
                send(wheel.clone());
                send(motion(f64::from(c.x) / f64::from(w), f64::from(c.y) / f64::from(h)));
                send(down.clone());
                send(far);
                send(wheel.clone());
                send(up.clone());
                send(up.clone());
                send(motion(f64::from(c.x + c.cw - 1) / f64::from(w), f64::from(c.y + c.ch - 1) / f64::from(h)));
                send(wheel.clone());
                assert_eq!(sent, [
                    Event::MouseMove { x: 0.0, y: 0.0, screen: 1 }, down, up,
                    Event::MouseMove { x: 1.0, y: 1.0, screen: 1 }, wheel,
                ]);
            }
        }
    }

    #[cfg(windows)]
    #[test]
    fn fixed_canvas_invalidates_old_targets_and_preserves_keyboard() {
        let mut state = InputState::default();
        let canvas = Some(crate::canvas::Canvas::fit(2560, 1600, 3840, 2160));
        let motion = Event::MouseMove { x: 0.5, y: 0.5, screen: 0 };
        let wheel = Event::Wheel { dx: 1.0, dy: 0.0 };
        let key = Event::Key { code: 4, down: true };
        let mut sent = Vec::new();
        let mut inject = |e| { sent.push(e); Ok(()) };
        state.apply_on_canvas(motion.clone(), 0, canvas, &mut inject).unwrap();
        state.apply_on_canvas(wheel.clone(), 1, canvas, &mut inject).unwrap();
        state.apply_on_canvas(motion.clone(), 1, None, &mut inject).unwrap();
        state.apply_on_canvas(key.clone(), 1, None, &mut inject).unwrap();
        state.apply_on_canvas(wheel.clone(), 1, None, &mut inject).unwrap();
        state.apply(motion.clone(), &mut inject).unwrap();
        state.apply(wheel.clone(), &mut inject).unwrap();
        assert_eq!(&sent[1..], &[key, motion, wheel]);
    }

    #[test]
    fn parses_hid_and_rejects_invalid_inputs() {
        let event: InputFrame = serde_json::from_str(
            r#"{"session_id":"42","event":{"kind":"key","code":228,"down":true}}"#,
        )
        .unwrap();
        assert_eq!(event.session_id, "42");
        assert_eq!(
            event.event,
            Event::Key {
                code: 0xe4,
                down: true
            }
        );
        assert!(event.event.valid());
        assert!(
            serde_json::from_str::<Event>(r#"{"kind":"mouse_move","x":0.5,"y":0.5,"screen":1}"#)
                .unwrap()
                .valid()
        );
        assert!(
            serde_json::from_str::<Event>(r#"{"kind":"key","code":65536,"down":true}"#).is_err()
        );
        for text in [
            r#"{"kind":"key","code":0,"down":false}"#,
            r#"{"kind":"mouse_move","x":1.1,"y":0.5,"screen":0}"#,
            r#"{"kind":"mouse_move","x":0.5,"y":0.5,"screen":16}"#,
            r#"{"kind":"mouse_button","button":6,"down":true}"#,
            r#"{"kind":"wheel","dx":0,"dy":100000000}"#,
        ] {
            assert!(!serde_json::from_str::<Event>(text).unwrap().valid());
        }
        #[cfg(windows)]
        {
            let frame: InputFrame = serde_json::from_str(
                r#"{"session_id":"42","event":{"kind":"key_text","text":"你好🎉"}}"#,
            )
            .unwrap();
            assert_eq!(
                frame.event,
                Event::KeyText {
                    text: "你好🎉".to_owned()
                }
            );
            assert!(frame.event.valid());
            assert!(
                !serde_json::from_str::<Event>(r#"{"kind":"key_text","text":""}"#)
                    .unwrap()
                    .valid()
            );
            let oversized = format!(r#"{{"kind":"key_text","text":"{}"}}"#, "a".repeat(1025));
            assert!(!serde_json::from_str::<Event>(&oversized).unwrap().valid());
        }
        #[cfg(not(windows))]
        assert!(
            !serde_json::from_str::<Event>(r#"{"kind":"key_text","text":"你好"}"#)
                .unwrap()
                .valid()
        );
    }

    #[test]
    fn injects_only_held_releases_and_preserves_fractional_scroll() {
        let key = Event::Key {
            code: 4,
            down: true,
        };
        let key_up = Event::Key {
            code: 4,
            down: false,
        };
        let button = Event::MouseButton {
            button: 2,
            down: true,
        };
        let button_up = Event::MouseButton {
            button: 2,
            down: false,
        };
        let wheel = Event::Wheel { dx: 0.5, dy: -0.5 };
        let mut state = InputState::default();
        let mut sent = Vec::new();
        let mut inject = |event| {
            sent.push(event);
            Ok(())
        };
        for event in [
            key_up.clone(),
            key.clone(),
            button.clone(),
            wheel.clone(),
            wheel.clone(),
        ] {
            state.apply(event, &mut inject).unwrap();
        }
        state.release(&mut inject);
        state.release(&mut inject);
        assert_eq!(
            sent,
            [
                key,
                button,
                Event::Wheel { dx: 1.0, dy: -1.0 },
                button_up,
                key_up
            ]
        );
    }

    #[test]
    fn maps_primary_and_secondary_monitors_across_virtual_desktop() {
        // Single monitor [0..100]
        assert_eq!(virtual_coordinate(0.5, 0, 101, 0, 101).unwrap(), 0.5);
        // Primary [0..100] with left secondary [-100..0], virtual [-100..100] (size 201)
        assert_eq!(virtual_coordinate(0.0, 0, 101, -100, 201).unwrap(), 0.5);
        assert_eq!(virtual_coordinate(1.0, 0, 101, -100, 201).unwrap(), 1.0);
        // Left secondary [-100..0] maps to [0.0 .. 0.5]
        assert_eq!(virtual_coordinate(0.0, -100, 101, -100, 201).unwrap(), 0.0);
        assert_eq!(virtual_coordinate(1.0, -100, 101, -100, 201).unwrap(), 0.5);
        // Right secondary [100..200] with virtual [0..200] (size 201) maps to [0.5 .. 1.0]
        assert_eq!(virtual_coordinate(0.0, 100, 101, 0, 201).unwrap(), 0.5);
        assert_eq!(virtual_coordinate(1.0, 100, 101, 0, 201).unwrap(), 1.0);
    }
}
