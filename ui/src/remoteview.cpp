#include "remoteview.h"

#include <chrono>

#include <QDebug>
#include <QEvent>
#include <QFocusEvent>
#include <QKeyEvent>
#include <QLabel>
#include <QMetaObject>
#include <QMouseEvent>
#include <QOpenGLContext>
#include <QResizeEvent>
#include <QWheelEvent>
#include <QtEndian>

#ifdef Q_OS_WIN
#include <windows.h>
#endif

#include "debuglog.h"
#include "nyadesk_core.h"

YuvFrameData::~YuvFrameData() {
    if (data && len > 0)
        nyadesk_free_rgba(data, len);
}

namespace {

constexpr int kFrameHeader = 30;
constexpr size_t kMaxPendingPackets = 6;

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

quint16 modifierHid(Qt::KeyboardModifiers mods, int key) {
    switch (key) {
    case Qt::Key_Shift: return 0xE1;
    case Qt::Key_Control: return 0xE0;
    case Qt::Key_Alt: return 0xE2;
    case Qt::Key_Meta: return 0xE3;
    default: break;
    }
    Q_UNUSED(mods);
    return 0;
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
    case VK_OEM_4: return 0x2F; // [
    case VK_OEM_6: return 0x30; // ]
    case VK_OEM_5: return 0x31; // backslash
    case VK_OEM_1: return 0x33; // ;
    case VK_OEM_7: return 0x34; // '
    case VK_OEM_3: return 0x35; // `
    case VK_OEM_COMMA: return 0x36;
    case VK_OEM_PERIOD: return 0x37;
    case VK_OEM_2: return 0x38; // /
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

const char *kVertexShader = R"(
attribute vec2 aPos;
attribute vec2 aTex;
varying vec2 vTex;
void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
    vTex = aTex;
}
)";

// Limited-range BT.601 YUV->RGB on GPU for both NV12 (uFormat==1) and I420 (uFormat==2).
const char *kFragmentShader = R"(
uniform sampler2D uTexY;
uniform sampler2D uTexU;
uniform sampler2D uTexV;
uniform int uFormat;
varying vec2 vTex;
void main() {
    float y = texture2D(uTexY, vTex).r;
    float u;
    float v;
    if (uFormat == 1) {
        vec2 uv = texture2D(uTexU, vTex).rg;
        u = uv.r;
        v = uv.g;
    } else {
        u = texture2D(uTexU, vTex).r;
        v = texture2D(uTexV, vTex).r;
    }
    float yy = max(0.0, (y - 16.0 / 255.0) * 1.16438356);
    float uu = u - 128.0 / 255.0;
    float vv = v - 128.0 / 255.0;
    float r = clamp(yy + 1.59602678 * vv, 0.0, 1.0);
    float g = clamp(yy - 0.39176229 * uu - 0.81296764 * vv, 0.0, 1.0);
    float b = clamp(yy + 2.01723214 * uu, 0.0, 1.0);
    gl_FragColor = vec4(r, g, b, 1.0);
}
)";

} // namespace

