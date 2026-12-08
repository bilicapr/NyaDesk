#include "preferences.h"
#include "remoteview.h"

#include <chrono>
#include <cmath>
#include <cstring>

#include <QDebug>
#include <QEvent>
#include <QFocusEvent>
#include <QImage>
#include <QInputMethodEvent>
#include <QKeyEvent>
#include <QLabel>
#include <QMetaObject>
#include <QMouseEvent>
#include <QOpenGLContext>
#include <QPointer>
#include <QResizeEvent>
#include <QVector2D>
#include <QWheelEvent>

#ifdef Q_OS_WIN
#include <windows.h>
#endif

#include "debuglog.h"
#include "nyadesk_core.h"

// OpenGL constants that may be missing from older Windows gl.h headers.
#ifndef GL_R8
#define GL_R8 0x8229
#endif
#ifndef GL_RG8
#define GL_RG8 0x822B
#endif
#ifndef GL_R16
#define GL_R16 0x822A
#endif
#ifndef GL_RG16
#define GL_RG16 0x822C
#endif
#ifndef GL_RG
#define GL_RG 0x8227
#endif
#ifndef GL_UNPACK_ROW_LENGTH
#define GL_UNPACK_ROW_LENGTH 0x0CF2
#endif
#ifndef GL_PIXEL_UNPACK_BUFFER
#define GL_PIXEL_UNPACK_BUFFER 0x88EC
#endif
#ifndef WGL_ACCESS_READ_ONLY_NV
#define WGL_ACCESS_READ_ONLY_NV 0x0000
#endif

YuvFrameData::~YuvFrameData() {
    if (data && len > 0)
        nyadesk_free_rgba(data, len);
    if (gpuFrame)
        nyadesk_gpu_frame_release(gpuFrame);
}

#ifdef Q_OS_WIN
struct RemoteView::WglDxFns {
    using PfnOpenDevice = HANDLE(WINAPI *)(void *dxDevice);
    using PfnCloseDevice = BOOL(WINAPI *)(HANDLE hDevice);
    using PfnRegisterObject = HANDLE(WINAPI *)(HANDLE hDevice, void *dxObject, GLuint name,
                                               GLenum type, GLenum access);
    using PfnUnregisterObject = BOOL(WINAPI *)(HANDLE hDevice, HANDLE hObject);
    using PfnLockObjects = BOOL(WINAPI *)(HANDLE hDevice, GLint count, HANDLE *hObjects);
    using PfnUnlockObjects = BOOL(WINAPI *)(HANDLE hDevice, GLint count, HANDLE *hObjects);
    using PfnSwapInterval = BOOL(WINAPI *)(int interval);

    PfnOpenDevice openDevice = nullptr;
    PfnCloseDevice closeDevice = nullptr;
    PfnRegisterObject registerObject = nullptr;
    PfnUnregisterObject unregisterObject = nullptr;
    PfnLockObjects lockObjects = nullptr;
    PfnUnlockObjects unlockObjects = nullptr;
    PfnSwapInterval swapInterval = nullptr;

    bool hasDxInterop() const {
        return openDevice && closeDevice && registerObject && unregisterObject &&
               lockObjects && unlockObjects;
    }
};
#endif

namespace {

// 队列按"时间预算"限流，而不是固定帧数：3 帧在 60fps 下是 50ms，240fps 下只剩
// 12.5ms，连首帧解码初始化（实测 ~83ms）都撑不过，必然触发溢出。
// 100ms 预算覆盖初始化/长帧抖动，32 帧硬上限只做安全阀（正常由时间预算先触发）。
constexpr qint64 kMaxQueueLatencyUs = 100'000;
constexpr size_t kMaxPendingPackets = 32;
// Fast IDR recovery cooldown (400ms instead of 2000ms).
constexpr qint64 kIdrCooldownUs = 400'000;

qint64 steadyNowUs() {
    return std::chrono::duration_cast<std::chrono::microseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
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

const char *kVertexShader = R"(
attribute vec2 aPos;
attribute vec2 aTex;
varying vec2 vTex;
void main() {
    gl_Position = vec4(aPos, 0.0, 1.0);
    vTex = aTex;
}
)";

// Supports:
//  uFormat == 1 (NV12) / 3 (P010): Y on uTexY.r, UV on uTexU.rg
//  uFormat == 2 (I420) / 4 (YUV444): Y on uTexY.r, U on uTexU.r, V on uTexV.r
//  uFormat == 5 (D3D11_RGBA zero-copy): direct RGBA on uTexY
// Supports BT.601 / BT.709 (uColorMatrix 0/1) & Limited / Full range (uColorRange 0/1),
// plus lightweight 4-tap supersampling when downscaling > 1.5x for crisp desktop text.
const char *kFragmentShader = R"(
uniform sampler2D uTexY;
uniform sampler2D uTexU;
uniform sampler2D uTexV;
uniform int uFormat;
uniform int uColorMatrix;
uniform int uColorRange;
uniform vec2 uTexelSize;
uniform float uDownscale;
varying vec2 vTex;

vec3 sampleRgbAt(vec2 uvCoord) {
    if (uFormat == 5) {
        return texture2D(uTexY, uvCoord).rgb;
    }
    float y = texture2D(uTexY, uvCoord).r;
    float u;
    float v;
    if (uFormat == 1 || uFormat == 3) {
        vec2 uv = texture2D(uTexU, uvCoord).rg;
        u = uv.r;
        v = uv.g;
    } else {
        u = texture2D(uTexU, uvCoord).r;
        v = texture2D(uTexV, uvCoord).r;
    }
    float yy;
    float uu = u - (128.0 / 255.0);
    float vv = v - (128.0 / 255.0);
    if (uColorRange == 1) {
        yy = y;
    } else {
        yy = max(0.0, (y - (16.0 / 255.0)) * 1.16438356);
    }
    vec3 rgb;
    if (uColorMatrix == 1) {
        // BT.709
        if (uColorRange == 1) {
            rgb.r = yy + 1.57480000 * vv;
            rgb.g = yy - 0.18732427 * uu - 0.46812427 * vv;
            rgb.b = yy + 1.85560000 * uu;
        } else {
            rgb.r = yy + 1.79274107 * vv;
            rgb.g = yy - 0.21324861 * uu - 0.53290933 * vv;
            rgb.b = yy + 2.11240179 * uu;
        }
    } else {
        // BT.601
        if (uColorRange == 1) {
            rgb.r = yy + 1.40200000 * vv;
            rgb.g = yy - 0.34413629 * uu - 0.71413629 * vv;
            rgb.b = yy + 1.77200000 * uu;
        } else {
            rgb.r = yy + 1.59602678 * vv;
            rgb.g = yy - 0.39176229 * uu - 0.81296764 * vv;
            rgb.b = yy + 2.01723214 * uu;
        }
    }
    return clamp(rgb, 0.0, 1.0);
}

void main() {
    if (uDownscale > 1.5) {
        vec2 o = uTexelSize * (0.35 * min(uDownscale, 3.0));
        vec3 c = 0.25 * (
            sampleRgbAt(vTex + vec2(-o.x, -o.y)) +
            sampleRgbAt(vTex + vec2( o.x, -o.y)) +
            sampleRgbAt(vTex + vec2(-o.x,  o.y)) +
            sampleRgbAt(vTex + vec2( o.x,  o.y))
        );
        gl_FragColor = vec4(c, 1.0);
    } else {
        gl_FragColor = vec4(sampleRgbAt(vTex), 1.0);
    }
}
)";

