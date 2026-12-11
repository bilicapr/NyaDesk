#include "remoteview.h"

#include <QCursor>
#include <QEvent>
#include <QFocusEvent>
#include <QInputMethodEvent>
#include <QKeyEvent>
#include <QMetaObject>
#include <QMouseEvent>
#include <QWheelEvent>

#ifdef Q_OS_WIN
#include <windows.h>
#endif

namespace {

// Mouse-move throttle: 2ms => 500Hz sampling. High-rate mice are coalesced to
// one packet per 2ms window instead of a packet per event.
constexpr int kMouseMoveIntervalMs = 2;

// Qt::Key -> USB HID Usage Code (Keyboard/Keypad, 0x07 page).
quint16 qtKeyToHid(int key, Qt::KeyboardModifiers) {
    if (key >= Qt::Key_A && key <= Qt::Key_Z)
        return static_cast<quint16>(0x04 + (key - Qt::Key_A));
    if (key >= Qt::Key_1 && key <= Qt::Key_9)
        return static_cast<quint16>(0x1E + (key - Qt::Key_1));
    if (key == Qt::Key_0) return 0x27;
    if (key >= Qt::Key_F1 && key <= Qt::Key_F12)
        return static_cast<quint16>(0x3A + (key - Qt::Key_F1));

    switch (key) {
    case Qt::Key_Return:
    case Qt::Key_Enter: return 0x28;
    case Qt::Key_Escape: return 0x29;
    case Qt::Key_Backspace: return 0x2A;
    case Qt::Key_Tab:
    case Qt::Key_Backtab: return 0x2B;
    case Qt::Key_Space: return 0x2C;
    case Qt::Key_Minus: return 0x2D;
    case Qt::Key_Equal: return 0x2E;
    case Qt::Key_BracketLeft: return 0x2F;
    case Qt::Key_BracketRight: return 0x30;
    case Qt::Key_Backslash: return 0x31;
    case Qt::Key_Semicolon: return 0x33;
    case Qt::Key_Apostrophe: return 0x34;
    case Qt::Key_QuoteLeft: return 0x35;
    case Qt::Key_Comma: return 0x36;
    case Qt::Key_Period: return 0x37;
    case Qt::Key_Slash: return 0x38;
    case Qt::Key_CapsLock: return 0x39;
    case Qt::Key_Print: return 0x46;
    case Qt::Key_ScrollLock: return 0x47;
    case Qt::Key_Pause: return 0x48;
    case Qt::Key_Insert: return 0x49;
    case Qt::Key_Home: return 0x4A;
    case Qt::Key_PageUp: return 0x4B;
    case Qt::Key_Delete: return 0x4C;
    case Qt::Key_End: return 0x4D;
    case Qt::Key_PageDown: return 0x4E;
    case Qt::Key_Right: return 0x4F;
    case Qt::Key_Left: return 0x50;
    case Qt::Key_Down: return 0x51;
    case Qt::Key_Up: return 0x52;
    case Qt::Key_NumLock: return 0x53;
    case Qt::Key_Menu: return 0x65;
    case Qt::Key_Super_L: return 0xE3;
    case Qt::Key_Super_R: return 0xE7;
    default: return 0;
    }
}

// Unified Left/Right modifier mapping using native virtual key / scan code so
// Qt key events and Windows WH_KEYBOARD_LL hook always emit identical HID codes.
quint16 modifierHidFromEvent(const QKeyEvent *event) {
#ifdef Q_OS_WIN
    const quint32 vk = event->nativeVirtualKey();
    const quint32 sc = event->nativeScanCode();
    switch (vk) {
    case VK_LCONTROL: return 0xE0;
    case VK_RCONTROL: return 0xE4;
    case VK_LSHIFT: return 0xE1;
    case VK_RSHIFT: return 0xE5;
    case VK_LMENU: return 0xE2;
    case VK_RMENU: return 0xE6;
    case VK_LWIN: return 0xE3;
    case VK_RWIN: return 0xE7;
    case VK_SHIFT:
        return (MapVirtualKeyW(sc, MAPVK_VSC_TO_VK_EX) == VK_RSHIFT) ? 0xE5 : 0xE1;
    case VK_CONTROL:
        return (sc & 0x100) ? 0xE4 : 0xE0;
    case VK_MENU:
        return (sc & 0x100) ? 0xE6 : 0xE2;
    default:
        break;
    }
#endif
    switch (event->key()) {
    case Qt::Key_Control: return 0xE0;
    case Qt::Key_Shift: return 0xE1;
    case Qt::Key_Alt: return 0xE2;
    case Qt::Key_Meta: return 0xE3;
    default: return 0;
    }
}

#ifdef Q_OS_WIN
RemoteView *g_hookView = nullptr;
HHOOK g_keyboardHook = nullptr;

quint16 winVkToHid(DWORD vk, DWORD flags) {
    if (vk >= 'A' && vk <= 'Z')
        return static_cast<quint16>(0x04 + (vk - 'A'));
    if (vk >= '1' && vk <= '9')
        return static_cast<quint16>(0x1E + (vk - '1'));
    if (vk == '0') return 0x27;
    if (vk >= VK_F1 && vk <= VK_F12)
        return static_cast<quint16>(0x3A + (vk - VK_F1));
    if (vk >= VK_F13 && vk <= VK_F24)
        return static_cast<quint16>(0x68 + (vk - VK_F13));
    if (vk >= VK_NUMPAD1 && vk <= VK_NUMPAD9)
        return static_cast<quint16>(0x59 + (vk - VK_NUMPAD1));
    if (vk == VK_NUMPAD0) return 0x62;

    switch (vk) {
    case VK_RETURN: return (flags & LLKHF_EXTENDED) ? 0x58 : 0x28;
    case VK_ESCAPE: return 0x29;
    case VK_BACK: return 0x2A;
    case VK_TAB: return 0x2B;
    case VK_SPACE: return 0x2C;
    case VK_OEM_MINUS: return 0x2D;
    case VK_OEM_PLUS: return 0x2E;
    case VK_OEM_4: return 0x2F;
    case VK_OEM_6: return 0x30;
    case VK_OEM_5: return 0x31;
    case VK_OEM_1: return 0x33;
    case VK_OEM_7: return 0x34;
    case VK_OEM_3: return 0x35;
    case VK_OEM_COMMA: return 0x36;
    case VK_OEM_PERIOD: return 0x37;
    case VK_OEM_2: return 0x38;
    case VK_CAPITAL: return 0x39;
    case VK_SNAPSHOT: return 0x46;
    case VK_SCROLL: return 0x47;
    case VK_PAUSE: return 0x48;
    case VK_INSERT: return 0x49;
    case VK_HOME: return 0x4A;
    case VK_PRIOR: return 0x4B;
    case VK_DELETE: return 0x4C;
    case VK_END: return 0x4D;
    case VK_NEXT: return 0x4E;
    case VK_RIGHT: return 0x4F;
    case VK_LEFT: return 0x50;
    case VK_DOWN: return 0x51;
    case VK_UP: return 0x52;
    case VK_NUMLOCK: return 0x53;
    case VK_DIVIDE: return 0x54;
    case VK_MULTIPLY: return 0x55;
    case VK_SUBTRACT: return 0x56;
    case VK_ADD: return 0x57;
    case VK_DECIMAL: return 0x63;
    case VK_OEM_102: return 0x64;
    case VK_APPS: return 0x65;
    case VK_LCONTROL: return 0xE0;
    case VK_LSHIFT: return 0xE1;
    case VK_LMENU: return 0xE2;
    case VK_LWIN: return 0xE3;
    case VK_RCONTROL: return 0xE4;
    case VK_RSHIFT: return 0xE5;
    case VK_RMENU: return 0xE6;
    case VK_RWIN: return 0xE7;
    default: return 0;
    }
}
#endif

} // namespace