RemoteView::RemoteView(QWidget *parent) : QOpenGLWidget(parent) {
    setFocusPolicy(Qt::StrongFocus);
    setMouseTracking(true);
    setUpdateBehavior(QOpenGLWidget::NoPartialUpdate);
    setMinimumSize(320, 200);

    // Native Qt overlay widgets: crystal-clear MiSans text, zero OpenGL glyph glitches.
    m_waitingLabel = new QLabel(QStringLiteral("正在连接并等待画面…"), this);
    m_waitingLabel->setAlignment(Qt::AlignCenter);
    m_waitingLabel->setAttribute(Qt::WA_TransparentForMouseEvents);
    m_waitingLabel->setStyleSheet(QStringLiteral(
        "background:transparent;color:#969eaa;font-family:'MiSans','Microsoft YaHei UI',sans-serif;font-size:14px;"));

    m_hudLabel = new QLabel(this);
    m_hudLabel->setAttribute(Qt::WA_TransparentForMouseEvents);
    m_hudLabel->setAlignment(Qt::AlignLeft | Qt::AlignTop);
    m_hudLabel->setStyleSheet(QStringLiteral(
        "background:rgba(14,17,22,205);color:#eef2f7;"
        "border:1px solid rgba(255,255,255,0.10);border-radius:8px;"
        "padding:8px 11px;"
        "font-family:'MiSans','Microsoft YaHei UI',sans-serif;font-size:11px;"));
    m_hudLabel->setVisible(m_overlayVisible);

    m_decodeThread = std::thread(&RemoteView::decodeLoop, this);

    m_mouseFlushTimer.setSingleShot(true);
    m_mouseFlushTimer.setInterval(8);
    connect(&m_mouseFlushTimer, &QTimer::timeout, this, &RemoteView::flushPendingMouseMove);

    m_statsTimer.setInterval(1000);
    connect(&m_statsTimer, &QTimer::timeout, this, [this] {
        const quint64 decoded = m_decodedFramesWindow.exchange(0, std::memory_order_relaxed);
        const quint64 decFail = m_decodeFailWindow.exchange(0, std::memory_order_relaxed);
        const quint64 decMaxUs = m_decodeUsMaxWindow.exchange(0, std::memory_order_relaxed);
        const quint64 dropKf = m_dropKfWindow.exchange(0, std::memory_order_relaxed);
        const quint64 dropOvf = m_dropOvfWindow.exchange(0, std::memory_order_relaxed);
        int qLen = 0;
        {
            std::lock_guard<std::mutex> lock(m_queueMutex);
            qLen = static_cast<int>(m_packetQueue.size());
        }
        m_fps = double(decoded);
        if (decoded == 0) {
            if (++m_idleDecodeSecs >= 2)
                m_decodeMs.store(0.0, std::memory_order_relaxed);
        } else {
            m_idleDecodeSecs = 0;
        }
        m_kbps = double(m_rxBytesWindow) * 8.0 / 1000.0;
        const quint64 totalExpected = m_rxFramesWindow + m_lostFramesWindow;
        m_lossPct = totalExpected > 0
                        ? (double(m_lostFramesWindow) * 100.0 / double(totalExpected))
                        : 0.0;

        if (m_rxFramesWindow > 0 || m_lostFramesWindow > 0 || decoded > 0 || decFail > 0) {
            UiPerfSnapshot snap;
            snap.rxFps = double(m_rxFramesWindow);
            snap.decFps = m_fps;
            snap.lossPct = m_lossPct;
            snap.lostFrames = m_lostFramesWindow;
            snap.rxFrames = m_rxFramesWindow;
            snap.idrCount = m_idrFramesWindow;
            snap.kbps = m_kbps;
            snap.avgFrameKb = m_rxFramesWindow > 0
                                  ? (double(m_rxBytesWindow) / 1024.0 / double(m_rxFramesWindow))
                                  : 0.0;
            snap.rttMs = m_rttMs;
            snap.decAvgMs = m_decodeMs.load(std::memory_order_relaxed);
            snap.decMaxMs = double(decMaxUs) / 1000.0;
            snap.decFailCount = decFail;
            snap.queueLen = qLen;
            snap.dropKfCount = dropKf;
            snap.dropOvfCount = dropOvf;
            snap.hwDecode = m_hwDecode.load(std::memory_order_relaxed);
            snap.codec = m_codecId.load(std::memory_order_relaxed) == 2 ? QStringLiteral("H.265")
                                                                        : QStringLiteral("H.264");
            snap.resolution = m_sourceSize.isValid()
                                  ? QStringLiteral("%1x%2").arg(m_sourceSize.width()).arg(m_sourceSize.height())
                                  : QString();
            snap.remoteAddr = m_remoteAddr;
            DebugLog::instance()->updateUiPerf(snap);
        }

        m_rxBytesWindow = 0;
        m_rxFramesWindow = 0;
        m_idrFramesWindow = 0;
        m_lostFramesWindow = 0;
        refreshHudOverlay();
    });
    m_statsTimer.start();
    refreshHudOverlay();
}