QString codecLabel(int codecId) {
    switch (codecId) {
    case NYADESK_CODEC_HEVC: return QStringLiteral("H.265");
    case NYADESK_CODEC_AV1: return QStringLiteral("AV1");
    default: return QStringLiteral("H.264");
    }
}

} // namespace

RemoteView::RemoteView(QWidget *parent) : QOpenGLWidget(parent) {
    setFocusPolicy(Qt::StrongFocus);
    setAttribute(Qt::WA_InputMethodEnabled, true);
    setMouseTracking(true);
    setUpdateBehavior(QOpenGLWidget::NoPartialUpdate);
    setMinimumSize(320, 200);

    m_waitingLabel = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "正在连接并等待画面…"), this);
    m_waitingLabel->setAlignment(Qt::AlignCenter);
    m_waitingLabel->setAttribute(Qt::WA_TransparentForMouseEvents);
    m_waitingLabel->setStyleSheet(QStringLiteral(
        "background:transparent;color:#969eaa;font-family:'HarmonyOS Sans SC','HarmonyOS Sans SC Medium','Microsoft YaHei UI',sans-serif;font-size:14px;"));

    m_hudLabel = new QLabel(this);
    m_hudLabel->setAttribute(Qt::WA_TransparentForMouseEvents);
    m_hudLabel->setAlignment(Qt::AlignLeft | Qt::AlignTop);
    m_hudLabel->setStyleSheet(QStringLiteral(
        "background:rgba(14,17,22,205);color:#eef2f7;"
        "border:1px solid rgba(255,255,255,0.10);border-radius:10px;"
        "padding:8px 11px;"
        "font-family:'HarmonyOS Sans SC','HarmonyOS Sans SC Medium','Microsoft YaHei UI',sans-serif;font-size:11px;"));
    m_hudLabel->setVisible(m_overlayVisible);

    m_decodeThread = std::thread(&RemoteView::decodeLoop, this);

    m_mouseFlushTimer.setSingleShot(true);
    m_mouseFlushTimer.setInterval(8);
    connect(&m_mouseFlushTimer, &QTimer::timeout, this, &RemoteView::flushPendingMouseMove);

    m_statsTimer.setInterval(1000);
    connect(&m_statsTimer, &QTimer::timeout, this, [this] {
        // QTimer 在 GUI 线程被渲染/上传阻塞时会把窗口拉长到 1.4s 以上，
        // 若把计数直接当成"每秒帧数"，rx/dec/kbps 都会被等比例放大。
        // 用真实耗时归一，窗口再抖动读数也不会虚高。
        const double statsSecs = qMax(0.001, double(m_statsClock.restart()) / 1000.0);
        const quint64 decoded = m_decodedFramesWindow.exchange(0, std::memory_order_relaxed);
        const quint64 rendered = m_renderedFramesWindow.exchange(0, std::memory_order_relaxed);
        const quint64 decFail = m_decodeFailWindow.exchange(0, std::memory_order_relaxed);
        const quint64 decMaxUs = m_decodeUsMaxWindow.exchange(0, std::memory_order_relaxed);
        const quint64 dropKf = m_dropKfWindow.exchange(0, std::memory_order_relaxed);
        const quint64 dropOvf = m_dropOvfWindow.exchange(0, std::memory_order_relaxed);
        const quint64 dropIdr = m_dropIdrWindow.exchange(0, std::memory_order_relaxed);
        const quint64 rxBytes = m_rxBytesWindow.exchange(0, std::memory_order_relaxed);
        const quint64 rxFrames = m_rxFramesWindow.exchange(0, std::memory_order_relaxed);
        const quint64 idrFrames = m_idrFramesWindow.exchange(0, std::memory_order_relaxed);
        const quint64 lostFrames = m_lostFramesWindow.exchange(0, std::memory_order_relaxed);

        int qLen = 0;
        {
            std::lock_guard<std::mutex> lock(m_queueMutex);
            qLen = static_cast<int>(m_packetQueue.size());
        }
        m_fps = double(decoded) / statsSecs;
        m_renderFps = double(rendered) / statsSecs;
        if (decoded == 0) {
            if (++m_idleDecodeSecs >= 2)
                m_decodeMs.store(0.0, std::memory_order_relaxed);
        } else {
            m_idleDecodeSecs = 0;
        }
        m_kbps = double(rxBytes) * 8.0 / 1000.0 / statsSecs;
        const quint64 totalExpected = rxFrames + lostFrames;
        m_lossPct = totalExpected > 0
                        ? (double(lostFrames) * 100.0 / double(totalExpected))
                        : 0.0;

        if (rxFrames > 0 || lostFrames > 0 || decoded > 0 || decFail > 0) {
            UiPerfSnapshot snap;
            snap.rxFps = double(rxFrames) / statsSecs;
            snap.decFps = m_fps;
            snap.lossPct = m_lossPct;
            snap.lostFrames = lostFrames;
            snap.rxFrames = rxFrames;
            snap.idrCount = idrFrames;
            snap.kbps = m_kbps;
            snap.avgFrameKb = rxFrames > 0 ? (double(rxBytes) / 1024.0 / double(rxFrames)) : 0.0;
            snap.rttMs = m_rttMs;
            snap.decAvgMs = m_decodeMs.load(std::memory_order_relaxed);
            snap.decMaxMs = double(decMaxUs) / 1000.0;
            snap.decFailCount = decFail;
            snap.queueLen = qLen;
            snap.dropKfCount = dropKf;
            snap.dropOvfCount = dropOvf;
            snap.dropIdrCount = dropIdr;
            snap.hwDecode = m_hwDecode.load(std::memory_order_relaxed);
            snap.codec = codecLabel(m_codecId.load(std::memory_order_relaxed));
            snap.resolution = m_sourceSize.isValid()
                                  ? QStringLiteral("%1x%2")
                                        .arg(m_sourceSize.width())
                                        .arg(m_sourceSize.height())
                                  : QString();
            snap.remoteAddr = m_remoteAddr;
            DebugLog::instance()->updateUiPerf(QString::number(m_sessionId.load()), snap);
        }

        refreshHudOverlay();
    });
    m_statsClock.start();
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

    // Release frame references AFTER WGL_NV_DX_interop2 objects are unregistered.
    std::lock_guard<std::mutex> lock(m_frameMutex);
    m_pendingFrame.reset();
    m_activeFrame.reset();
}

