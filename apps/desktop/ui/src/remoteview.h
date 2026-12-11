#pragma once

#include <atomic>
#include <condition_variable>
#include <deque>
#include <memory>
#include <mutex>
#include <thread>
#include <unordered_map>

#include <QElapsedTimer>
#include <QJsonObject>
#include <QOpenGLFunctions>
#include <QOpenGLShaderProgram>
#include <QOpenGLWidget>
#include <QPointF>
#include <QSet>
#include <QSize>
#include <QString>
#include <QTimer>

#include "netclient.h"

struct NyadeskDecoder;
class QInputMethodEvent;
class QLabel;

struct YuvFrameData {
    uint8_t *data = nullptr;
    size_t len = 0;
    uint32_t width = 0;
    uint32_t height = 0;
    uint32_t yStride = 0;
    uint32_t uvStride = 0;
    uint32_t format = 0;      // NYADESK_PIXFMT_* (1..5)
    uint32_t uvOffset = 0;
    uint32_t vOffset = 0;
    uint32_t colorMatrix = 0; // 0 = BT.601, 1 = BT.709
    uint32_t colorRange = 0;  // 0 = Limited, 1 = Full
    void *d3d11Device = nullptr;
    void *d3d11Texture = nullptr;
    uint32_t d3d11Slice = 0;
    void *gpuFrame = nullptr; // Owned by Rust; freed via nyadesk_gpu_frame_release
    uint8_t screen = 0;
    qint64 rxSteadyUs = 0;
    quint64 hostPtsUs = 0;

    ~YuvFrameData();
    YuvFrameData() = default;
    YuvFrameData(const YuvFrameData &) = delete;
    YuvFrameData &operator=(const YuvFrameData &) = delete;
};

// RemoteView decodes H.264/HEVC/AV1 access units on a dedicated background
// thread and renders them via WGL_NV_DX_interop2 D3D11 zero-copy (when
// available) or double-PBO async YUV upload + BT.601/BT.709 GPU shader.
class RemoteView : public QOpenGLWidget, protected QOpenGLFunctions {
    Q_OBJECT

public:
    enum class ScaleMode { Fit, ActualSize };
    enum class MouseMode { Smart, Remote, Local };

    explicit RemoteView(QWidget *parent = nullptr);
    ~RemoteView() override;

    void setSessionId(quint64 id);
    void setControlEnabled(bool enabled);
    bool controlEnabled() const { return m_controlEnabled; }
    void clear();

    void setStatistics(double rttMs, bool showOverlay);
    void setTransport(const QString &transport);
    void setRemoteAddr(const QString &addr);
    void setOverlayVisible(bool visible);
    bool overlayVisible() const { return m_overlayVisible; }

    void setScaleMode(ScaleMode mode);
    ScaleMode scaleMode() const { return m_scaleMode; }

    void setMouseMode(MouseMode mode);
    MouseMode mouseMode() const { return m_mouseMode; }

    void setVsyncEnabled(bool enabled);
    bool vsyncEnabled() const { return m_vsyncEnabled; }

    void setSendSystemKeys(bool enabled);
    bool sendSystemKeys() const { return m_sendSystemKeys; }

    void setQualityTag(const QString &tag);
    void sendKeyCombo(const QList<quint16> &hidCodes);
    // Asynchronous PNG save (grabs framebuffer fast, encodes PNG on worker thread).
    void saveScreenshotAsync(const QString &filePath);
    bool saveScreenshot(const QString &filePath);

    // Thread-safe entry point called directly from NetClient's Media IO thread.
    void enqueueVideoPacket(VideoPacket &&pkt);

