use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, mpsc};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, ensure};
use core_graphics::display::CGDisplay;
use core_graphics::event::{
    CGEvent, CGEventFlags, CGEventTapLocation, CGEventType, CGMouseButton, EventField, KeyCode,
    ScrollEventUnit,
};
use core_graphics::event_source::{CGEventSource, CGEventSourceStateID};
use core_graphics::geometry::{CGPoint, CGRect};
use screencapturekit::cm::{CMSampleBufferExt, CMSampleBufferSCExt, CMTime, SCFrameStatus};
use screencapturekit::cv::CVPixelBufferLockFlags;
use screencapturekit::prelude::*;

use super::{
    Access, Desktop, FRAME_TIMEOUT, Pixels, Source, input_denied, invalid_input, valid_pixels,
};
use crate::input::Event;
use crate::media::Queue;

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGPreflightScreenCaptureAccess() -> bool;
    fn CGRequestScreenCaptureAccess() -> bool;
    fn CGPreflightPostEventAccess() -> bool;
    fn CGRequestPostEventAccess() -> bool;
}

pub(super) fn screen_allowed() -> bool {
    // SAFETY: CoreGraphics permission queries have no pointer arguments.
    unsafe { CGPreflightScreenCaptureAccess() }
}

pub(super) fn post_allowed() -> bool {
    unsafe { CGPreflightPostEventAccess() }
}

pub(crate) struct Capture {
    display: u32,
    bounds: CGRect,
}

pub(crate) struct Input {
    display: u32,
    bounds: CGRect,
    authorized: bool,
    modifiers: [bool; 8],
    buttons: [bool; 5],
    pointer: Option<CGPoint>,
}

pub(super) fn open(control: bool) -> Result<Desktop> {
    if !screen_allowed() {
        unsafe { CGRequestScreenCaptureAccess() };
    }
    ensure!(
        screen_allowed(),
        "Enable Screen Recording for NyaDesk's host in macOS Privacy & Security"
    );
    let display = CGDisplay::main();
    let bounds = display.bounds();
    ensure!(
        display.is_active() && bounds.size.width > 1.0 && bounds.size.height > 1.0,
        "macOS has no active desktop display"
    );
    if control && !post_allowed() {
        unsafe { CGRequestPostEventAccess() };
    }
    Ok(Desktop::new(
        Source::Mac(Capture {
            display: display.id,
            bounds,
        }),
        Access::Mac(Input {
            display: display.id,
            bounds,
            authorized: control && post_allowed(),
            modifiers: [false; 8],
            buttons: [false; 5],
            pointer: None,
        }),
    ))
}

impl Capture {
    pub(super) fn run(
        self,
        queue: &Queue,
        push: &mut impl FnMut(Pixels) -> Result<()>,
    ) -> Result<()> {
        let content = SCShareableContent::get().context("list macOS shareable displays")?;
        let display = content
            .displays()
            .into_iter()
            .find(|display| display.display_id() == self.display)
            .context("macOS display disconnected")?;
        let width = display.width();
        let height = display.height();
        ensure!(
            valid_pixels(width as usize, height as usize),
            "unsupported macOS display size"
        );
        let filter = SCContentFilter::create()
            .with_display(&display)
            .with_excluding_windows(&[])
            .build()?;
        let output = SCStreamConfiguration::new()
            .with_width(width)
            .with_height(height)
            .with_pixel_format(PixelFormat::BGRA)
            .with_shows_cursor(true)
            .with_queue_depth(3)
            .with_minimum_frame_interval(&CMTime::new(1, 30));
        let stopped = Arc::new(AtomicBool::new(false));
        let did_stop = stopped.clone();
        let mut stream = SCStream::new_with_delegate(
            &filter,
            &output,
            ErrorHandler::new(move |error| {
                tracing::warn!(%error, "macOS screen sharing stopped");
                did_stop.store(true, Ordering::Release);
            }),
        )?;
        let (send, recv) = mpsc::sync_channel(1);
        stream.add_output_handler(
            move |sample: CMSampleBuffer, kind| {
                if !matches!(kind, SCStreamOutputType::Screen)
                    || sample.frame_status() != Some(SCFrameStatus::Complete)
                {
                    return;
                }
                let Some(buffer) = sample.pixel_buffer() else {
                    return;
                };
                let Ok(data) = buffer.lock(CVPixelBufferLockFlags::READ_ONLY) else {
                    return;
                };
                let (w, h, stride) = (data.width(), data.height(), data.bytes_per_row());
                if !valid_pixels(w, h) || stride < w * 4 || stride > w * 4 + 4096 {
                    return;
                }
                // SAFETY: the non-planar BGRA pixel buffer is held by the read lock.
                if let Some(bytes) =
                    unsafe { data.as_slice() }.and_then(|data| data.get(..stride * h))
                {
                    let _ = send.try_send(Pixels {
                        width: w as u32,
                        height: h as u32,
                        stride,
                        bgra: bytes.to_vec(),
                    });
                }
            },
            SCStreamOutputType::Screen,
        )?;
        stream
            .start_capture()
            .context("start macOS screen sharing")?;
        let started = Instant::now();
        let mut received = false;
        let result = (|| {
            while !queue.is_closed() {
                ensure!(
                    !stopped.load(Ordering::Acquire) && sharing_active(self.display, self.bounds),
                    "macOS screen sharing ended or the display changed"
                );
                if let Ok(pixels) = recv.recv_timeout(Duration::from_millis(200)) {
                    push(pixels)?;
                    received = true;
                }
                ensure!(
                    received || started.elapsed() < FRAME_TIMEOUT,
                    "macOS screen sharing did not produce a frame"
                );
            }
            Ok(())
        })();
        let _ = stream.stop_capture();
        result
    }
}

