#include "remoteview.h"

#include <QDebug>
#include <QKeyEvent>
#include <QMouseEvent>
#include <QPainter>
#include <QWheelEvent>
#include <QtEndian>

#include "nyadesk_core.h"

namespace {

constexpr int kFrameHeader = 30;

quint16 readU16(const QByteArray &b, int off) {
    return qFromLittleEndian<quint16>(reinterpret_cast<const uchar *>(b.constData() + off));
}

quint64 readU64(const QByteArray &b, int off) {
    return qFromLittleEndian<quint64>(reinterpret_cast<const uchar *>(b.constData() + off));
}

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
    case Qt::Key_Tab: return 0x2B;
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
    case Qt::Key_Super_L: return 0xE3;
    case Qt::Key_Super_R: return 0xE7;
    default: return 0;
    }
}

quint16 modifierHid(Qt::KeyboardModifiers mods, int key) {
    switch (key) {
    case Qt::Key_Shift: return 0xE1; // left shift covers generic Shift
    case Qt::Key_Control: return 0xE0;
    case Qt::Key_Alt: return 0xE2;
    case Qt::Key_Meta: return 0xE3;
    default: break;
    }
    Q_UNUSED(mods);
    return 0;
}

} // namespace

RemoteView::RemoteView(QWidget *parent) : QWidget(parent) {
    setFocusPolicy(Qt::StrongFocus);
    setMouseTracking(true);
    setAttribute(Qt::WA_OpaquePaintEvent);
    setMinimumSize(320, 200);
    m_decoder = nyadesk_decoder_create();
}

RemoteView::~RemoteView() {
    if (m_decoder)
        nyadesk_decoder_destroy(m_decoder);
}

void RemoteView::setSessionId(qint64 id) { m_sessionId = id; }

void RemoteView::setControlEnabled(bool enabled) { m_controlEnabled = enabled; }

void RemoteView::clear() {
    m_image = QImage();
    update();
}

void RemoteView::handleVideoFrame(const QByteArray &payload) {
    if (payload.size() <= kFrameHeader)
        return;
    const quint64 session = readU64(payload, 0);
    Q_UNUSED(session);
    const quint16 width = readU16(payload, 18);
    const quint16 height = readU16(payload, 20);
    Q_UNUSED(width);
    Q_UNUSED(height);
    const qint64 pts = static_cast<qint64>(readU64(payload, 22));
    const QByteArray nal = payload.mid(kFrameHeader);

    if (!m_decoder)
        m_decoder = nyadesk_decoder_create();
    if (!m_decoder)
        return;

    NyadeskDecodedFrame frame{};
    const int rc = nyadesk_decoder_decode(
        m_decoder, reinterpret_cast<const uint8_t *>(nal.constData()),
        static_cast<size_t>(nal.size()), &frame);
    if (rc != 0 || frame.data == nullptr) {
        static int failures = 0;
        if (failures++ < 5)
            qWarning() << "video decode failed" << rc << "nal" << nal.size();
        return;
    }

    // QImage does not own the buffer: deep-copy before returning it to Rust.
    QImage img(frame.data, static_cast<int>(frame.width),
               static_cast<int>(frame.height), static_cast<int>(frame.stride),
               QImage::Format_RGBA8888);
    m_image = img.copy();
    m_sourceSize = m_image.size();
    nyadesk_decoded_frame_free(&frame);

    static quint64 decoded = 0;
    if (decoded++ == 0)
        qInfo() << "first decoded frame" << m_image.size()
                << "header" << width << height;

    Q_UNUSED(pts);
    update();
}

QRect RemoteView::imageRect() const {
    if (m_image.isNull())
        return rect();
    const QSize scaled = m_image.size().scaled(size(), Qt::KeepAspectRatio);
    return QRect(QPoint((width() - scaled.width()) / 2,
                        (height() - scaled.height()) / 2),
                 scaled);
}

void RemoteView::paintEvent(QPaintEvent *) {
    QPainter p(this);
    p.fillRect(rect(), Qt::black);
    if (!m_image.isNull()) {
        p.setRenderHint(QPainter::SmoothPixmapTransform);
        p.drawImage(imageRect(), m_image);
    } else {
        p.setPen(Qt::darkGray);
        p.drawText(rect(), Qt::AlignCenter, tr("Waiting for video…"));
    }
}

bool RemoteView::sendMouseMove(const QPointF &pos) {
    const QRect r = imageRect();
    if (r.isEmpty() || !r.contains(pos.toPoint()))
        return false;
    const double x = (pos.x() - r.x()) / double(r.width());
    const double y = (pos.y() - r.y()) / double(r.height());
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("mouse_move")},
                   {QStringLiteral("x"), x},
                   {QStringLiteral("y"), y},
                   {QStringLiteral("screen"), 0}};
    emit inputEvent(ev);
    return true;
}

void RemoteView::sendButton(QMouseEvent *event, bool down) {
    int button = 1;
    switch (event->button()) {
    case Qt::LeftButton: button = 1; break;
    case Qt::RightButton: button = 2; break;
    case Qt::MiddleButton: button = 3; break;
    default: return;
    }
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("mouse_button")},
                   {QStringLiteral("button"), button},
                   {QStringLiteral("down"), down}};
    emit inputEvent(ev);
}

void RemoteView::mouseMoveEvent(QMouseEvent *event) {
    if (!m_controlEnabled)
        return;
    sendMouseMove(event->position());
}

void RemoteView::mousePressEvent(QMouseEvent *event) {
    if (!m_controlEnabled)
        return;
    setFocus();
    sendMouseMove(event->position());
    sendButton(event, true);
}

void RemoteView::mouseReleaseEvent(QMouseEvent *event) {
    if (!m_controlEnabled)
        return;
    sendButton(event, false);
}

void RemoteView::wheelEvent(QWheelEvent *event) {
    if (!m_controlEnabled)
        return;
    const int dy = event->angleDelta().y() > 0 ? 1 : -1;
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("wheel")},
                   {QStringLiteral("dx"), 0},
                   {QStringLiteral("dy"), dy}};
    emit inputEvent(ev);
}

void RemoteView::keyPressEvent(QKeyEvent *event) {
    if (event->key() == Qt::Key_Escape) {
        emit escapePressed();
        return;
    }
    if (!m_controlEnabled)
        return;
    quint16 code = qtKeyToHid(event->key(), event->modifiers());
    if (code == 0)
        code = modifierHid(event->modifiers(), event->key());
    if (code == 0)
        return;
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("key")},
                   {QStringLiteral("code"), int(code)},
                   {QStringLiteral("down"), true}};
    emit inputEvent(ev);
    event->accept();
}

void RemoteView::keyReleaseEvent(QKeyEvent *event) {
    if (!m_controlEnabled)
        return;
    quint16 code = qtKeyToHid(event->key(), event->modifiers());
    if (code == 0)
        code = modifierHid(event->modifiers(), event->key());
    if (code == 0)
        return;
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("key")},
                   {QStringLiteral("code"), int(code)},
                   {QStringLiteral("down"), false}};
    emit inputEvent(ev);
    event->accept();
}