    double currentRttMs() const { return m_rttMs; }
    double currentFps() const { return m_fps; }
    double currentRenderFps() const { return m_renderFps; }
    int decodedCodecId() const { return m_codecId.load(std::memory_order_relaxed); }
    QSize sourceSize() const { return m_sourceSize; }
    // The rectangle the video is actually drawn into (letterboxed when the
    // aspect ratio differs), in widget coordinates.
    QRect videoRect() const { return imageRect(); }

public slots:
    // Legacy compatibility slot: payload = 30-byte frame header + Annex-B access unit.

signals:
    void inputEvent(const QJsonObject &event);
    void escapePressed();
    void fullscreenShortcut();
    void nextScreenShortcut();
    void miniWindowShortcut();
    void viewOnlyShortcut();
    void toggleFloatBallShortcut();
    void screenChanged(int screenIndex);
    void sourceSizeChanged(const QSize &size);
    void idrRecoveryNeeded();
    void screenshotSaved(const QString &filePath, bool ok);

protected:
    void initializeGL() override;
    void resizeGL(int w, int h) override;
    void paintGL() override;
    void resizeEvent(QResizeEvent *event) override;

    bool event(QEvent *e) override;
    void focusInEvent(QFocusEvent *event) override;
    void focusOutEvent(QFocusEvent *event) override;
    void mouseMoveEvent(QMouseEvent *event) override;
    void mousePressEvent(QMouseEvent *event) override;
    void mouseReleaseEvent(QMouseEvent *event) override;
    void wheelEvent(QWheelEvent *event) override;
    void keyPressEvent(QKeyEvent *event) override;
    void keyReleaseEvent(QKeyEvent *event) override;
    void inputMethodEvent(QInputMethodEvent *event) override;

private:
    void installKeyboardHook();
    void uninstallKeyboardHook();
    void emitHidKey(quint16 code, bool down);
    void releaseHeldInput();
#ifdef Q_OS_WIN
    bool handleLowLevelKey(unsigned long msg, unsigned long vkCode,
                           unsigned long scanCode, unsigned long flags);
    static long long __stdcall lowLevelKeyboardProc(int nCode,
                                                    unsigned long long wParam,
                                                    long long lParam);
#endif
    void decodeLoop();
    void requestIdrThrottled();
    void uploadTextures(const YuvFrameData &frame);
    void destroyGlResources();
    void applySwapInterval();

#ifdef Q_OS_WIN
    void initWglDxInterop();
    void cleanupWglDxInterop();
    bool prepareD3d11InteropTexture(const YuvFrameData &frame, GLuint &outTex, void *&outDxObj);
#endif

    QRect imageRect() const;
    bool sendMouseMove(const QPointF &pos);
    void flushPendingMouseMove();
    void sendButton(QMouseEvent *event, bool down);
    void refreshHudOverlay();
    void positionOverlays();
    void applyCursorMode();

    // Native child overlays (avoids QPainter-over-OpenGL glyph corruption)
    QLabel *m_hudLabel = nullptr;
    QLabel *m_waitingLabel = nullptr;

    // Decode worker state
    std::thread m_decodeThread;
    std::mutex m_queueMutex;
    std::condition_variable m_queueCv;
    std::deque<VideoPacket> m_packetQueue;
    bool m_stopping = false;
    std::atomic<bool> m_flushRequested{false};

    // Sequence/loss tracking (guarded by m_queueMutex so Media IO & GUI stay race-free)
    quint64 m_lastSeq = 0;
    bool m_hasSeq = false;
    bool m_awaitingIdr = false;
    qint64 m_lastIdrRequestUs = 0;

    std::mutex m_frameMutex;
    std::shared_ptr<YuvFrameData> m_pendingFrame;
    std::shared_ptr<YuvFrameData> m_activeFrame;
    bool m_frameDirty = false;