RemoteView::~RemoteView() {
    uninstallKeyboardHook();
    {
        std::lock_guard<std::mutex> lock(m_queueMutex);
        m_stopping = true;
    }
    m_queueCv.notify_all();
    if (m_decodeThread.joinable())
        m_decodeThread.join();

    makeCurrent();
    destroyGlResources();
    doneCurrent();
}

void RemoteView::destroyGlResources() {
    if (m_texY) { glDeleteTextures(1, &m_texY); m_texY = 0; }
    if (m_texU) { glDeleteTextures(1, &m_texU); m_texU = 0; }
    if (m_texV) { glDeleteTextures(1, &m_texV); m_texV = 0; }
    m_program.reset();
    m_texWidth = 0;
    m_texHeight = 0;
    m_texFormat = 0;
    m_glReady = false;
}

void RemoteView::initializeGL() {
    initializeOpenGLFunctions();
    glClearColor(0.04f, 0.05f, 0.07f, 1.0f);

    m_program = std::make_unique<QOpenGLShaderProgram>();
    const bool ok = m_program->addShaderFromSourceCode(QOpenGLShader::Vertex, kVertexShader) &&
                    m_program->addShaderFromSourceCode(QOpenGLShader::Fragment, kFragmentShader) &&
                    m_program->link();
    if (!ok) {
        qWarning() << "RemoteView GL shader link failed:" << m_program->log();
        m_program.reset();
        return;
    }

    auto makeTex = [this](GLuint &id) {
        glGenTextures(1, &id);
        glBindTexture(GL_TEXTURE_2D, id);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    };
    makeTex(m_texY);
    makeTex(m_texU);
    makeTex(m_texV);
    glBindTexture(GL_TEXTURE_2D, 0);
    m_glReady = true;
}

void RemoteView::resizeGL(int, int) {}

void RemoteView::uploadTextures(const YuvFrameData &frame) {
    if (!m_glReady || !frame.data || frame.width == 0 || frame.height == 0)
        return;

    const bool realloc = (m_texWidth != frame.width || m_texHeight != frame.height ||
                          m_texFormat != frame.format);
    const uint32_t w = frame.width;
    const uint32_t h = frame.height;
    const uint32_t cw = (w + 1) / 2;
    const uint32_t ch = (h + 1) / 2;

    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);

    // Y plane
    glActiveTexture(GL_TEXTURE0);
    glBindTexture(GL_TEXTURE_2D, m_texY);
    if (realloc) {
        glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(w), GLsizei(h), 0, GL_RED,
                     GL_UNSIGNED_BYTE, frame.data);
    } else {
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(w), GLsizei(h), GL_RED,
                        GL_UNSIGNED_BYTE, frame.data);
    }

    if (frame.format == NYADESK_PIXFMT_NV12) {
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, m_texU);
        const uint8_t *uv = frame.data + frame.uvOffset;
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RG8, GLsizei(cw), GLsizei(ch), 0, GL_RG,
                         GL_UNSIGNED_BYTE, uv);
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(cw), GLsizei(ch), GL_RG,
                            GL_UNSIGNED_BYTE, uv);
        }
    } else {
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, m_texU);
        const uint8_t *u = frame.data + frame.uvOffset;
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(cw), GLsizei(ch), 0, GL_RED,
                         GL_UNSIGNED_BYTE, u);
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(cw), GLsizei(ch), GL_RED,
                            GL_UNSIGNED_BYTE, u);
        }

        glActiveTexture(GL_TEXTURE2);
        glBindTexture(GL_TEXTURE_2D, m_texV);
        const uint8_t *v = frame.data + frame.vOffset;
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(cw), GLsizei(ch), 0, GL_RED,
                         GL_UNSIGNED_BYTE, v);
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(cw), GLsizei(ch), GL_RED,
                            GL_UNSIGNED_BYTE, v);
        }
    }

    m_texWidth = w;
    m_texHeight = h;
    m_texFormat = frame.format;
}