fn sharing_active(id: u32, bounds: CGRect) -> bool {
    let display = CGDisplay::new(id);
    let current = display.bounds();
    display.is_active()
        && screen_allowed()
        && (
            current.origin.x,
            current.origin.y,
            current.size.width,
            current.size.height,
        ) == (
            bounds.origin.x,
            bounds.origin.y,
            bounds.size.width,
            bounds.size.height,
        )
}

impl Input {
    pub(super) fn sharing_active(&self) -> bool {
        sharing_active(self.display, self.bounds)
    }

    pub(super) fn control_allowed(&self) -> bool {
        self.authorized && post_allowed()
    }

    pub(super) fn inject(&mut self, event: Event) -> io::Result<()> {
        if !self.control_allowed() {
            return Err(input_denied());
        }
        let source = || {
            CGEventSource::new(CGEventSourceStateID::Private)
                .map_err(|_| io::Error::other("create CoreGraphics input source"))
        };
        let error = |_| io::Error::other("create CoreGraphics event");
        let event = match event {
            Event::Key { code, down } => {
                let key =
                    key_code(code).ok_or_else(|| invalid_input("unsupported macOS HID usage"))?;
                let event = CGEvent::new_keyboard_event(source()?, key, down).map_err(error)?;
                if let Some(modifier) = code.checked_sub(0xe0).filter(|index| *index < 8) {
                    self.modifiers[usize::from(modifier)] = down;
                    event.set_type(CGEventType::FlagsChanged);
                }
                event
            }
            Event::MouseMove { x, y, screen: 0 } => {
                let bounds = CGDisplay::new(self.display).bounds();
                if (
                    bounds.origin.x,
                    bounds.origin.y,
                    bounds.size.width,
                    bounds.size.height,
                ) != (
                    self.bounds.origin.x,
                    self.bounds.origin.y,
                    self.bounds.size.width,
                    self.bounds.size.height,
                ) {
                    return Err(io::Error::other("macOS display geometry changed"));
                }
                let point = CGPoint::new(
                    bounds.origin.x + x * (bounds.size.width - 1.0),
                    bounds.origin.y + y * (bounds.size.height - 1.0),
                );
                let drag = self.buttons.iter().position(|held| *held);
                let (kind, button) = match drag {
                    Some(0) => (CGEventType::LeftMouseDragged, CGMouseButton::Left),
                    Some(1) => (CGEventType::RightMouseDragged, CGMouseButton::Right),
                    Some(_) => (CGEventType::OtherMouseDragged, CGMouseButton::Center),
                    None => (CGEventType::MouseMoved, CGMouseButton::Left),
                };
                let event =
                    CGEvent::new_mouse_event(source()?, kind, point, button).map_err(error)?;
                if let Some(index) = drag {
                    event.set_integer_value_field(
                        EventField::MOUSE_EVENT_BUTTON_NUMBER,
                        index as i64,
                    );
                }
                self.pointer = Some(point);
                event
            }
            Event::MouseButton { button, down } => {
                let index = usize::from(button.saturating_sub(1));
                let (kind, mouse_button) = match (button, down) {
                    (1, true) => (CGEventType::LeftMouseDown, CGMouseButton::Left),
                    (1, false) => (CGEventType::LeftMouseUp, CGMouseButton::Left),
                    (2, true) => (CGEventType::RightMouseDown, CGMouseButton::Right),
                    (2, false) => (CGEventType::RightMouseUp, CGMouseButton::Right),
                    (3..=5, true) => (CGEventType::OtherMouseDown, CGMouseButton::Center),
                    (3..=5, false) => (CGEventType::OtherMouseUp, CGMouseButton::Center),
                    _ => return Err(invalid_input("unsupported macOS mouse button")),
                };
                let point = match self.pointer {
                    Some(point) => point,
                    None => CGEvent::new(source()?).map_err(error)?.location(),
                };
                if !self.in_bounds(point) {
                    return Err(invalid_input("cursor is outside the shared macOS display"));
                }
                let event = CGEvent::new_mouse_event(source()?, kind, point, mouse_button)
                    .map_err(error)?;
                event.set_integer_value_field(EventField::MOUSE_EVENT_BUTTON_NUMBER, index as i64);
                event.set_integer_value_field(EventField::MOUSE_EVENT_CLICK_STATE, 1);
                self.buttons[index] = down;
                self.pointer = Some(point);
                event
            }
            Event::Wheel { dx, dy } => {
                let point = CGEvent::new(source()?).map_err(error)?.location();
                if !self.in_bounds(point) {
                    return Err(invalid_input("cursor is outside the shared macOS display"));
                }
                CGEvent::new_scroll_event(
                    source()?,
                    ScrollEventUnit::LINE,
                    2,
                    dy.clamp(-120.0, 120.0) as i32,
                    dx.clamp(-120.0, 120.0) as i32,
                    0,
                )
                .map_err(error)?
            }
            _ => return Err(invalid_input("input is outside the shared macOS display")),
        };
        let mut flags = CGEventFlags::empty();
        for (index, flag) in [
            CGEventFlags::CGEventFlagControl,
            CGEventFlags::CGEventFlagShift,
            CGEventFlags::CGEventFlagAlternate,
            CGEventFlags::CGEventFlagCommand,
        ]
        .into_iter()
        .enumerate()
        {
            flags.set(flag, self.modifiers[index] || self.modifiers[index + 4]);
        }
        event.set_flags(flags);
        event.post(CGEventTapLocation::HID);
        Ok(())
    }

