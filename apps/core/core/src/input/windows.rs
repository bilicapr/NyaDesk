use std::io::{Error, ErrorKind, Result};
use std::mem::size_of;

use ::windows::Win32::Foundation::{GetLastError, SetLastError, WIN32_ERROR};
use ::windows::Win32::UI::Input::KeyboardAndMouse::*;

// Set-1 scan codes for USB HID Keyboard/Keypad usages. Encode an E0 prefix as
// bit 8. Pause has an E1 sequence and is sent separately as VK_PAUSE.
fn scan_code(usage: u16) -> Option<u16> {
    const LETTERS: [u16; 26] = [
        0x1e, 0x30, 0x2e, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32, 0x31, 0x18,
        0x19, 0x10, 0x13, 0x1f, 0x14, 0x16, 0x2f, 0x11, 0x2d, 0x15, 0x2c,
    ];
    Some(match usage {
        0x04..=0x1d => LETTERS[usize::from(usage - 0x04)], // A–Z
        0x1e..=0x27 => usage - 0x1c,                       // 1–0
        0x28 => 0x1c,                                      // Enter
        0x29 => 0x01,                                      // Esc
        0x2a => 0x0e,                                      // Backspace
        0x2b => 0x0f,                                      // Tab
        0x2c => 0x39,                                      // Space
        0x2d..=0x2e => usage - 0x21,                       // - =
        0x2f..=0x30 => usage - 0x15,                       // [ ]
        0x31 | 0x32 => 0x2b,                               // Backslash / non-US #
        0x33..=0x35 => usage - 0x0c,                       // ; ' `
        0x36..=0x38 => usage - 0x03,                       // , . /
        0x39 => 0x3a,                                      // Caps Lock
        0x3a..=0x43 => usage + 1,                          // F1–F10
        0x44..=0x45 => usage + 0x13,                       // F11–F12
        0x46 => 0x137,                                     // Print Screen
        0x47 => 0x46,                                      // Scroll Lock
        0x49 => 0x152,                                     // Insert
        0x4a => 0x147,                                     // Home
        0x4b => 0x149,                                     // Page Up
        0x4c => 0x153,                                     // Delete
        0x4d => 0x14f,                                     // End
        0x4e => 0x151,                                     // Page Down
        0x4f => 0x14d,                                     // Right
        0x50 => 0x14b,                                     // Left
        0x51 => 0x150,                                     // Down
        0x52 => 0x148,                                     // Up
        0x53 => 0x145,                                     // Num Lock
        0x54 => 0x135,                                     // Keypad divide
        0x55 => 0x37,                                      // Keypad multiply
        0x56 => 0x4a,                                      // Keypad subtract
        0x57 => 0x4e,                                      // Keypad add
        0x58 => 0x11c,                                     // Keypad Enter
        0x59..=0x5b => usage - 0x0a,                       // Keypad 1–3
        0x5c..=0x5e => usage - 0x11,                       // Keypad 4–6
        0x5f..=0x61 => usage - 0x18,                       // Keypad 7–9
        0x62 => 0x52,                                      // Keypad 0
        0x63 => 0x53,                                      // Keypad decimal
        0x64 => 0x56,                                      // ISO backslash
        0x65 => 0x15d,                                     // Application menu
        0x68..=0x72 => usage - 0x04,                       // F13–F23
        0x73 => 0x76,                                      // F24
        0xe0 => 0x1d,                                      // Left Control
        0xe1 => 0x2a,                                      // Left Shift
        0xe2 => 0x38,                                      // Left Alt
        0xe3 => 0x15b,                                     // Left GUI
        0xe4 => 0x11d,                                     // Right Control
        0xe5 => 0x36,                                      // Right Shift
        0xe6 => 0x138,                                     // Right Alt
        0xe7 => 0x15c,                                     // Right GUI
        _ => return None,
    })
}

/// Sends a keyboard/keypad HID usage (page 0x07). No shared key state is kept.
pub fn key(usage: u16, down: bool) -> Result<()> {
    send(&[key_event(usage, down)?])
}