void RemoteView::paintGL() {
    m_updatePending.store(false, std::memory_order_release);
    std::shared_ptr<YuvFrameData> frameToUpload;
    {
        std::lock_guard<std::mutex> lock(m_frameMutex);
        if (m_frameDirty && m_pendingFrame) {
            m_activeFrame = m_pendingFrame;
            frameToUpload = m_activeFrame;
            m_frameDirty = false;
        }
    }

    if (frameToUpload) {
        m_sourceSize = QSize(int(frameToUpload->width), int(frameToUpload->height));
        const int scr = int(frameToUpload->screen);
        if (scr != m_lastScreen) {
            m_lastScreen = scr;
            emit screenChanged(scr);
        }
        uploadTextures(*frameToUpload);
    }

    glClearColor(0.05f, 0.06f, 0.08f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);

    if (m_glReady && m_program && m_activeFrame && m_texWidth > 0 && m_texHeight > 0) {
        const QRect dst = imageRect();
        const qreal dpr = devicePixelRatioF();
        const int vx = qRound(dst.x() * dpr);
        const int vy = qRound((height() - (dst.y() + dst.height())) * dpr);
        const int vw = qRound(dst.width() * dpr);
        const int vh = qRound(dst.height() * dpr);
        glViewport(vx, vy, vw, vh);

        static constexpr GLfloat kQuadPos[8] = {
            -1.0f, -1.0f,
             1.0f, -1.0f,
            -1.0f,  1.0f,
             1.0f,  1.0f,
        };
        static constexpr GLfloat kQuadTex[8] = {
            0.0f, 1.0f,
            1.0f, 1.0f,
            0.0f, 0.0f,
            1.0f, 0.0f,
        };

        m_program->bind();
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, m_texY);
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, m_texU);
        glActiveTexture(GL_TEXTURE2);
        glBindTexture(GL_TEXTURE_2D, m_texV);

        m_program->setUniformValue("uTexY", 0);
        m_program->setUniformValue("uTexU", 1);
        m_program->setUniformValue("uTexV", 2);
        m_program->setUniformValue("uFormat", int(m_texFormat));

        const int posLoc = m_program->attributeLocation("aPos");
        const int texLoc = m_program->attributeLocation("aTex");
        m_program->enableAttributeArray(posLoc);
        m_program->enableAttributeArray(texLoc);
        m_program->setAttributeArray(posLoc, kQuadPos, 2);
        m_program->setAttributeArray(texLoc, kQuadTex, 2);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        m_program->disableAttributeArray(posLoc);
        m_program->disableAttributeArray(texLoc);
        m_program->release();

        // Always leave clean GL state (texture unit 0, default unpack alignment).
        glActiveTexture(GL_TEXTURE2);
        glBindTexture(GL_TEXTURE_2D, 0);
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, 0);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, 0);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        glViewport(0, 0, qRound(width() * dpr), qRound(height() * dpr));
    }

    if (m_waitingLabel && m_waitingLabel->isVisible() == bool(m_activeFrame))
        m_waitingLabel->setVisible(!m_activeFrame);
}

void RemoteView::resizeEvent(QResizeEvent *event) {
    QOpenGLWidget::resizeEvent(event);
    positionOverlays();
}

void RemoteView::positionOverlays() {
    if (m_waitingLabel)
        m_waitingLabel->setGeometry(rect());
    if (m_hudLabel) {
        m_hudLabel->adjustSize();
        m_hudLabel->move(qMax(10, width() - m_hudLabel->width() - 14),
                         qMax(10, height() - m_hudLabel->height() - 14));
        m_hudLabel->raise();
    }
}