void RemoteView::setControlEnabled(bool enabled) {
    m_controlEnabled = enabled;
    if (!enabled) {
        m_mouseFlushTimer.stop();
        m_hasPendingMousePos = false;
        releaseHeldInput();
        uninstallKeyboardHook();
    } else if (hasFocus() && m_sendSystemKeys) {
        installKeyboardHook();
    }
    applyCursorMode();
}

void RemoteView::setSendSystemKeys(bool enabled) {
    m_sendSystemKeys = enabled;
    if (!enabled) {
        releaseHeldInput();
        uninstallKeyboardHook();
    } else if (hasFocus() && m_controlEnabled) {
        installKeyboardHook();
    }
}

void RemoteView::emitHidKey(quint16 code, bool down) {
    if (code == 0)
        return;
    if (down)
        m_heldKeys.insert(code);
    else
        m_heldKeys.remove(code);
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("key")},
                   {QStringLiteral("code"), int(code)},
                   {QStringLiteral("down"), down}};
    emit inputEvent(ev);
}

void RemoteView::releaseHeldInput() {
    ++m_focusGeneration;
    m_mouseFlushTimer.stop();
    m_hasPendingMousePos = false;
    m_winLeftHeld = false;
    m_winRightHeld = false;
    const QList<quint16> keys = m_heldKeys.values();
    m_heldKeys.clear();
    for (quint16 code : keys) {
        emit inputEvent(QJsonObject{{QStringLiteral("kind"), QStringLiteral("key")},
                                    {QStringLiteral("code"), int(code)},
                                    {QStringLiteral("down"), false}});
    }
    const QList<int> buttons = m_heldMouseButtons.values();
    m_heldMouseButtons.clear();
    for (int button : buttons) {
        emit inputEvent(QJsonObject{{QStringLiteral("kind"), QStringLiteral("mouse_button")},
                                    {QStringLiteral("button"), button},
                                    {QStringLiteral("down"), false}});
    }
}