/// Upper bound on INPUT structs passed to a single `SendInput` call; longer
/// text is split so one huge batch cannot stall the input queue.
const MAX_INPUTS_PER_SEND: usize = 64;

/// Types `text` directly with `KEYEVENTF_UNICODE`, bypassing keyboard layout
/// and IME remapping. Every UTF-16 code unit is injected as its own keydown +
/// keyup pair; surrogate pairs therefore arrive as two consecutive units,
/// exactly what a real keyboard stack produces for non-BMP characters.
pub fn text(text: &str) -> Result<()> {
    if text.is_empty() {
        return Err(Error::new(ErrorKind::InvalidInput, "empty text"));
    }
    let events = unicode_events(text);
    for chunk in events.chunks(MAX_INPUTS_PER_SEND) {
        send(chunk)?;
    }
    Ok(())
}

fn unicode_events(text: &str) -> Vec<INPUT> {
    let mut events = Vec::with_capacity(text.len().saturating_mul(2));
    for unit in text.encode_utf16() {
        events.push(unicode_event(unit, false));
        events.push(unicode_event(unit, true));
    }
    events
}

fn unicode_event(unit: u16, up: bool) -> INPUT {
    let mut flags = KEYEVENTF_UNICODE;
    if up {
        flags |= KEYEVENTF_KEYUP;
    }
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: VIRTUAL_KEY(0),
                wScan: unit,
                dwFlags: flags,
                ..Default::default()
            },
        },
    }
}

fn key_event(usage: u16, down: bool) -> Result<INPUT> {
    let mut flags = if down {
        KEYBD_EVENT_FLAGS(0)
    } else {
        KEYEVENTF_KEYUP
    };
    let (vk, scan) = if usage == 0x48 {
        (VK_PAUSE, 0)
    } else {
        let code = scan_code(usage).ok_or_else(|| {
            Error::new(
                ErrorKind::InvalidInput,
                format!("unsupported keyboard HID usage 0x{usage:02x}"),
            )
        })?;
        flags |= KEYEVENTF_SCANCODE;
        if code & 0x100 != 0 {
            flags |= KEYEVENTF_EXTENDEDKEY;
        }
        (VIRTUAL_KEY(0), code & 0xff)
    };
    Ok(INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT {
                wVk: vk,
                wScan: scan,
                dwFlags: flags,
                ..Default::default()
            },
        },
    })
}

/// Moves to normalized coordinates across the entire Windows virtual desktop.
/// A caller with monitor-relative coordinates must translate them first.
pub fn mouse_move(x: f64, y: f64) -> Result<()> {
    send(&[mouse_event(
        normalize(x)?,
        normalize(y)?,
        0,
        MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
    )])
}

fn normalize(value: f64) -> Result<i32> {
    if !value.is_finite() {
        return Err(Error::new(
            ErrorKind::InvalidInput,
            "non-finite mouse coordinate",
        ));
    }
    Ok((value.clamp(0.0, 1.0) * 65535.0).round() as i32)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MouseButton {
    Left,
    Right,
    Middle,
    Back,
    Forward,
}

pub fn mouse_button(button: MouseButton, down: bool) -> Result<()> {
    let (flags, data) = match (button, down) {
        (MouseButton::Left, true) => (MOUSEEVENTF_LEFTDOWN, 0),
        (MouseButton::Left, false) => (MOUSEEVENTF_LEFTUP, 0),
        (MouseButton::Right, true) => (MOUSEEVENTF_RIGHTDOWN, 0),
        (MouseButton::Right, false) => (MOUSEEVENTF_RIGHTUP, 0),
        (MouseButton::Middle, true) => (MOUSEEVENTF_MIDDLEDOWN, 0),
        (MouseButton::Middle, false) => (MOUSEEVENTF_MIDDLEUP, 0),
        (MouseButton::Back, true) => (MOUSEEVENTF_XDOWN, 1),
        (MouseButton::Back, false) => (MOUSEEVENTF_XUP, 1),
        (MouseButton::Forward, true) => (MOUSEEVENTF_XDOWN, 2),
        (MouseButton::Forward, false) => (MOUSEEVENTF_XUP, 2),
    };
    send(&[mouse_event(0, 0, data, flags)])
}

/// Scrolls in detents. Positive dx scrolls right and positive dy scrolls up.
pub fn wheel(dx: i32, dy: i32) -> Result<()> {
    const WHEEL_DELTA: i32 = 120;
    let delta = |steps: i32| {
        steps
            .checked_mul(WHEEL_DELTA)
            .map(|value| value as u32)
            .ok_or_else(|| Error::new(ErrorKind::InvalidInput, "wheel delta overflows i32"))
    };
    let horizontal = mouse_event(0, 0, delta(dx)?, MOUSEEVENTF_HWHEEL);
    let vertical = mouse_event(0, 0, delta(dy)?, MOUSEEVENTF_WHEEL);
    match (dx, dy) {
        (0, 0) => Ok(()),
        (_, 0) => send(&[horizontal]),
        (0, _) => send(&[vertical]),
        _ => send(&[horizontal, vertical]),
    }
}

fn mouse_event(dx: i32, dy: i32, mouse_data: u32, flags: MOUSE_EVENT_FLAGS) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dx,
                dy,
                mouseData: mouse_data,
                dwFlags: flags,
                ..Default::default()
            },
        },
    }
}