    fn in_bounds(&self, point: CGPoint) -> bool {
        point.x >= self.bounds.origin.x
            && point.x < self.bounds.origin.x + self.bounds.size.width
            && point.y >= self.bounds.origin.y
            && point.y < self.bounds.origin.y + self.bounds.size.height
    }
}

fn key_code(usage: u16) -> Option<u16> {
    const LETTERS: [u16; 26] = [
        KeyCode::ANSI_A,
        KeyCode::ANSI_B,
        KeyCode::ANSI_C,
        KeyCode::ANSI_D,
        KeyCode::ANSI_E,
        KeyCode::ANSI_F,
        KeyCode::ANSI_G,
        KeyCode::ANSI_H,
        KeyCode::ANSI_I,
        KeyCode::ANSI_J,
        KeyCode::ANSI_K,
        KeyCode::ANSI_L,
        KeyCode::ANSI_M,
        KeyCode::ANSI_N,
        KeyCode::ANSI_O,
        KeyCode::ANSI_P,
        KeyCode::ANSI_Q,
        KeyCode::ANSI_R,
        KeyCode::ANSI_S,
        KeyCode::ANSI_T,
        KeyCode::ANSI_U,
        KeyCode::ANSI_V,
        KeyCode::ANSI_W,
        KeyCode::ANSI_X,
        KeyCode::ANSI_Y,
        KeyCode::ANSI_Z,
    ];
    const NUMBERS: [u16; 10] = [
        KeyCode::ANSI_1,
        KeyCode::ANSI_2,
        KeyCode::ANSI_3,
        KeyCode::ANSI_4,
        KeyCode::ANSI_5,
        KeyCode::ANSI_6,
        KeyCode::ANSI_7,
        KeyCode::ANSI_8,
        KeyCode::ANSI_9,
        KeyCode::ANSI_0,
    ];
    const FUNCTION: [u16; 12] = [
        KeyCode::F1,
        KeyCode::F2,
        KeyCode::F3,
        KeyCode::F4,
        KeyCode::F5,
        KeyCode::F6,
        KeyCode::F7,
        KeyCode::F8,
        KeyCode::F9,
        KeyCode::F10,
        KeyCode::F11,
        KeyCode::F12,
    ];
    const MODIFIERS: [u16; 8] = [
        KeyCode::CONTROL,
        KeyCode::SHIFT,
        KeyCode::OPTION,
        KeyCode::COMMAND,
        KeyCode::RIGHT_CONTROL,
        KeyCode::RIGHT_SHIFT,
        KeyCode::RIGHT_OPTION,
        KeyCode::RIGHT_COMMAND,
    ];
    Some(match usage {
        0x04..=0x1d => LETTERS[(usage - 0x04) as usize],
        0x1e..=0x27 => NUMBERS[(usage - 0x1e) as usize],
        0x28 => KeyCode::RETURN,
        0x29 => KeyCode::ESCAPE,
        0x2a => KeyCode::DELETE,
        0x2b => KeyCode::TAB,
        0x2c => KeyCode::SPACE,
        0x2d => KeyCode::ANSI_MINUS,
        0x2e => KeyCode::ANSI_EQUAL,
        0x2f => KeyCode::ANSI_LEFT_BRACKET,
        0x30 => KeyCode::ANSI_RIGHT_BRACKET,
        0x31 | 0x32 => KeyCode::ANSI_BACKSLASH,
        0x33 => KeyCode::ANSI_SEMICOLON,
        0x34 => KeyCode::ANSI_QUOTE,
        0x35 => KeyCode::ANSI_GRAVE,
        0x36 => KeyCode::ANSI_COMMA,
        0x37 => KeyCode::ANSI_PERIOD,
        0x38 => KeyCode::ANSI_SLASH,
        0x39 => KeyCode::CAPS_LOCK,
        0x3a..=0x45 => FUNCTION[(usage - 0x3a) as usize],
        0x4a => KeyCode::HOME,
        0x4b => KeyCode::PAGE_UP,
        0x4c => KeyCode::FORWARD_DELETE,
        0x4d => KeyCode::END,
        0x4e => KeyCode::PAGE_DOWN,
        0x4f => KeyCode::RIGHT_ARROW,
        0x50 => KeyCode::LEFT_ARROW,
        0x51 => KeyCode::DOWN_ARROW,
        0x52 => KeyCode::UP_ARROW,
        0x53 => KeyCode::ANSI_KEYPAD_CLEAR,
        0x54 => KeyCode::ANSI_KEYPAD_DIVIDE,
        0x55 => KeyCode::ANSI_KEYPAD_MULTIPLY,
        0x56 => KeyCode::ANSI_KEYPAD_MINUS,
        0x57 => KeyCode::ANSI_KEYPAD_PLUS,
        0x58 => KeyCode::ANSI_KEYPAD_ENTER,
        0x59..=0x61 => [
            KeyCode::ANSI_KEYPAD_1,
            KeyCode::ANSI_KEYPAD_2,
            KeyCode::ANSI_KEYPAD_3,
            KeyCode::ANSI_KEYPAD_4,
            KeyCode::ANSI_KEYPAD_5,
            KeyCode::ANSI_KEYPAD_6,
            KeyCode::ANSI_KEYPAD_7,
            KeyCode::ANSI_KEYPAD_8,
            KeyCode::ANSI_KEYPAD_9,
        ][(usage - 0x59) as usize],
        0x62 => KeyCode::ANSI_KEYPAD_0,
        0x63 => KeyCode::ANSI_KEYPAD_DECIMAL,
        0x64 => KeyCode::ISO_SECTION,
        0x68..=0x6f => [
            KeyCode::F13,
            KeyCode::F14,
            KeyCode::F15,
            KeyCode::F16,
            KeyCode::F17,
            KeyCode::F18,
            KeyCode::F19,
            KeyCode::F20,
        ][(usage - 0x68) as usize],
        0xe0..=0xe7 => MODIFIERS[(usage - 0xe0) as usize],
        _ => return None,
    })
}