void RemoteView::installKeyboardHook() {
#ifdef Q_OS_WIN
    if (!m_controlEnabled || !m_sendSystemKeys)
        return;
    g_hookView = this;
    if (!g_keyboardHook) {
        g_keyboardHook = SetWindowsHookExW(
            WH_KEYBOARD_LL,
            reinterpret_cast<HOOKPROC>(&RemoteView::lowLevelKeyboardProc),
            GetModuleHandleW(nullptr),
            0);
    }
#endif
}

void RemoteView::uninstallKeyboardHook() {
#ifdef Q_OS_WIN
    if (g_hookView == this) {
        g_hookView = nullptr;
        if (g_keyboardHook) {
            UnhookWindowsHookEx(g_keyboardHook);
            g_keyboardHook = nullptr;
        }
    }
#endif
}

#ifdef Q_OS_WIN
long long __stdcall RemoteView::lowLevelKeyboardProc(int nCode,
                                                     unsigned long long wParam,
                                                     long long lParam) {
    if (nCode == HC_ACTION && g_hookView && lParam != 0) {
        const auto *kb = reinterpret_cast<const KBDLLHOOKSTRUCT *>(lParam);
        if ((kb->flags & LLKHF_INJECTED) == 0) {
            if (g_hookView->handleLowLevelKey(static_cast<unsigned long>(wParam),
                                              kb->vkCode, kb->scanCode, kb->flags)) {
                return 1;
            }
        }
    }
    return CallNextHookEx(g_keyboardHook, nCode,
                          static_cast<WPARAM>(wParam),
                          static_cast<LPARAM>(lParam));
}