#ifdef Q_OS_WIN
void RemoteView::initWglDxInterop() {
    auto loadWgl = []<typename Fn>(const char *name) -> Fn {
        return reinterpret_cast<Fn>(reinterpret_cast<void *>(wglGetProcAddress(name)));
    };
    m_wglDx = std::make_unique<WglDxFns>();
    m_wglDx->openDevice = loadWgl.operator()<WglDxFns::PfnOpenDevice>("wglDXOpenDeviceNV");
    m_wglDx->closeDevice = loadWgl.operator()<WglDxFns::PfnCloseDevice>("wglDXCloseDeviceNV");
    m_wglDx->registerObject =
        loadWgl.operator()<WglDxFns::PfnRegisterObject>("wglDXRegisterObjectNV");
    m_wglDx->unregisterObject =
        loadWgl.operator()<WglDxFns::PfnUnregisterObject>("wglDXUnregisterObjectNV");
    m_wglDx->lockObjects = loadWgl.operator()<WglDxFns::PfnLockObjects>("wglDXLockObjectsNV");
    m_wglDx->unlockObjects = loadWgl.operator()<WglDxFns::PfnUnlockObjects>("wglDXUnlockObjectsNV");
    m_wglDx->swapInterval = loadWgl.operator()<WglDxFns::PfnSwapInterval>("wglSwapIntervalEXT");

    // The zero-copy path shares one ID3D11DeviceContext between the decode thread
    // (ID3D11VideoContext::VideoProcessorBlt) and the GUI thread
    // (wglDXLockObjectsNV). The NVIDIA UMD faults inside nvwgf2umx.dll under that
    // concurrency while a session tears down, so the path is opt-in until the
    // shared immediate context is properly serialised. Falling back to the PBO
    // YUV upload still decodes on the GPU via D3D11VA, only the transfer is CPU.
    const bool enabledByEnv = qEnvironmentVariableIntValue("NYADESK_D3D11_INTEROP") != 0;
    const bool disabledByEnv =
        qEnvironmentVariableIntValue("NYADESK_DISABLE_D3D11_INTEROP") != 0;
    const bool ok = enabledByEnv && !disabledByEnv && m_wglDx->hasDxInterop();
    m_d3d11InteropSupported.store(ok, std::memory_order_release);
    qInfo() << "D3D11 GPU zero-copy interop" << (ok ? "enabled" : "disabled (PBO YUV path)");
}

void RemoteView::cleanupWglDxInterop() {
    if (m_wglDx && m_wglDxDevice) {
        for (auto &kv : m_dxTexMap) {
            if (kv.second.dxObj && m_wglDx->unregisterObject)
                m_wglDx->unregisterObject(m_wglDxDevice, kv.second.dxObj);
            if (kv.second.glTex)
                glDeleteTextures(1, &kv.second.glTex);
        }
        m_dxTexMap.clear();
        if (m_wglDx->closeDevice)
            m_wglDx->closeDevice(m_wglDxDevice);
        m_wglDxDevice = nullptr;
        m_wglDxD3dDevice = nullptr;
    } else {
        for (auto &kv : m_dxTexMap) {
            if (kv.second.glTex)
                glDeleteTextures(1, &kv.second.glTex);
        }
        m_dxTexMap.clear();
    }
    m_zeroCopyActive.store(false, std::memory_order_relaxed);
}