    // OpenGL resources (GUI thread only)
    bool m_glReady = false;
    std::unique_ptr<QOpenGLShaderProgram> m_program;
    GLuint m_vbo = 0;
    GLuint m_texY = 0;
    GLuint m_texU = 0;
    GLuint m_texV = 0;
    GLuint m_pbo[2] = {0, 0};
    int m_pboIndex = 0;
    size_t m_pboSize[2] = {0, 0};
    uint32_t m_texWidth = 0;
    uint32_t m_texHeight = 0;
    uint32_t m_texFormat = 0;
    int m_locPos = -1;
    int m_locTex = -1;
    int m_locTexY = -1;
    int m_locTexU = -1;
    int m_locTexV = -1;
    int m_locFormat = -1;
    int m_locColorMatrix = -1;
    int m_locColorRange = -1;
    int m_locTexelSize = -1;
    int m_locDownscale = -1;

    bool m_vsyncEnabled = false;
    bool m_vsyncDirty = true;

    // D3D11 -> OpenGL zero-copy interop state (GUI thread only except atomic toggle)
    std::atomic<bool> m_d3d11InteropSupported{false};
#ifdef Q_OS_WIN
    struct WglDxFns;
    std::unique_ptr<WglDxFns> m_wglDx;
    void *m_wglDxDevice = nullptr;
    void *m_wglDxD3dDevice = nullptr;
    struct RegisteredDxTex {
        GLuint glTex = 0;
        void *dxObj = nullptr;
    };
    std::unordered_map<void *, RegisteredDxTex> m_dxTexMap;
#endif

    // Decoder & render telemetry (updated atomically across Media IO / Decode / GUI threads)
    std::atomic<bool> m_updatePending{false};
    std::atomic<bool> m_hwDecode{false};
    std::atomic<int> m_codecId{0}; // 0 = no decoded frame yet, 1 = H.264, 2 = H.265, 3 = AV1
    std::atomic<double> m_decodeMs{0.0};
    std::atomic<double> m_pipelineMs{0.0};
    std::atomic<quint64> m_decodeUsMaxWindow{0};
    std::atomic<quint64> m_decodedFramesWindow{0};
    std::atomic<quint64> m_renderedFramesWindow{0};
    std::atomic<quint64> m_decodeFailWindow{0};
    std::atomic<quint64> m_dropKfWindow{0};
    std::atomic<quint64> m_dropOvfWindow{0};
    std::atomic<quint64> m_dropIdrWindow{0}; // 等 IDR 期间丢弃的帧，与真实溢出分开计数
    std::atomic<quint64> m_rxBytesWindow{0};
    std::atomic<quint64> m_rxFramesWindow{0};
    std::atomic<quint64> m_idrFramesWindow{0};
    std::atomic<quint64> m_lostFramesWindow{0};
    std::atomic<quint64> m_sessionId{0};
    std::atomic<bool> m_zeroCopyActive{false};

    // Session & view settings
    bool m_controlEnabled = true;
    ScaleMode m_scaleMode = ScaleMode::Fit;
    MouseMode m_mouseMode = MouseMode::Smart;
    bool m_sendSystemKeys = true;
    QSet<quint16> m_heldKeys;
    QSet<int> m_heldMouseButtons;
    quint64 m_focusGeneration = 0;
    bool m_winLeftHeld = false;
    bool m_winRightHeld = false;
    QSize m_sourceSize;
    QPointF m_panOffset;
    int m_lastScreen = -1;
    QString m_transport;
    QString m_qualityTag = QStringLiteral("auto");

    // 125Hz mouse-move coalescing + fractional wheel accumulator
    QElapsedTimer m_mouseMoveClock;
    QTimer m_mouseFlushTimer;
    QPointF m_pendingMousePos;
    bool m_hasPendingMousePos = false;
    int m_wheelAccumX = 0;
    int m_wheelAccumY = 0;

    // Live statistics for the overlay
    QTimer m_statsTimer;
    QElapsedTimer m_statsClock;
    std::atomic<qint64> m_sessionStartUs{0};
    QString m_lastHudText;
    int m_idleDecodeSecs = 0;
    double m_fps = 0.0;
    double m_renderFps = 0.0;
    double m_kbps = 0.0;
    double m_lossPct = 0.0;
    double m_rttMs = -1.0;
    QString m_remoteAddr;
    bool m_overlayVisible = false;
};