void RemoteView::decodeLoop() {
    NyadeskDecoder *decoder = nyadesk_decoder_create();
    quint64 decodedTotal = 0;
    quint64 decodeErrTotal = 0;

    for (;;) {
        PendingPacket pkt;
        {
            std::unique_lock<std::mutex> lock(m_queueMutex);
            m_queueCv.wait(lock, [this] { return m_stopping || !m_packetQueue.empty(); });
            if (m_stopping)
                break;
            pkt = std::move(m_packetQueue.front());
            m_packetQueue.pop_front();
        }

        if (!decoder)
            decoder = nyadesk_decoder_create();
        if (!decoder || pkt.nal.isEmpty())
            continue;

        const auto t0 = std::chrono::steady_clock::now();
        NyadeskYuvFrame raw{};
        const int rc = nyadesk_decoder_decode_yuv(
            decoder, reinterpret_cast<const uint8_t *>(pkt.nal.constData()),
            static_cast<size_t>(pkt.nal.size()), &raw);
        const auto t1 = std::chrono::steady_clock::now();

        if (rc != 0 || raw.data == nullptr) {
            m_decodeFailWindow.fetch_add(1, std::memory_order_relaxed);
            if (rc < 0) {
                ++decodeErrTotal;
                if (decodeErrTotal == 1 || decodeErrTotal % 50 == 0) {
                    const char *err = nyadesk_core_last_error();
                    DebugLog::instance()->append(
                        QStringLiteral("UI"), QStringLiteral("ERR"),
                        QStringLiteral("video decode error #%1 (rc=%2, bytes=%3): %4")
                            .arg(decodeErrTotal)
                            .arg(rc)
                            .arg(pkt.nal.size())
                            .arg(err ? QString::fromUtf8(err) : QStringLiteral("unknown")));
                }
            }
            continue;
        }

        const auto us = static_cast<quint64>(
            std::chrono::duration_cast<std::chrono::microseconds>(t1 - t0).count());
        quint64 prevMax = m_decodeUsMaxWindow.load(std::memory_order_relaxed);
        while (us > prevMax && !m_decodeUsMaxWindow.compare_exchange_weak(
                                   prevMax, us, std::memory_order_relaxed)) {}
        const double ms = double(us) / 1000.0;
        const double prev = m_decodeMs.load(std::memory_order_relaxed);
        m_decodeMs.store(prev <= 0.0 ? ms : (prev * 0.8 + ms * 0.2), std::memory_order_relaxed);
        m_hwDecode.store(nyadesk_decoder_is_hardware(decoder) != 0, std::memory_order_relaxed);
        m_codecId.store(nyadesk_decoder_codec(decoder), std::memory_order_relaxed);
        m_decodedFramesWindow.fetch_add(1, std::memory_order_relaxed);

        auto yuv = std::make_shared<YuvFrameData>();
        yuv->data = raw.data;
        yuv->len = raw.len;
        yuv->width = raw.width;
        yuv->height = raw.height;
        yuv->yStride = raw.y_stride;
        yuv->uvStride = raw.uv_stride;
        yuv->format = raw.format;
        yuv->uvOffset = raw.uv_offset;
        yuv->vOffset = raw.v_offset;
        yuv->screen = pkt.screen;

        if (decodedTotal++ == 0) {
            qInfo() << "first decoded YUV frame" << yuv->width << "x" << yuv->height
                    << "fmt" << yuv->format
                    << "hardware" << m_hwDecode.load()
                    << "codec" << (m_codecId.load() == 2 ? "HEVC" : "H264");
        }

        {
            std::lock_guard<std::mutex> lock(m_frameMutex);
            m_pendingFrame = std::move(yuv);
            m_frameDirty = true;
        }
        if (!m_updatePending.exchange(true, std::memory_order_acq_rel)) {
            QMetaObject::invokeMethod(this, QOverload<>::of(&QWidget::update), Qt::QueuedConnection);
        }
    }

    if (decoder)
        nyadesk_decoder_destroy(decoder);
}

void RemoteView::setSessionId(qint64 id) { m_sessionId = id; }

void RemoteView::setControlEnabled(bool enabled) {
    m_controlEnabled = enabled;
    if (!enabled) {
        m_mouseFlushTimer.stop();
        m_hasPendingMousePos = false;
        releaseAllHeldKeys();
        uninstallKeyboardHook();
    } else if (hasFocus() && m_sendSystemKeys) {
        installKeyboardHook();
    }
    applyCursorMode();
}