bool RemoteView::prepareD3d11InteropTexture(const YuvFrameData &frame, GLuint &outTex,
                                            void *&outDxObj) {
    if (!m_wglDx || !m_wglDx->hasDxInterop() || !frame.d3d11Device || !frame.d3d11Texture)
        return false;

    if (m_wglDxDevice && m_wglDxD3dDevice != frame.d3d11Device)
        cleanupWglDxInterop();

    if (!m_wglDxDevice) {
        m_wglDxDevice = m_wglDx->openDevice(frame.d3d11Device);
        if (!m_wglDxDevice) {
            qWarning() << "WGL_NV_DX_interop2 wglDXOpenDeviceNV failed; falling back to PBO YUV";
            m_d3d11InteropSupported.store(false, std::memory_order_release);
            return false;
        }
        m_wglDxD3dDevice = frame.d3d11Device;
    }

    auto it = m_dxTexMap.find(frame.d3d11Texture);
    if (it == m_dxTexMap.end()) {
        // Evict stale registrations if resolution changed (more than 4 textures).
        if (m_dxTexMap.size() >= 4) {
            for (auto &kv : m_dxTexMap) {
                if (kv.second.dxObj)
                    m_wglDx->unregisterObject(m_wglDxDevice, kv.second.dxObj);
                if (kv.second.glTex)
                    glDeleteTextures(1, &kv.second.glTex);
            }
            m_dxTexMap.clear();
        }
        GLuint glTex = 0;
        glGenTextures(1, &glTex);
        glBindTexture(GL_TEXTURE_2D, glTex);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glBindTexture(GL_TEXTURE_2D, 0);

        HANDLE dxObj = m_wglDx->registerObject(m_wglDxDevice, frame.d3d11Texture, glTex,
                                               GL_TEXTURE_2D, WGL_ACCESS_READ_ONLY_NV);
        if (!dxObj) {
            glDeleteTextures(1, &glTex);
            qWarning() << "WGL_NV_DX_interop2 wglDXRegisterObjectNV failed; falling back to PBO YUV";
            cleanupWglDxInterop();
            m_d3d11InteropSupported.store(false, std::memory_order_release);
            return false;
        }
        it = m_dxTexMap.emplace(frame.d3d11Texture, RegisteredDxTex{glTex, dxObj}).first;
    }
    outTex = it->second.glTex;
    outDxObj = it->second.dxObj;
    m_zeroCopyActive.store(true, std::memory_order_relaxed);
    return true;
}
#endif

void RemoteView::applySwapInterval() {
    m_vsyncDirty = false;
#ifdef Q_OS_WIN
    if (m_wglDx && m_wglDx->swapInterval)
        m_wglDx->swapInterval(m_vsyncEnabled ? 1 : 0);
#endif
}

