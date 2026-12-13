import 'package:flutter/services.dart';

/// Maps Flutter's logical keys onto the HID usage codes the host injects.
///
/// The Qt client sends `emitHidKey(quint16)` from its own translation table, so
/// the values here must match the HID Keyboard/Keypad page (0x07) exactly.
abstract final class Hid {
  static const int modifierLeftControl = 0xE0;
  static const int modifierLeftShift = 0xE1;
  static const int modifierLeftAlt = 0xE2;
  static const int modifierLeftMeta = 0xE3;
  static const int modifierRightControl = 0xE4;
  static const int modifierRightShift = 0xE5;
  static const int modifierRightAlt = 0xE6;
  static const int modifierRightMeta = 0xE7;

  static final Map<int, int> _byKeyId = <int, int>{
    // Letters.
    LogicalKeyboardKey.keyA.keyId: 0x04,
    LogicalKeyboardKey.keyB.keyId: 0x05,
    LogicalKeyboardKey.keyC.keyId: 0x06,
    LogicalKeyboardKey.keyD.keyId: 0x07,
    LogicalKeyboardKey.keyE.keyId: 0x08,
    LogicalKeyboardKey.keyF.keyId: 0x09,
    LogicalKeyboardKey.keyG.keyId: 0x0A,
    LogicalKeyboardKey.keyH.keyId: 0x0B,
    LogicalKeyboardKey.keyI.keyId: 0x0C,
    LogicalKeyboardKey.keyJ.keyId: 0x0D,
    LogicalKeyboardKey.keyK.keyId: 0x0E,
    LogicalKeyboardKey.keyL.keyId: 0x0F,
    LogicalKeyboardKey.keyM.keyId: 0x10,
    LogicalKeyboardKey.keyN.keyId: 0x11,
    LogicalKeyboardKey.keyO.keyId: 0x12,
    LogicalKeyboardKey.keyP.keyId: 0x13,
    LogicalKeyboardKey.keyQ.keyId: 0x14,
    LogicalKeyboardKey.keyR.keyId: 0x15,
    LogicalKeyboardKey.keyS.keyId: 0x16,
    LogicalKeyboardKey.keyT.keyId: 0x17,
    LogicalKeyboardKey.keyU.keyId: 0x18,
    LogicalKeyboardKey.keyV.keyId: 0x19,
    LogicalKeyboardKey.keyW.keyId: 0x1A,
    LogicalKeyboardKey.keyX.keyId: 0x1B,
    LogicalKeyboardKey.keyY.keyId: 0x1C,
    LogicalKeyboardKey.keyZ.keyId: 0x1D,
    // Digits along the number row.
    LogicalKeyboardKey.digit1.keyId: 0x1E,
    LogicalKeyboardKey.digit2.keyId: 0x1F,
    LogicalKeyboardKey.digit3.keyId: 0x20,
    LogicalKeyboardKey.digit4.keyId: 0x21,
    LogicalKeyboardKey.digit5.keyId: 0x22,
    LogicalKeyboardKey.digit6.keyId: 0x23,
    LogicalKeyboardKey.digit7.keyId: 0x24,
    LogicalKeyboardKey.digit8.keyId: 0x25,
    LogicalKeyboardKey.digit9.keyId: 0x26,
    LogicalKeyboardKey.digit0.keyId: 0x27,
    // Control and punctuation.
    LogicalKeyboardKey.enter.keyId: 0x28,
    LogicalKeyboardKey.numpadEnter.keyId: 0x58,
    LogicalKeyboardKey.escape.keyId: 0x29,
    LogicalKeyboardKey.backspace.keyId: 0x2A,
    LogicalKeyboardKey.tab.keyId: 0x2B,
    LogicalKeyboardKey.space.keyId: 0x2C,
    LogicalKeyboardKey.minus.keyId: 0x2D,
    LogicalKeyboardKey.equal.keyId: 0x2E,
    LogicalKeyboardKey.bracketLeft.keyId: 0x2F,
    LogicalKeyboardKey.bracketRight.keyId: 0x30,
    LogicalKeyboardKey.backslash.keyId: 0x31,
    LogicalKeyboardKey.semicolon.keyId: 0x33,
    LogicalKeyboardKey.quote.keyId: 0x34,
    LogicalKeyboardKey.backquote.keyId: 0x35,
    LogicalKeyboardKey.comma.keyId: 0x36,
    LogicalKeyboardKey.period.keyId: 0x37,
    LogicalKeyboardKey.slash.keyId: 0x38,
    LogicalKeyboardKey.capsLock.keyId: 0x39,
    // Function row.
    LogicalKeyboardKey.f1.keyId: 0x3A,
    LogicalKeyboardKey.f2.keyId: 0x3B,
    LogicalKeyboardKey.f3.keyId: 0x3C,
    LogicalKeyboardKey.f4.keyId: 0x3D,
    LogicalKeyboardKey.f5.keyId: 0x3E,
    LogicalKeyboardKey.f6.keyId: 0x3F,
    LogicalKeyboardKey.f7.keyId: 0x40,
    LogicalKeyboardKey.f8.keyId: 0x41,
    LogicalKeyboardKey.f9.keyId: 0x42,
    LogicalKeyboardKey.f10.keyId: 0x43,
    LogicalKeyboardKey.f11.keyId: 0x44,
    LogicalKeyboardKey.f12.keyId: 0x45,
    // Navigation cluster.
    LogicalKeyboardKey.printScreen.keyId: 0x46,
    LogicalKeyboardKey.scrollLock.keyId: 0x47,
    LogicalKeyboardKey.pause.keyId: 0x48,
    LogicalKeyboardKey.insert.keyId: 0x49,
    LogicalKeyboardKey.home.keyId: 0x4A,
    LogicalKeyboardKey.pageUp.keyId: 0x4B,
    LogicalKeyboardKey.delete.keyId: 0x4C,
    LogicalKeyboardKey.end.keyId: 0x4D,
    LogicalKeyboardKey.pageDown.keyId: 0x4E,
    LogicalKeyboardKey.arrowRight.keyId: 0x4F,
    LogicalKeyboardKey.arrowLeft.keyId: 0x50,
    LogicalKeyboardKey.arrowDown.keyId: 0x51,
    LogicalKeyboardKey.arrowUp.keyId: 0x52,
    LogicalKeyboardKey.numLock.keyId: 0x53,
    // Keypad.
    LogicalKeyboardKey.numpadDivide.keyId: 0x54,
    LogicalKeyboardKey.numpadMultiply.keyId: 0x55,
    LogicalKeyboardKey.numpadSubtract.keyId: 0x56,
    LogicalKeyboardKey.numpadAdd.keyId: 0x57,
    LogicalKeyboardKey.numpad1.keyId: 0x59,
    LogicalKeyboardKey.numpad2.keyId: 0x5A,
    LogicalKeyboardKey.numpad3.keyId: 0x5B,
    LogicalKeyboardKey.numpad4.keyId: 0x5C,
    LogicalKeyboardKey.numpad5.keyId: 0x5D,
    LogicalKeyboardKey.numpad6.keyId: 0x5E,
    LogicalKeyboardKey.numpad7.keyId: 0x5F,
    LogicalKeyboardKey.numpad8.keyId: 0x60,
    LogicalKeyboardKey.numpad9.keyId: 0x61,
    LogicalKeyboardKey.numpad0.keyId: 0x62,
    LogicalKeyboardKey.numpadDecimal.keyId: 0x63,
    // Modifiers.
    LogicalKeyboardKey.controlLeft.keyId: modifierLeftControl,
    LogicalKeyboardKey.shiftLeft.keyId: modifierLeftShift,
    LogicalKeyboardKey.altLeft.keyId: modifierLeftAlt,
    LogicalKeyboardKey.metaLeft.keyId: modifierLeftMeta,
    LogicalKeyboardKey.controlRight.keyId: modifierRightControl,
    LogicalKeyboardKey.shiftRight.keyId: modifierRightShift,
    LogicalKeyboardKey.altRight.keyId: modifierRightAlt,
    LogicalKeyboardKey.metaRight.keyId: modifierRightMeta,
    LogicalKeyboardKey.contextMenu.keyId: 0x65,
  };

  /// HID usage for [key], or 0 when the host has no mapping for it.
  static int forKey(LogicalKeyboardKey key) => _byKeyId[key.keyId] ?? 0;
}