bool RemoteView::handleLowLevelKey(unsigned long msg, unsigned long vkCode,
                                   unsigned long scanCode, unsigned long flags) {
    Q_UNUSED(scanCode);
    if (!m_controlEnabled || !m_sendSystemKeys || !isVisible() || !isActiveWindow() || !hasFocus())
        return false;

    const bool isDown = (msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN);
    const bool isUp = (msg == WM_KEYUP || msg == WM_SYSKEYUP);
    if (!isDown && !isUp)
        return false;

    const bool altDown = (flags & LLKHF_ALTDOWN) != 0 ||
                         (GetAsyncKeyState(VK_MENU) & 0x8000) != 0;
    const bool ctrlDown = (GetAsyncKeyState(VK_CONTROL) & 0x8000) != 0;
    const bool shiftDown = (GetAsyncKeyState(VK_SHIFT) & 0x8000) != 0;

    // Preserve NyaDesk's own local window hotkeys.
    if (ctrlDown && altDown &&
        (vkCode == 'F' || vkCode == VK_RIGHT || vkCode == 'U' || vkCode == 'G')) {
        return false;
    }
    if (altDown && shiftDown && vkCode == 'V') {
        return false;
    }

    auto dispatchAsync = [this](quint16 hid, bool down) {
        // Never perform IPC I/O synchronously inside WH_KEYBOARD_LL: post onto
        // the Qt event queue and return immediately (<5 us) so Windows never
        // stalls system input or silently removes the hook.
        QMetaObject::invokeMethod(
            this, [this, hid, down, generation = m_focusGeneration] {
                if (generation == m_focusGeneration && m_controlEnabled && hasFocus() &&
                    isActiveWindow())
                    emitHidKey(hid, down);
            }, Qt::QueuedConnection);
    };

    if (vkCode == VK_LWIN || vkCode == VK_RWIN) {
        if (vkCode == VK_LWIN)
            m_winLeftHeld = isDown;
        else
            m_winRightHeld = isDown;
        dispatchAsync(vkCode == VK_LWIN ? 0xE3 : 0xE7, isDown);
        return true;
    }

    const bool winHeld = m_winLeftHeld || m_winRightHeld;
    const bool isSystemChord =
        winHeld ||
        (altDown && (vkCode == VK_TAB || vkCode == VK_ESCAPE ||
                     vkCode == VK_F4 || vkCode == VK_SPACE)) ||
        (ctrlDown && vkCode == VK_ESCAPE) ||
        vkCode == VK_SNAPSHOT ||
        vkCode == VK_APPS;

    if (!isSystemChord)
        return false;

    const quint16 hid = winVkToHid(vkCode, flags);
    if (hid == 0)
        return false;

    dispatchAsync(hid, isDown);
    return true;
}
#endif

bool RemoteView::event(QEvent *e) {
    if (m_controlEnabled && (e->type() == QEvent::KeyPress || e->type() == QEvent::KeyRelease)) {
        auto *ke = static_cast<QKeyEvent *>(e);
        if (ke->key() == Qt::Key_Tab || ke->key() == Qt::Key_Backtab) {
            if (e->type() == QEvent::KeyPress)
                keyPressEvent(ke);
            else
                keyReleaseEvent(ke);
            return true;
        }
    }
    if (e->type() == QEvent::WindowDeactivate) {
        releaseHeldInput();
        uninstallKeyboardHook();
    }
    return QOpenGLWidget::event(e);
}

void RemoteView::focusInEvent(QFocusEvent *event) {
    QOpenGLWidget::focusInEvent(event);
    installKeyboardHook();
}

void RemoteView::focusOutEvent(QFocusEvent *event) {
    releaseHeldInput();
    uninstallKeyboardHook();
    QOpenGLWidget::focusOutEvent(event);
}

void RemoteView::setMouseMode(MouseMode mode) {
    m_mouseMode = mode;
    applyCursorMode();
}

void RemoteView::applyCursorMode() {
    if (!m_controlEnabled) {
        setCursor(Qt::ArrowCursor);
        return;
    }
    switch (m_mouseMode) {
    case MouseMode::Remote:
        setCursor(Qt::BlankCursor);
        break;
    case MouseMode::Smart:
    case MouseMode::Local:
        setCursor(Qt::ArrowCursor);
        break;
    }
}