void RemoteView::setSendSystemKeys(bool enabled) {
    m_sendSystemKeys = enabled;
    if (!enabled) {
        releaseAllHeldKeys();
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

void RemoteView::releaseAllHeldKeys() {
    m_winLeftHeld = false;
    m_winRightHeld = false;
    if (m_heldKeys.isEmpty())
        return;
    const QList<quint16> keys = m_heldKeys.values();
    m_heldKeys.clear();
    for (quint16 code : keys) {
        QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("key")},
                       {QStringLiteral("code"), int(code)},
                       {QStringLiteral("down"), false}};
        emit inputEvent(ev);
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
        // Never intercept our own or other synthetic injections.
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

    // 1. Always intercept Left/Right Win keys so local Start Menu never opens.
    if (vkCode == VK_LWIN || vkCode == VK_RWIN) {
        if (vkCode == VK_LWIN)
            m_winLeftHeld = isDown;
        else
            m_winRightHeld = isDown;
        emitHidKey(vkCode == VK_LWIN ? 0xE3 : 0xE7, isDown);
        return true;
    }

    const bool winHeld = m_winLeftHeld || m_winRightHeld;

    // 2. Intercept ANY key while Win is held (Win+D/E/R/L/I/X/S/Tab/Arrows/Shift+S...),
    //    plus Windows shell shortcuts: Alt+Tab, Alt+Esc, Ctrl+Esc, Ctrl+Shift+Esc,
    //    Alt+F4, Alt+Space, PrintScreen, and Apps/Menu key.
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

    emitHidKey(hid, isDown);
    return true;
}
#endif

bool RemoteView::event(QEvent *e) {
    // Prevent Qt from consuming Tab/Backtab for local widget focus traversal.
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
        releaseAllHeldKeys();
        uninstallKeyboardHook();
    }
    return QOpenGLWidget::event(e);
}

void RemoteView::focusInEvent(QFocusEvent *event) {
    QOpenGLWidget::focusInEvent(event);
    installKeyboardHook();
}

void RemoteView::focusOutEvent(QFocusEvent *event) {
    releaseAllHeldKeys();
    uninstallKeyboardHook();
    QOpenGLWidget::focusOutEvent(event);
}

void RemoteView::clear() {
    m_mouseFlushTimer.stop();
    m_hasPendingMousePos = false;
    m_awaitingIdr = false;
    m_hasSeq = false;
    m_updatePending.store(false, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(m_frameMutex);
        m_pendingFrame.reset();
        m_activeFrame.reset();
        m_frameDirty = false;
    }
    m_sourceSize = QSize();
    if (m_waitingLabel)
        m_waitingLabel->show();
    update();
}

void RemoteView::setOverlayVisible(bool visible) {
    if (m_overlayVisible == visible)
        return;
    m_overlayVisible = visible;
    if (!visible)
        m_lastHudText.clear();
    if (m_hudLabel)
        m_hudLabel->setVisible(visible);
    if (visible)
        refreshHudOverlay();
}

void RemoteView::setStatistics(double rttMs, bool showOverlay) {
    m_rttMs = rttMs;
    setOverlayVisible(showOverlay);
    refreshHudOverlay();
}

void RemoteView::setRemoteAddr(const QString &addr) {
    if (!addr.isEmpty())
        m_remoteAddr = addr;
}