void RemoteView::destroyGlResources() {
#ifdef Q_OS_WIN
    cleanupWglDxInterop();
#endif
    if (m_vbo) { glDeleteBuffers(1, &m_vbo); m_vbo = 0; }
    for (int i = 0; i < 2; ++i) {
        if (m_pbo[i]) { glDeleteBuffers(1, &m_pbo[i]); m_pbo[i] = 0; }
        m_pboSize[i] = 0;
    }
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

#ifdef Q_OS_WIN
    initWglDxInterop();
#endif
    applySwapInterval();

    m_program = std::make_unique<QOpenGLShaderProgram>();
    const bool ok = m_program->addShaderFromSourceCode(QOpenGLShader::Vertex, kVertexShader) &&
                    m_program->addShaderFromSourceCode(QOpenGLShader::Fragment, kFragmentShader) &&
                    m_program->link();
    if (!ok) {
        const QString log = m_program->log();
        qWarning() << "RemoteView GL shader link failed:" << log;
        DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("ERR"),
                                     QStringLiteral("OpenGL shader init failed: %1").arg(log));
        m_program.reset();
        if (m_waitingLabel) {
            m_waitingLabel->setText(
                I18n::tr("OpenGL 渲染初始化失败，请更新显卡驱动或切换渲染模式"));
            m_waitingLabel->show();
        }
        return;
    }

    // Cache shader locations once (avoid per-frame string hash lookups).
    m_locPos = m_program->attributeLocation("aPos");
    m_locTex = m_program->attributeLocation("aTex");
    m_locTexY = m_program->uniformLocation("uTexY");
    m_locTexU = m_program->uniformLocation("uTexU");
    m_locTexV = m_program->uniformLocation("uTexV");
    m_locFormat = m_program->uniformLocation("uFormat");
    m_locColorMatrix = m_program->uniformLocation("uColorMatrix");
    m_locColorRange = m_program->uniformLocation("uColorRange");
    m_locTexelSize = m_program->uniformLocation("uTexelSize");
    m_locDownscale = m_program->uniformLocation("uDownscale");

    // Static interleaved quad VBO: [pos.x, pos.y, tex.u, tex.v] * 4
    static constexpr GLfloat kQuadVerts[16] = {
        -1.0f, -1.0f, 0.0f, 1.0f,
         1.0f, -1.0f, 1.0f, 1.0f,
        -1.0f,  1.0f, 0.0f, 0.0f,
         1.0f,  1.0f, 1.0f, 0.0f,
    };
    glGenBuffers(1, &m_vbo);
    glBindBuffer(GL_ARRAY_BUFFER, m_vbo);
    glBufferData(GL_ARRAY_BUFFER, sizeof(kQuadVerts), kQuadVerts, GL_STATIC_DRAW);
    glBindBuffer(GL_ARRAY_BUFFER, 0);

    // Double-buffered PBOs for asynchronous CPU -> GPU texture upload.
    glGenBuffers(2, m_pbo);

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
    if (!m_glReady || !frame.data || frame.len == 0 || frame.width == 0 || frame.height == 0)
        return;

    const bool realloc = (m_texWidth != frame.width || m_texHeight != frame.height ||
                          m_texFormat != frame.format);
    const uint32_t w = frame.width;
    const uint32_t h = frame.height;
    const uint32_t cw = (w + 1) / 2;
    const uint32_t ch = (h + 1) / 2;

    // Bounds verification prevents any out-of-bounds GPU texture reads (including odd-width NV12).
    const size_t yStride = frame.yStride;
    const size_t uvStride = frame.uvStride;
    if (yStride == 0 || yStride * h > frame.len)
        return;

    // Upload the entire contiguous YUV buffer into the ping-pong PBO asynchronously.
    m_pboIndex = (m_pboIndex + 1) & 1;
    const GLuint pbo = m_pbo[m_pboIndex];
    const bool usePbo = (pbo != 0);
    if (usePbo) {
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, pbo);
        // Orphan previous storage to avoid implicit driver synchronization stalls.
        glBufferData(GL_PIXEL_UNPACK_BUFFER, GLsizeiptr(frame.len), nullptr, GL_STREAM_DRAW);
        glBufferSubData(GL_PIXEL_UNPACK_BUFFER, 0, GLsizeiptr(frame.len), frame.data);
        m_pboSize[m_pboIndex] = frame.len;
    }

    auto ptrAt = [&](size_t byteOffset) -> const void * {
        return usePbo ? reinterpret_cast<const void *>(byteOffset)
                      : static_cast<const void *>(frame.data + byteOffset);
    };

    glPixelStorei(GL_UNPACK_ALIGNMENT, 1);

    if (frame.format == NYADESK_PIXFMT_P010) {
        if (yStride < size_t(w) * 2 || uvStride < size_t(cw) * 4 ||
            size_t(frame.uvOffset) + uvStride * ch > frame.len) {
            if (usePbo) glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
            return;
        }
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, m_texY);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(yStride / 2));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R16, GLsizei(w), GLsizei(h), 0, GL_RED,
                         GL_UNSIGNED_SHORT, ptrAt(0));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(w), GLsizei(h), GL_RED,
                            GL_UNSIGNED_SHORT, ptrAt(0));
        }

        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, m_texU);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(uvStride / 4));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RG16, GLsizei(cw), GLsizei(ch), 0, GL_RG,
                         GL_UNSIGNED_SHORT, ptrAt(frame.uvOffset));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(cw), GLsizei(ch), GL_RG,
                            GL_UNSIGNED_SHORT, ptrAt(frame.uvOffset));
        }
    } else if (frame.format == NYADESK_PIXFMT_NV12) {
        if (yStride < w || uvStride < size_t(cw) * 2 ||
            size_t(frame.uvOffset) + uvStride * ch > frame.len) {
            if (usePbo) glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
            return;
        }
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, m_texY);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(yStride));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(w), GLsizei(h), 0, GL_RED,
                         GL_UNSIGNED_BYTE, ptrAt(0));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(w), GLsizei(h), GL_RED,
                            GL_UNSIGNED_BYTE, ptrAt(0));
        }

        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, m_texU);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(uvStride / 2));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RG8, GLsizei(cw), GLsizei(ch), 0, GL_RG,
                         GL_UNSIGNED_BYTE, ptrAt(frame.uvOffset));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(cw), GLsizei(ch), GL_RG,
                            GL_UNSIGNED_BYTE, ptrAt(frame.uvOffset));
        }
    } else {
        // I420 (cw x ch) or YUV444 (w x h)
        const bool is444 = (frame.format == NYADESK_PIXFMT_YUV444);
        const uint32_t planeW = is444 ? w : cw;
        const uint32_t planeH = is444 ? h : ch;
        if (yStride < w || uvStride < planeW ||
            size_t(frame.uvOffset) + uvStride * planeH > frame.len ||
            size_t(frame.vOffset) + uvStride * planeH > frame.len) {
            if (usePbo) glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);
            return;
        }

        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, m_texY);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(yStride));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(w), GLsizei(h), 0, GL_RED,
                         GL_UNSIGNED_BYTE, ptrAt(0));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(w), GLsizei(h), GL_RED,
                            GL_UNSIGNED_BYTE, ptrAt(0));
        }

        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, m_texU);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(uvStride));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(planeW), GLsizei(planeH), 0, GL_RED,
                         GL_UNSIGNED_BYTE, ptrAt(frame.uvOffset));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(planeW), GLsizei(planeH), GL_RED,
                            GL_UNSIGNED_BYTE, ptrAt(frame.uvOffset));
        }

        glActiveTexture(GL_TEXTURE2);
        glBindTexture(GL_TEXTURE_2D, m_texV);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, GLint(uvStride));
        if (realloc) {
            glTexImage2D(GL_TEXTURE_2D, 0, GL_R8, GLsizei(planeW), GLsizei(planeH), 0, GL_RED,
                         GL_UNSIGNED_BYTE, ptrAt(frame.vOffset));
        } else {
            glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, GLsizei(planeW), GLsizei(planeH), GL_RED,
                            GL_UNSIGNED_BYTE, ptrAt(frame.vOffset));
        }
    }

    glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
    if (usePbo)
        glBindBuffer(GL_PIXEL_UNPACK_BUFFER, 0);

    m_texWidth = w;
    m_texHeight = h;
    m_texFormat = frame.format;
    m_zeroCopyActive.store(false, std::memory_order_relaxed);
}

