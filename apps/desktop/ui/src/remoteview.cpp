#include "remoteview.h"

#include <QDebug>
#include <QLabel>
#include <QResizeEvent>
#include <QStringList>

#include "debuglog.h"
#include "preferences.h"
#include "remoteview_p.h"
#include "remoteview_wgl_p.h"

using RemoteViewDetail::codecLabel;
using RemoteViewDetail::steadyNowUs;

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

void RemoteView::setSessionId(quint64 id) {
    m_sessionId.store(id, std::memory_order_release);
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
    if (m_sourceSize.isValid()) {
        m_sourceSize = QSize();
        emit sourceSizeChanged(m_sourceSize);
    }
    if (m_waitingLabel)
        m_waitingLabel->show();
    update();
}

void RemoteView::setScaleMode(ScaleMode mode) {
    if (m_scaleMode == mode)
        return;
    m_scaleMode = mode;
    m_panOffset = QPointF();
    update();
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

void RemoteView::setQualityTag(const QString &tag) {
    m_qualityTag = tag;
    refreshHudOverlay();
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
