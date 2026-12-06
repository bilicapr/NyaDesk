use std::collections::BTreeSet;
use std::io;

use serde::Deserialize;

#[derive(Debug, Deserialize)]
pub struct InputFrame {
    pub session_id: String,
    pub event: Event,
}

#[derive(Clone, Copy, Debug, Deserialize, PartialEq)]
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
    // The core backend has no text injection API.
    #[serde(other)]
    Unsupported,
}

const MAX_WHEEL: f64 = (i32::MAX / 120) as f64;

impl Event {
    pub fn valid(self) -> bool {
        match self {
            Self::Key { code, .. } => (4..=0xff).contains(&code),
            Self::MouseMove { x, y, screen } => {
                screen == 0 && (0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y)
            }
            Self::MouseButton { button, .. } => (1..=5).contains(&button),
            Self::Wheel { dx, dy } => dx.abs() <= MAX_WHEEL && dy.abs() <= MAX_WHEEL,
            Self::Unsupported => false,
        }
    }
}

#[derive(Default)]
pub struct InputState {
    keys: BTreeSet<u16>,
    buttons: BTreeSet<u8>,
    wheel_remainder: (f64, f64),
}

impl InputState {
    pub fn apply(
        &mut self,
        event: Event,
        mut inject: impl FnMut(Event) -> io::Result<()>,
    ) -> io::Result<()> {
        if !event.valid() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "unsupported or out-of-range input",
            ));
        }
        match event {
            Event::Key { code, down } => {
                if down || self.keys.contains(&code) {
                    inject(event)?;
                    if down {
                        self.keys.insert(code);
                    } else {
                        self.keys.remove(&code);
                    }
                }
            }
            Event::MouseButton { button, down } => {
                if down || self.buttons.contains(&button) {
                    inject(event)?;
                    if down {
                        self.buttons.insert(button);
                    } else {
                        self.buttons.remove(&button);
                    }
                }
            }
            Event::Wheel { dx, dy } => {
                let x = dx + self.wheel_remainder.0;
                let y = dy + self.wheel_remainder.1;
                let (dx, dy) = (x.trunc(), y.trunc());
                if dx != 0.0 || dy != 0.0 {
                    inject(Event::Wheel { dx, dy })?;
                }
                self.wheel_remainder = (x - dx, y - dy);
            }
            _ => inject(event)?,
        }
        Ok(())
    }

    pub fn release(&mut self, mut inject: impl FnMut(Event) -> io::Result<()>) {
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
        Event::MouseMove { x, y, .. } => {
            // DXGI screen 0 is the primary display at (0,0). SendInput in core
            // uses VIRTUALDESK, which may start at negative pixel coordinates.
            let (x, y) = unsafe {
                (
                    virtual_coordinate(
                        x,
                        GetSystemMetrics(SM_CXSCREEN),
                        GetSystemMetrics(SM_XVIRTUALSCREEN),
                        GetSystemMetrics(SM_CXVIRTUALSCREEN),
                    )?,
                    virtual_coordinate(
                        y,
                        GetSystemMetrics(SM_CYSCREEN),
                        GetSystemMetrics(SM_YVIRTUALSCREEN),
                        GetSystemMetrics(SM_CYVIRTUALSCREEN),
                    )?,
                )
            };
            input::mouse_move(x, y)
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
        Event::Unsupported => Err(io::ErrorKind::Unsupported.into()),
    }
}

#[cfg(any(windows, test))]
fn virtual_coordinate(
    value: f64,
    primary_size: i32,
    virtual_origin: i32,
    virtual_size: i32,
) -> io::Result<f64> {
    if primary_size <= 0 || virtual_size < primary_size {
        return Err(io::Error::other("invalid desktop dimensions"));
    }
    let pixel = (value * f64::from(primary_size - 1)).round() - f64::from(virtual_origin);
    Ok((pixel / f64::from((virtual_size - 1).max(1))).clamp(0.0, 1.0))
}

#[cfg(not(windows))]
pub fn inject(_event: Event) -> io::Result<()> {
    Err(io::ErrorKind::Unsupported.into())
}

#[cfg(test)]
mod tests {
    use super::*;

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
            serde_json::from_str::<Event>(r#"{"kind":"key","code":65536,"down":true}"#).is_err()
        );
        for text in [
            r#"{"kind":"key","code":0,"down":false}"#,
            r#"{"kind":"mouse_move","x":1.1,"y":0.5,"screen":0}"#,
            r#"{"kind":"mouse_move","x":0.5,"y":0.5,"screen":1}"#,
            r#"{"kind":"mouse_button","button":6,"down":true}"#,
            r#"{"kind":"wheel","dx":0,"dy":100000000}"#,
            r#"{"kind":"key_text","text":"你好"}"#,
        ] {
            assert!(!serde_json::from_str::<Event>(text).unwrap().valid());
        }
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
        for event in [key_up, key, button, wheel, wheel] {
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
    fn maps_primary_monitor_with_negative_virtual_origin() {
        assert_eq!(virtual_coordinate(0.5, 101, 0, 101).unwrap(), 0.5);
        assert_eq!(virtual_coordinate(0.0, 101, -100, 201).unwrap(), 0.5);
        assert_eq!(virtual_coordinate(1.0, 101, -100, 201).unwrap(), 1.0);
    }
}