void RemoteView::sendKeyCombo(const QList<quint16> &hidCodes) {
    if (!m_controlEnabled || hidCodes.isEmpty())
        return;
    for (quint16 code : hidCodes) {
        emit inputEvent(QJsonObject{{QStringLiteral("kind"), QStringLiteral("key")},
                                    {QStringLiteral("code"), int(code)},
                                    {QStringLiteral("down"), true}});
    }
    for (int i = hidCodes.size() - 1; i >= 0; --i) {
        emit inputEvent(QJsonObject{{QStringLiteral("kind"), QStringLiteral("key")},
                                    {QStringLiteral("code"), int(hidCodes[i])},
                                    {QStringLiteral("down"), false}});
    }
}

bool RemoteView::sendMouseMove(const QPointF &pos) {
    const QRect r = imageRect();
    if (r.isEmpty() || !r.contains(pos.toPoint()))
        return false;
    const double x = qBound(0.0, (pos.x() - r.x()) / double(r.width()), 1.0);
    const double y = qBound(0.0, (pos.y() - r.y()) / double(r.height()), 1.0);
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("mouse_move")},
                   {QStringLiteral("x"), x},
                   {QStringLiteral("y"), y},
                   {QStringLiteral("screen"), qMax(0, m_lastScreen)}};
    emit inputEvent(ev);
    return true;
}

void RemoteView::flushPendingMouseMove() {
    m_mouseFlushTimer.stop();
    if (!m_hasPendingMousePos)
        return;
    m_hasPendingMousePos = false;
    if (!m_controlEnabled)
        return;
    if (sendMouseMove(m_pendingMousePos))
        m_mouseMoveClock.restart();
}

void RemoteView::sendButton(QMouseEvent *event, bool down) {
    int button = 1;
    switch (event->button()) {
    case Qt::LeftButton: button = 1; break;
    case Qt::RightButton: button = 2; break;
    case Qt::MiddleButton: button = 3; break;
    case Qt::BackButton: button = 4; break;
    case Qt::ForwardButton: button = 5; break;
    default: return;
    }
    if (down)
        m_heldMouseButtons.insert(button);
    else if (!m_heldMouseButtons.remove(button))
        return;
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("mouse_button")},
                   {QStringLiteral("button"), button},
                   {QStringLiteral("down"), down}};
    emit inputEvent(ev);
}

void RemoteView::mouseMoveEvent(QMouseEvent *event) {
    if (m_scaleMode == ScaleMode::ActualSize && m_sourceSize.isValid()) {
        const qreal dpr = qMax<qreal>(1.0, devicePixelRatioF());
        const double logicalW = m_sourceSize.width() / dpr;
        const double logicalH = m_sourceSize.height() / dpr;
        bool panned = false;
        if (logicalW > width()) {
            const double ratio = event->position().x() / double(qMax(1, width()));
            const double maxPan = (logicalW - width()) / 2.0;
            m_panOffset.setX((0.5 - ratio) * 2.0 * maxPan);
            panned = true;
        }
        if (logicalH > height()) {
            const double ratio = event->position().y() / double(qMax(1, height()));
            const double maxPan = (logicalH - height()) / 2.0;
            m_panOffset.setY((0.5 - ratio) * 2.0 * maxPan);
            panned = true;
        }
        // Throttle pan repaints via m_updatePending so 1000Hz mice never flood update().
        if (panned && !m_updatePending.exchange(true, std::memory_order_acq_rel))
            update();
    }
    if (!m_controlEnabled)
        return;
    const QPointF pos = event->position();
    if (!m_mouseMoveClock.isValid() || m_mouseMoveClock.elapsed() >= kMouseMoveIntervalMs) {
        m_mouseFlushTimer.stop();
        m_hasPendingMousePos = false;
        if (sendMouseMove(pos))
            m_mouseMoveClock.restart();
    } else {
        m_pendingMousePos = pos;
        m_hasPendingMousePos = true;
        if (!m_mouseFlushTimer.isActive()) {
            const int remaining =
                qMax(1, int(kMouseMoveIntervalMs - m_mouseMoveClock.elapsed()));
            m_mouseFlushTimer.start(remaining);
        }
    }
}