void RemoteView::setScaleMode(ScaleMode mode) {
    if (m_scaleMode == mode)
        return;
    m_scaleMode = mode;
    m_panOffset = QPointF();
    update();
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

void RemoteView::setQualityTag(const QString &tag) {
    m_qualityTag = tag;
    refreshHudOverlay();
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

bool RemoteView::saveScreenshot(const QString &filePath) {
    return grabFramebuffer().save(filePath, "PNG");
}

void RemoteView::handleVideoFrame(const QByteArray &payload) {
    if (payload.size() <= kFrameHeader)
        return;
    if (!m_sessionClock.isValid())
        m_sessionClock.start();

    const quint64 seq = readU64(payload, 8);
    const quint8 flags = static_cast<quint8>(payload[16]);
    const quint8 screen = static_cast<quint8>(payload[17]);
    const bool keyframe = (flags & 0x01) != 0;

    bool requestIdr = false;
    if (m_hasSeq && seq > m_lastSeq + 1 && seq - m_lastSeq < 1000) {
        const quint64 gap = seq - m_lastSeq - 1;
        m_lostFramesWindow += gap;
        if (!keyframe) {
            m_awaitingIdr = true;
            requestIdr = true;
        }
    }
    m_lastSeq = seq;
    m_hasSeq = true;

    ++m_rxFramesWindow;
    if (keyframe) {
        ++m_idrFramesWindow;
        m_awaitingIdr = false;
    }
    m_rxBytesWindow += quint64(payload.size());

    if (m_awaitingIdr) {
        // Drop broken P-frames while awaiting a recovery IDR so the last intact
        // frame stays clean on screen instead of smearing reference corruption.
        m_dropOvfWindow.fetch_add(1, std::memory_order_relaxed);
        if (!m_idrRecoveryClock.isValid() || m_idrRecoveryClock.elapsed() >= 2000) {
            m_idrRecoveryClock.restart();
            emit idrRecoveryNeeded();
        }
        return;
    }

    PendingPacket pkt;
    pkt.nal = payload.mid(kFrameHeader);
    pkt.screen = screen;
    pkt.keyframe = keyframe;

    {
        std::lock_guard<std::mutex> lock(m_queueMutex);
        // Never allow stale latency buildup: if a keyframe arrives while the
        // queue has backlog, jump straight to the fresh keyframe.
        if (pkt.keyframe && !m_packetQueue.empty()) {
            m_dropKfWindow.fetch_add(static_cast<quint64>(m_packetQueue.size()),
                                     std::memory_order_relaxed);
            m_packetQueue.clear();
            m_packetQueue.push_back(std::move(pkt));
        } else if (m_packetQueue.size() >= kMaxPendingPackets * 2) {
            // Overflow: clearing stale backlog and waiting for a recovery IDR
            // avoids feeding broken P-frame references into FFmpeg.
            m_dropOvfWindow.fetch_add(static_cast<quint64>(m_packetQueue.size()) + 1,
                                      std::memory_order_relaxed);
            m_packetQueue.clear();
            m_awaitingIdr = true;
            requestIdr = true;
        } else {
            m_packetQueue.push_back(std::move(pkt));
        }
    }
    if (!m_awaitingIdr)
        m_queueCv.notify_one();
    if (requestIdr && (!m_idrRecoveryClock.isValid() || m_idrRecoveryClock.elapsed() >= 2000)) {
        m_idrRecoveryClock.restart();
        emit idrRecoveryNeeded();
    }
}

QRect RemoteView::imageRect() const {
    if (!m_sourceSize.isValid() || m_sourceSize.isEmpty())
        return rect();
    if (m_scaleMode == ScaleMode::ActualSize) {
        const int x = (width() - m_sourceSize.width()) / 2 + qRound(m_panOffset.x());
        const int y = (height() - m_sourceSize.height()) / 2 + qRound(m_panOffset.y());
        return QRect(QPoint(x, y), m_sourceSize);
    }
    const QSize scaled = m_sourceSize.scaled(size(), Qt::KeepAspectRatio);
    return QRect(QPoint((width() - scaled.width()) / 2,
                        (height() - scaled.height()) / 2),
                 scaled);
}

void RemoteView::refreshHudOverlay() {
    if (!m_hudLabel || !m_overlayVisible)
        return;
    QStringList lines;
    const qint64 secs = m_sessionClock.isValid() ? m_sessionClock.elapsed() / 1000 : 0;
    lines << QStringLiteral("%1:%2:%3")
                 .arg(secs / 3600, 2, 10, QLatin1Char('0'))
                 .arg((secs / 60) % 60, 2, 10, QLatin1Char('0'))
                 .arg(secs % 60, 2, 10, QLatin1Char('0'));
    lines << QStringLiteral("UDP P2P");
    lines << QStringLiteral("%1 fps").arg(qRound(m_fps));
    if (m_kbps >= 1000.0)
        lines << QStringLiteral("%1 Mbps").arg(m_kbps / 1000.0, 0, 'f', 1);
    else
        lines << QStringLiteral("%1 Kbps").arg(m_kbps, 0, 'f', 1);
    lines << (m_rttMs >= 0.0 ? QStringLiteral("%1 ms").arg(qRound(m_rttMs))
                             : QStringLiteral("-- ms"));
    const double decMs = m_decodeMs.load(std::memory_order_relaxed);
    lines << QStringLiteral("%1 ms dec.").arg(decMs, 0, 'f', 1);
    lines << QStringLiteral("%1% loss").arg(m_lossPct, 0, 'f', 1);
    if (m_sourceSize.isValid()) {
        const QString resLabel = (m_sourceSize.height() == 1080 || m_sourceSize.height() == 1200)
                                     ? QStringLiteral("1080P")
                                     : (m_sourceSize.height() == 720
                                            ? QStringLiteral("720P")
                                            : QStringLiteral("%1x%2")
                                                  .arg(m_sourceSize.width())
                                                  .arg(m_sourceSize.height()));
        lines << QStringLiteral("%1 %2").arg(resLabel, m_qualityTag);
    }
    const QString codecName =
        m_codecId.load(std::memory_order_relaxed) == 2 ? QStringLiteral("H.265")
                                                       : QStringLiteral("H.264");
    lines << QStringLiteral("%1 %2")
                 .arg(m_hwDecode.load(std::memory_order_relaxed) ? QStringLiteral("硬解")
                                                                 : QStringLiteral("软解"),
                      codecName);

    const QString text = lines.join(QLatin1Char('\n'));
    if (text == m_lastHudText)
        return;
    m_lastHudText = text;
    m_hudLabel->setText(text);
    positionOverlays();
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
    default: return;
    }
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("mouse_button")},
                   {QStringLiteral("button"), button},
                   {QStringLiteral("down"), down}};
    emit inputEvent(ev);
}