void RemoteView::paintGL() {
    m_updatePending.store(false, std::memory_order_release);
    if (m_vsyncDirty)
        applySwapInterval();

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
        if (frameToUpload->format != NYADESK_PIXFMT_D3D11_RGBA) {
            uploadTextures(*frameToUpload);
        } else {
            m_texWidth = frameToUpload->width;
            m_texHeight = frameToUpload->height;
            m_texFormat = frameToUpload->format;
        }
        if (frameToUpload->rxSteadyUs > 0) {
            const double pipeMs = double(steadyNowUs() - frameToUpload->rxSteadyUs) / 1000.0;
            const double prev = m_pipelineMs.load(std::memory_order_relaxed);
            m_pipelineMs.store(prev <= 0.0 ? pipeMs : (prev * 0.8 + pipeMs * 0.2),
                               std::memory_order_relaxed);
        }
        m_renderedFramesWindow.fetch_add(1, std::memory_order_relaxed);
    }

    glClearColor(0.05f, 0.06f, 0.08f, 1.0f);
    glClear(GL_COLOR_BUFFER_BIT);

    if (m_glReady && m_program && m_activeFrame && m_texWidth > 0 && m_texHeight > 0) {
        GLuint drawTexY = m_texY;
        int drawFormat = int(m_texFormat);
#ifdef Q_OS_WIN
        HANDLE lockedDxObj = nullptr;
        if (m_activeFrame->format == NYADESK_PIXFMT_D3D11_RGBA) {
            void *dxObj = nullptr;
            GLuint dxGlTex = 0;
            if (prepareD3d11InteropTexture(*m_activeFrame, dxGlTex, dxObj) &&
                m_wglDx->lockObjects(m_wglDxDevice, 1, &dxObj)) {
                drawTexY = dxGlTex;
                lockedDxObj = dxObj;
                drawFormat = NYADESK_PIXFMT_D3D11_RGBA;
            } else {
                // Interop failed at lock time: drop back to PBO YUV on next frame.
                m_d3d11InteropSupported.store(false, std::memory_order_release);
                return;
            }
        }
#endif

        const QRect dst = imageRect();
        const qreal dpr = devicePixelRatioF();
        const int vx = qRound(dst.x() * dpr);
        const int vy = qRound((height() - (dst.y() + dst.height())) * dpr);
        const int vw = qMax(1, qRound(dst.width() * dpr));
        const int vh = qMax(1, qRound(dst.height() * dpr));
        glViewport(vx, vy, vw, vh);

        const float downscale =
            qMax(float(m_texWidth) / float(vw), float(m_texHeight) / float(vh));

        m_program->bind();
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, drawTexY);
        if (drawFormat != NYADESK_PIXFMT_D3D11_RGBA) {
            glActiveTexture(GL_TEXTURE1);
            glBindTexture(GL_TEXTURE_2D, m_texU);
            glActiveTexture(GL_TEXTURE2);
            glBindTexture(GL_TEXTURE_2D, m_texV);
        }

        m_program->setUniformValue(m_locTexY, 0);
        m_program->setUniformValue(m_locTexU, 1);
        m_program->setUniformValue(m_locTexV, 2);
        m_program->setUniformValue(m_locFormat, drawFormat);
        m_program->setUniformValue(m_locColorMatrix, int(m_activeFrame->colorMatrix));
        m_program->setUniformValue(m_locColorRange, int(m_activeFrame->colorRange));
        m_program->setUniformValue(m_locTexelSize,
                                   QVector2D(1.0f / float(m_texWidth), 1.0f / float(m_texHeight)));
        m_program->setUniformValue(m_locDownscale, downscale);

        glBindBuffer(GL_ARRAY_BUFFER, m_vbo);
        m_program->enableAttributeArray(m_locPos);
        m_program->enableAttributeArray(m_locTex);
        m_program->setAttributeBuffer(m_locPos, GL_FLOAT, 0, 2, 4 * sizeof(GLfloat));
        m_program->setAttributeBuffer(m_locTex, GL_FLOAT, 2 * sizeof(GLfloat), 2,
                                      4 * sizeof(GLfloat));
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        m_program->disableAttributeArray(m_locPos);
        m_program->disableAttributeArray(m_locTex);
        glBindBuffer(GL_ARRAY_BUFFER, 0);
        m_program->release();

        glActiveTexture(GL_TEXTURE2);
        glBindTexture(GL_TEXTURE_2D, 0);
        glActiveTexture(GL_TEXTURE1);
        glBindTexture(GL_TEXTURE_2D, 0);
        glActiveTexture(GL_TEXTURE0);
        glBindTexture(GL_TEXTURE_2D, 0);
        glPixelStorei(GL_UNPACK_ALIGNMENT, 4);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, 0);
        glViewport(0, 0, qRound(width() * dpr), qRound(height() * dpr));

#ifdef Q_OS_WIN
        if (lockedDxObj && m_wglDx && m_wglDxDevice)
            m_wglDx->unlockObjects(m_wglDxDevice, 1, &lockedDxObj);
#endif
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

void RemoteView::requestIdrThrottled() {
    const qint64 now = steadyNowUs();
    bool shouldEmit = false;
    {
        std::lock_guard<std::mutex> lock(m_queueMutex);
        if (m_lastIdrRequestUs == 0 || (now - m_lastIdrRequestUs) >= kIdrCooldownUs) {
            m_lastIdrRequestUs = now;
            shouldEmit = true;
        }
    }
    if (shouldEmit) {
        QMetaObject::invokeMethod(
            this, [this] { emit idrRecoveryNeeded(); }, Qt::QueuedConnection);
    }
}