void RemoteView::mousePressEvent(QMouseEvent *event) {
    setFocus();
    if (!m_controlEnabled)
        return;
    m_mouseFlushTimer.stop();
    m_hasPendingMousePos = false;
    if (sendMouseMove(event->position()))
        m_mouseMoveClock.restart();
    sendButton(event, true);
}

void RemoteView::mouseReleaseEvent(QMouseEvent *event) {
    if (!m_controlEnabled)
        return;
    if (m_hasPendingMousePos) {
        flushPendingMouseMove();
    } else if (sendMouseMove(event->position())) {
        m_mouseMoveClock.restart();
    }
    sendButton(event, false);
}

void RemoteView::wheelEvent(QWheelEvent *event) {
    if (!m_controlEnabled)
        return;
    if (m_hasPendingMousePos)
        flushPendingMouseMove();
    // Preserve high-resolution touchpad/smooth wheel precision via 120-unit accumulator.
    m_wheelAccumX += event->angleDelta().x();
    m_wheelAccumY += event->angleDelta().y();
    const int dx = m_wheelAccumX / 120;
    const int dy = m_wheelAccumY / 120;
    m_wheelAccumX %= 120;
    m_wheelAccumY %= 120;
    if (dx == 0 && dy == 0)
        return;
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("wheel")},
                   {QStringLiteral("dx"), dx},
                   {QStringLiteral("dy"), dy}};
    emit inputEvent(ev);
}

void RemoteView::inputMethodEvent(QInputMethodEvent *event) {
    if (!m_controlEnabled) {
        QOpenGLWidget::inputMethodEvent(event);
        return;
    }
    const QString text = event->commitString();
    if (!text.isEmpty()) {
        QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("key_text")},
                       {QStringLiteral("text"), text}};
        emit inputEvent(ev);
        event->accept();
        return;
    }
    QOpenGLWidget::inputMethodEvent(event);
}

void RemoteView::keyPressEvent(QKeyEvent *event) {
    const Qt::KeyboardModifiers mods = event->modifiers();
    const bool ctrlAlt = (mods & Qt::ControlModifier) && (mods & Qt::AltModifier);
    if (ctrlAlt && event->key() == Qt::Key_F) {
        emit fullscreenShortcut();
        event->accept();
        return;
    }
    if (ctrlAlt && event->key() == Qt::Key_Right) {
        emit nextScreenShortcut();
        event->accept();
        return;
    }
    if (ctrlAlt && event->key() == Qt::Key_U) {
        emit miniWindowShortcut();
        event->accept();
        return;
    }
    if (ctrlAlt && event->key() == Qt::Key_G) {
        emit toggleFloatBallShortcut();
        event->accept();
        return;
    }
    if ((mods & Qt::AltModifier) && (mods & Qt::ShiftModifier) && event->key() == Qt::Key_V) {
        emit viewOnlyShortcut();
        event->accept();
        return;
    }

    if (!m_controlEnabled) {
        if (event->key() == Qt::Key_Escape)
            emit escapePressed();
        return;
    }
    if (!m_sendSystemKeys) {
        if (event->key() == Qt::Key_Meta || event->key() == Qt::Key_Super_L ||
            event->key() == Qt::Key_Super_R ||
            ((mods & Qt::AltModifier) && event->key() == Qt::Key_Tab)) {
            return;
        }
    }
    quint16 code = qtKeyToHid(event->key(), mods);
    if (code == 0)
        code = modifierHidFromEvent(event);
    if (code == 0)
        return;
    emitHidKey(code, true);
    event->accept();
}

void RemoteView::keyReleaseEvent(QKeyEvent *event) {
    if (!m_controlEnabled)
        return;
    quint16 code = qtKeyToHid(event->key(), event->modifiers());
    if (code == 0)
        code = modifierHidFromEvent(event);
    if (code == 0)
        return;
    emitHidKey(code, false);
    event->accept();
}