void RemoteView::mouseMoveEvent(QMouseEvent *event) {
    if (m_scaleMode == ScaleMode::ActualSize && m_sourceSize.isValid()) {
        // Gentle edge panning when remote desktop is larger than window.
        if (m_sourceSize.width() > width()) {
            const double ratio = event->position().x() / double(qMax(1, width()));
            const double maxPan = (m_sourceSize.width() - width()) / 2.0;
            m_panOffset.setX((0.5 - ratio) * 2.0 * maxPan);
            update();
        }
        if (m_sourceSize.height() > height()) {
            const double ratio = event->position().y() / double(qMax(1, height()));
            const double maxPan = (m_sourceSize.height() - height()) / 2.0;
            m_panOffset.setY((0.5 - ratio) * 2.0 * maxPan);
            update();
        }
    }
    if (!m_controlEnabled)
        return;
    const QPointF pos = event->position();
    if (!m_mouseMoveClock.isValid() || m_mouseMoveClock.elapsed() >= 8) {
        m_mouseFlushTimer.stop();
        m_hasPendingMousePos = false;
        if (sendMouseMove(pos))
            m_mouseMoveClock.restart();
    } else {
        m_pendingMousePos = pos;
        m_hasPendingMousePos = true;
        if (!m_mouseFlushTimer.isActive()) {
            const int remaining = qMax(1, int(8 - m_mouseMoveClock.elapsed()));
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
    const int dy = event->angleDelta().y() > 0 ? 1 : (event->angleDelta().y() < 0 ? -1 : 0);
    const int dx = event->angleDelta().x() > 0 ? 1 : (event->angleDelta().x() < 0 ? -1 : 0);
    if (dx == 0 && dy == 0)
        return;
    QJsonObject ev{{QStringLiteral("kind"), QStringLiteral("wheel")},
                   {QStringLiteral("dx"), dx},
                   {QStringLiteral("dy"), dy}};
    emit inputEvent(ev);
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
        code = modifierHid(mods, event->key());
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
        code = modifierHid(event->modifiers(), event->key());
    if (code == 0)
        return;
    emitHidKey(code, false);
    event->accept();
}