void RemoteView::decodeLoop() {
    NyadeskDecoder *decoder = nyadesk_decoder_create();
    quint64 decodedTotal = 0;
    quint64 decodeErrTotal = 0;
    int consecutiveFailures = 0;

    for (;;) {
        VideoPacket pkt;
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
        if (!decoder || pkt.nalLength <= 0)
            continue;

        if (m_flushRequested.exchange(false, std::memory_order_acq_rel)) {
            nyadesk_decoder_flush(decoder);
            consecutiveFailures = 0;
        }

        const uint32_t preferD3d11 =
            m_d3d11InteropSupported.load(std::memory_order_acquire) ? 1u : 0u;
        const auto t0 = std::chrono::steady_clock::now();
        NyadeskYuvFrameEx raw{};
        const int rc = nyadesk_decoder_decode_yuv_ex(
            decoder, pkt.nalData(), static_cast<size_t>(pkt.nalLength), pkt.codecId(),
            pkt.colorFlags(), preferD3d11, &raw);
        const auto t1 = std::chrono::steady_clock::now();

        const bool hasFrame = (rc == 0) && (raw.data != nullptr || raw.gpu_frame != nullptr);
        if (!hasFrame) {
            if (rc != 1) {
                m_decodeFailWindow.fetch_add(1, std::memory_order_relaxed);
                ++consecutiveFailures;
                ++decodeErrTotal;
                if (decodeErrTotal == 1 || decodeErrTotal % 50 == 0) {
                    const char *err = nyadesk_core_last_error();
                    DebugLog::instance()->append(
                        QStringLiteral("UI"), QStringLiteral("ERR"),
                        QStringLiteral("video decode error #%1 (rc=%2, codec=%3, bytes=%4): %5")
                            .arg(decodeErrTotal)
                            .arg(rc)
                            .arg(pkt.codecId())
                            .arg(pkt.nalLength)
                            .arg(err ? QString::fromUtf8(err) : QStringLiteral("unknown")));
                }
                // Recoverable stream error (rc == 2) or repeated failure: flush & ask host for IDR.
                if (rc == 2 || consecutiveFailures >= 3) {
                    nyadesk_decoder_flush(decoder);
                    {
                        std::lock_guard<std::mutex> lock(m_queueMutex);
                        m_awaitingIdr = true;
                    }
                    requestIdrThrottled();
                    consecutiveFailures = 0;
                }
            }
            continue;
        }

        consecutiveFailures = 0;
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
        yuv->colorMatrix = raw.color_matrix;
        yuv->colorRange = raw.color_range;
        yuv->d3d11Device = raw.d3d11_device;
        yuv->d3d11Texture = raw.d3d11_texture;
        yuv->d3d11Slice = raw.d3d11_slice;
        yuv->gpuFrame = raw.gpu_frame;
        yuv->screen = pkt.screen;
        yuv->rxSteadyUs = pkt.rxSteadyUs;
        yuv->hostPtsUs = pkt.ptsUs;

        if (decodedTotal++ == 0) {
            qInfo() << "first decoded frame" << yuv->width << "x" << yuv->height
                    << "fmt" << yuv->format
                    << "backend" << nyadesk_decoder_hw_backend(decoder)
                    << "codec" << codecLabel(m_codecId.load())
                    << "color(bt709=" << yuv->colorMatrix << ",full=" << yuv->colorRange << ")";
        }

        {
            std::lock_guard<std::mutex> lock(m_frameMutex);
            m_pendingFrame = std::move(yuv);
            m_frameDirty = true;
        }
        if (!m_updatePending.exchange(true, std::memory_order_acq_rel)) {
            QMetaObject::invokeMethod(this, QOverload<>::of(&QWidget::update),
                                      Qt::QueuedConnection);
        }
    }

    if (decoder)
        nyadesk_decoder_destroy(decoder);
}

void RemoteView::setSessionId(quint64 id) {
    m_sessionId.store(id, std::memory_order_release);
}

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