fn send(events: &[INPUT]) -> Result<()> {
    // GetLastError is thread-local; SendInput inserts each batch serially.
    unsafe { SetLastError(WIN32_ERROR(0)) };
    let sent = unsafe { SendInput(events, size_of::<INPUT>() as i32) };
    if sent as usize == events.len() {
        return Ok(());
    }
    let code = unsafe { GetLastError() }.0;
    let detail = if code == 0 {
        "check the active input desktop and target integrity level (UIPI)".to_owned()
    } else {
        Error::from_raw_os_error(code as i32).to_string()
    };
    Err(Error::other(format!(
        "SendInput inserted {sent}/{} events: {detail}",
        events.len()
    )))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn maps_physical_keys_and_flags_without_injecting() {
        assert_eq!(scan_code(0x04), Some(0x1e));
        assert_eq!(scan_code(0x27), Some(0x0b));
        assert_eq!(scan_code(0x4f), Some(0x14d));
        assert_eq!(scan_code(0x72), Some(0x6e));
        assert_eq!(scan_code(0x73), Some(0x76));
        let event = key_event(0xe4, false).unwrap();
        let key = unsafe { event.Anonymous.ki };
        assert_eq!(key.wScan, 0x1d);
        assert_eq!(
            key.dwFlags,
            KEYEVENTF_SCANCODE | KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP
        );
        assert!(key_event(0xffff, true).is_err());
    }

    #[test]
    fn absolute_coordinates_include_both_endpoints() {
        assert_eq!(normalize(0.0).unwrap(), 0);
        assert_eq!(normalize(0.5).unwrap(), 32768);
        assert_eq!(normalize(1.0).unwrap(), 65535);
        assert!(normalize(f64::NAN).is_err());
    }

    #[test]
    fn unicode_text_events_cover_surrogate_pairs() {
        let events = unicode_events("a🎉");
        // 'a' = 1 UTF-16 unit, '🎉' = 2 units (D83C DF89); each unit gets down+up.
        assert_eq!(events.len(), 6);
        let scans: Vec<u16> = events
            .iter()
            .map(|event| unsafe { event.Anonymous.ki }.wScan)
            .collect();
        assert_eq!(scans, [0x61, 0x61, 0xd83c, 0xd83c, 0xdf89, 0xdf89]);
        for (index, event) in events.iter().enumerate() {
            let key = unsafe { event.Anonymous.ki };
            assert!(key.dwFlags.contains(KEYEVENTF_UNICODE));
            assert_eq!(key.dwFlags.contains(KEYEVENTF_KEYUP), index % 2 == 1);
            assert_eq!(key.wVk, VIRTUAL_KEY(0));
        }
        assert!(text("").is_err());
        assert_eq!(unicode_events("你好").len(), 4);
    }
}