void RemoteView::setVsyncEnabled(bool enabled) {
    if (m_vsyncEnabled == enabled)
        return;
    m_vsyncEnabled = enabled;
    m_vsyncDirty = true;
    update();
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

void RemoteView::clear() {
    m_mouseFlushTimer.stop();
    m_hasPendingMousePos = false;
    m_wheelAccumX = 0;
    m_wheelAccumY = 0;
    m_updatePending.store(false, std::memory_order_release);
    m_flushRequested.store(true, std::memory_order_release);
    {
        std::lock_guard<std::mutex> lock(m_queueMutex);
        m_packetQueue.clear();
        m_awaitingIdr = false;
        m_hasSeq = false;
        m_lastSeq = 0;
        m_lastIdrRequestUs = 0;
    }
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

void RemoteView::setTransport(const QString &transport) {
    if (!transport.isEmpty())
        m_transport = transport;
}

void RemoteView::setRemoteAddr(const QString &addr) {
    if (!addr.isEmpty() && addr != m_remoteAddr) {
        // The transport can change mid-session (relay -> direct); keep a record
        // of exactly when and to what.
        qInfo().noquote() << QStringLiteral("[net-route] remote addr %1 -> %2")
                                 .arg(m_remoteAddr.isEmpty() ? QStringLiteral("(none)")
                                                             : m_remoteAddr,
                                      addr);
        m_remoteAddr = addr;
    }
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

void RemoteView::saveScreenshotAsync(const QString &filePath) {
    QImage img = grabFramebuffer();
    if (img.isNull()) {
        emit screenshotSaved(filePath, false);
        return;
    }
    // Encode PNG & write file on a detached worker thread so GUI never freezes.
    QPointer<RemoteView> self(this);
    std::thread([self, img = std::move(img), filePath] {
        const bool ok = img.save(filePath, "PNG");
        if (self) {
            QMetaObject::invokeMethod(
                self, [self, filePath, ok] {
                    if (self)
                        emit self->screenshotSaved(filePath, ok);
                },
                Qt::QueuedConnection);
        }
    }).detach();
}

bool RemoteView::saveScreenshot(const QString &filePath) {
    return grabFramebuffer().save(filePath, "PNG");
}

void RemoteView::enqueueVideoPacket(VideoPacket &&pkt) {
    if (pkt.nalLength <= 0)
        return;

    // Validate session_id to drop stale packets from closed/previous sessions.
    const quint64 expectedSid = m_sessionId.load(std::memory_order_acquire);
    if (expectedSid == 0 || pkt.sessionId != expectedSid)
        return;

    const qint64 nowUs = steadyNowUs();
    // Media IO 线程建包时已打点；旧路径若漏打则在此补一个，保证队列始终有时间基准。
    if (pkt.rxSteadyUs <= 0)
        pkt.rxSteadyUs = nowUs;
    qint64 expectedStart = 0;
    m_sessionStartUs.compare_exchange_strong(expectedStart, nowUs, std::memory_order_acq_rel);

    const bool keyframe = pkt.keyframe();
    const quint64 seq = pkt.seq;
    bool requestIdr = false;
    bool notifyDecode = false;

    m_rxFramesWindow.fetch_add(1, std::memory_order_relaxed);
    m_rxBytesWindow.fetch_add(quint64(pkt.buffer.size()), std::memory_order_relaxed);
    if (keyframe)
        m_idrFramesWindow.fetch_add(1, std::memory_order_relaxed);

    {
        std::lock_guard<std::mutex> lock(m_queueMutex);
        if (m_hasSeq && seq <= m_lastSeq)
            return;
        if (m_hasSeq && seq > m_lastSeq + 1 && seq - m_lastSeq < 1000) {
            const quint64 gap = seq - m_lastSeq - 1;
            m_lostFramesWindow.fetch_add(gap, std::memory_order_relaxed);
            if (!keyframe) {
                m_awaitingIdr = true;
                requestIdr = true;
            }
        }
        m_lastSeq = seq;
        m_hasSeq = true;

        if (keyframe) {
            if (m_awaitingIdr) {
                m_awaitingIdr = false;
                m_flushRequested.store(true, std::memory_order_release);
            }
        }

        if (m_awaitingIdr && !keyframe) {
            // 参考链已断，非关键帧解了也是花屏/报错，丢弃但单独计数，不污染溢出读数。
            m_dropIdrWindow.fetch_add(1, std::memory_order_relaxed);
            requestIdr = true;
        } else if (keyframe && !m_packetQueue.empty()) {
            // Fresh IDR supersedes all queued older frames immediately.
            m_dropKfWindow.fetch_add(static_cast<quint64>(m_packetQueue.size()),
                                     std::memory_order_relaxed);
            m_packetQueue.clear();
            m_packetQueue.push_back(std::move(pkt));
            notifyDecode = true;
        } else if (m_packetQueue.size() >= kMaxPendingPackets ||
                   (!m_packetQueue.empty() &&
                    nowUs - m_packetQueue.front().rxSteadyUs > kMaxQueueLatencyUs)) {
            // 积压超过 100ms（或撞到 32 帧硬上限）：画面已经"过期"，继续解只会越拖越久。
            // 整队丢弃并请求 IDR，用一次关键帧换回低延迟。
            m_dropOvfWindow.fetch_add(static_cast<quint64>(m_packetQueue.size()) + 1,
                                      std::memory_order_relaxed);
            m_packetQueue.clear();
            m_awaitingIdr = true;
            requestIdr = true;
        } else {
            m_packetQueue.push_back(std::move(pkt));
            notifyDecode = true;
        }
    }

    if (notifyDecode)
        m_queueCv.notify_one();
    if (requestIdr)
        requestIdrThrottled();
}

QRect RemoteView::imageRect() const {
    if (!m_sourceSize.isValid() || m_sourceSize.isEmpty())
        return rect();
    if (m_scaleMode == ScaleMode::ActualSize) {
        // Divide physical remote pixels by local DPR for true 1:1 physical pixel mapping.
        const qreal dpr = qMax<qreal>(1.0, devicePixelRatioF());
        const QSize logicalSource(qMax(1, qRound(m_sourceSize.width() / dpr)),
                                  qMax(1, qRound(m_sourceSize.height() / dpr)));
        const int x = (width() - logicalSource.width()) / 2 + qRound(m_panOffset.x());
        const int y = (height() - logicalSource.height()) / 2 + qRound(m_panOffset.y());
        return QRect(QPoint(x, y), logicalSource);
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
    const qint64 startUs = m_sessionStartUs.load(std::memory_order_acquire);
    const qint64 secs = startUs > 0 ? qMax<qint64>(0, (steadyNowUs() - startUs) / 1'000'000) : 0;
    lines << QStringLiteral("%1:%2:%3")
                 .arg(secs / 3600, 2, 10, QLatin1Char('0'))
                 .arg((secs / 60) % 60, 2, 10, QLatin1Char('0'))
                 .arg(secs % 60, 2, 10, QLatin1Char('0'));
    lines << (m_transport == QLatin1String("relay") ? I18n::tr("中继") : QStringLiteral("UDP P2P"));
    lines << QStringLiteral("%1/%2 fps").arg(qRound(m_fps)).arg(qRound(m_renderFps));
    if (m_kbps >= 1000.0)
        lines << QStringLiteral("%1 Mbps").arg(m_kbps / 1000.0, 0, 'f', 1);
    else
        lines << QStringLiteral("%1 Kbps").arg(m_kbps, 0, 'f', 1);
    lines << (m_rttMs >= 0.0 ? QStringLiteral("%1 ms").arg(qRound(m_rttMs))
                             : QStringLiteral("-- ms"));
    const double decMs = m_decodeMs.load(std::memory_order_relaxed);
    const double pipeMs = m_pipelineMs.load(std::memory_order_relaxed);
    lines << QStringLiteral("%1 ms dec (%2 ms rx→gpu)")
                 .arg(decMs, 0, 'f', 1)
                 .arg(pipeMs, 0, 'f', 1);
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
    const QString codecName = codecLabel(m_codecId.load(std::memory_order_relaxed));
    const QString hwTag =
        m_hwDecode.load(std::memory_order_relaxed)
            ? (m_zeroCopyActive.load(std::memory_order_relaxed) ? I18n::tr("硬解·零拷贝")
                                                                : I18n::tr("硬解"))
            : I18n::tr("软解");
    lines << QStringLiteral("%1 %2").arg(hwTag, codecName);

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
