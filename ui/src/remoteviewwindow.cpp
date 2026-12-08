#include "remoteviewwindow.h"

#include <QClipboard>
#include <QCloseEvent>
#include <QColor>
#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QEvent>
#include <QFrame>
#include <QGuiApplication>
#include <QHBoxLayout>
#include <QJsonArray>
#include <QLabel>
#include <QMouseEvent>
#include <QPushButton>
#include <QResizeEvent>
#include <QSettings>
#include <QStandardPaths>
#include <QVBoxLayout>

#include "debuglog.h"
#include "icons.h"
#include "netclient.h"
#include "remoteview.h"

namespace {

// Draggable floating control pill displayed in fullscreen mode.
class FloatingPill : public QFrame {
public:
    explicit FloatingPill(QWidget *parent = nullptr) : QFrame(parent) {
        setObjectName(QStringLiteral("floatingPill"));
        setCursor(Qt::OpenHandCursor);
    }

protected:
    void mousePressEvent(QMouseEvent *event) override {
        if (event->button() == Qt::LeftButton) {
            m_dragging = true;
            m_dragStart = event->position().toPoint();
            setCursor(Qt::ClosedHandCursor);
            event->accept();
            return;
        }
        QFrame::mousePressEvent(event);
    }
    void mouseMoveEvent(QMouseEvent *event) override {
        if (m_dragging && parentWidget()) {
            QPoint next = pos() + (event->position().toPoint() - m_dragStart);
            const QRect bounds = parentWidget()->rect();
            next.setX(qBound(8, next.x(), qMax(8, bounds.width() - width() - 8)));
            next.setY(qBound(8, next.y(), qMax(8, bounds.height() - height() - 8)));
            move(next);
            event->accept();
            return;
        }
        QFrame::mouseMoveEvent(event);
    }
    void mouseReleaseEvent(QMouseEvent *event) override {
        if (m_dragging) {
            m_dragging = false;
            setCursor(Qt::OpenHandCursor);
            event->accept();
            return;
        }
        QFrame::mouseReleaseEvent(event);
    }

private:
    bool m_dragging = false;
    QPoint m_dragStart;
};

} // namespace

RemoteViewWindow::RemoteViewWindow(NetClient *net, const QString &sessionId,
                                   const QString &peerTitle, QWidget *parent)
    : FramelessWindow(parent), m_net(net), m_sessionId(sessionId), m_peerTitle(peerTitle) {
    setWindowTitle(QStringLiteral("NyaDesk — %1").arg(peerTitle));
    setAttribute(Qt::WA_DeleteOnClose);
    resize(1280, 800);

    m_view = new RemoteView(this);
    m_view->setSessionId(sessionId.toLongLong());
    setCentralWidget(m_view);

    // Wire zero-GUI-hop direct video packet delivery from NetClient's Media IO thread.
    m_videoGate = std::make_shared<VideoSinkGate>();
    m_videoGate->view = m_view;
    if (m_net) {
        auto gate = m_videoGate;
        m_net->setVideoPacketSink([gate](VideoPacket &&pkt) {
            std::lock_guard<std::mutex> lock(gate->mu);
            if (gate->view)
                gate->view->enqueueVideoPacket(std::move(pkt));
        });
    }

    // --- UU-style left tab bar: active white screen tab + '+' button + signal bars + timer ---
    auto *leftBar = new QWidget(this);
    auto *leftRow = new QHBoxLayout(leftBar);
    leftRow->setContentsMargins(0, 5, 0, 5);
    leftRow->setSpacing(6);

    auto *activeTab = new QFrame(leftBar);
    activeTab->setObjectName(QStringLiteral("remoteTab"));
    activeTab->setFixedHeight(30);
    auto *tabRow = new QHBoxLayout(activeTab);
    tabRow->setContentsMargins(10, 0, 8, 0);
    tabRow->setSpacing(8);

    auto *screenGlyph = new QLabel(activeTab);
    screenGlyph->setFixedSize(16, 16);
    screenGlyph->setAlignment(Qt::AlignCenter);
    screenGlyph->setPixmap(Icons::pixmap(QStringLiteral("monitor"), QColor(0x1f, 0x23, 0x29), 14));
    screenGlyph->setStyleSheet(QStringLiteral("background:transparent;"));
    tabRow->addWidget(screenGlyph);

    m_tabTitle = new QLabel(QStringLiteral("主屏幕 1"), activeTab);
    m_tabTitle->setStyleSheet(QStringLiteral("color:#1f2329;font-size:12px;font-weight:500;background:transparent;"));
    m_tabTitle->setMinimumWidth(78);
    tabRow->addWidget(m_tabTitle);

    auto *closeTabBtn = new QPushButton(activeTab);
    closeTabBtn->setObjectName(QStringLiteral("tabCloseBtn"));
    closeTabBtn->setFixedSize(18, 18);
    closeTabBtn->setIcon(Icons::icon(QStringLiteral("close"), QColor(0x6e, 0x77, 0x81), 11));
    closeTabBtn->setIconSize(QSize(11, 11));
    closeTabBtn->setCursor(Qt::PointingHandCursor);
    closeTabBtn->setFocusPolicy(Qt::NoFocus);
    closeTabBtn->setToolTip(QStringLiteral("断开连接"));
    connect(closeTabBtn, &QPushButton::clicked, this, &RemoteViewWindow::requestDisconnect);
    tabRow->addWidget(closeTabBtn);

    leftRow->addWidget(activeTab);

    auto *addTabBtn = new QPushButton(leftBar);
    addTabBtn->setObjectName(QStringLiteral("titleIconBtn"));
    addTabBtn->setFixedSize(26, 26);
    addTabBtn->setIcon(Icons::icon(QStringLiteral("plus"), QColor(0x4e, 0x59, 0x69), 14));
    addTabBtn->setIconSize(QSize(14, 14));
    addTabBtn->setCursor(Qt::PointingHandCursor);
    addTabBtn->setFocusPolicy(Qt::NoFocus);
    addTabBtn->setToolTip(QStringLiteral("新建远控连接"));
    connect(addTabBtn, &QPushButton::clicked, this, &RemoteViewWindow::newConnectionRequested);
    leftRow->addWidget(addTabBtn);

    m_signalBars = new QLabel(leftBar);
    m_signalBars->setFixedSize(16, 16);
    m_signalBars->setAlignment(Qt::AlignCenter);
    m_signalBars->setStyleSheet(QStringLiteral("background:transparent;"));
    m_signalBars->setToolTip(QStringLiteral("P2P 连接质量"));
    leftRow->addWidget(m_signalBars);
    updateSignalIndicator();

    m_perfPill = new QLabel(QStringLiteral("--ms · 0fps"), leftBar);
    m_perfPill->setStyleSheet(QStringLiteral(
        "background:#e4e8f0;color:#4e5969;border-radius:10px;padding:2px 8px;"
        "font-size:11px;font-weight:500;"));
    m_perfPill->setToolTip(QStringLiteral("实时延迟与解码帧率"));
    leftRow->addWidget(m_perfPill);

    m_duration = new QLabel(QStringLiteral("00:00:00"), leftBar);
    m_duration->setStyleSheet(QStringLiteral("color:#6e7781;font-size:12px;background:transparent;"));
    leftRow->addWidget(m_duration);

    installTitleBar(leftBar);
    if (auto *tb = findChild<QWidget *>(QStringLiteral("titleBar"))) {
        tb->setStyleSheet(QStringLiteral(
            "QWidget#titleBar { background: #eef1f5; border-bottom: 1px solid #dfe3ea; }"));
    }

    // --- Top bar right actions: quick mute icon + debug + "控制中心" pill ---
    m_muteButton = new QPushButton(this);
    m_muteButton->setObjectName(QStringLiteral("titleIconBtn"));
    m_muteButton->setFixedSize(28, 28);
    m_muteButton->setIconSize(QSize(15, 15));
    m_muteButton->setCursor(Qt::PointingHandCursor);
    m_muteButton->setFocusPolicy(Qt::NoFocus);
    m_muteButton->setToolTip(QStringLiteral("切换静音"));
    updateMuteIcon();
    connect(m_muteButton, &QPushButton::clicked, this, [this] {
        m_state.muted = !m_state.muted;
        updateMuteIcon();
        m_menu->setState(m_state);
        showToast(m_state.muted ? QStringLiteral("已静音") : QStringLiteral("已取消静音"));
    });
    addTitleAction(m_muteButton);

    m_debugButton = new QPushButton(QStringLiteral("调试"), this);
    m_debugButton->setObjectName(QStringLiteral("controlCenterBtn"));
    m_debugButton->setIcon(Icons::icon(QStringLiteral("bug"), QColor(0x1f, 0x23, 0x29), 14));
    m_debugButton->setIconSize(QSize(14, 14));
    m_debugButton->setCursor(Qt::PointingHandCursor);
    m_debugButton->setFixedHeight(28);
    m_debugButton->setFocusPolicy(Qt::NoFocus);
    m_debugButton->setToolTip(QStringLiteral("打开调试日志与性能诊断（查看丢帧与低帧率原因）"));
    connect(m_debugButton, &QPushButton::clicked, this, [this] {
        DebugLog::showDialog(this);
    });
    addTitleAction(m_debugButton);

    m_controlCenterButton = new QPushButton(QStringLiteral("控制中心"), this);
    m_controlCenterButton->setObjectName(QStringLiteral("controlCenterBtn"));
    m_controlCenterButton->setIcon(Icons::icon(QStringLiteral("sliders"), QColor(0x1f, 0x23, 0x29), 14));
    m_controlCenterButton->setIconSize(QSize(14, 14));
    m_controlCenterButton->setCheckable(true);
    m_controlCenterButton->setCursor(Qt::PointingHandCursor);
    m_controlCenterButton->setFixedHeight(28);
    m_controlCenterButton->setFocusPolicy(Qt::NoFocus);
    connect(m_controlCenterButton, &QPushButton::clicked, this, [this] {
        openControlCenter(m_controlCenterButton);
    });
    addTitleAction(m_controlCenterButton);

    // --- Control Center Cascading Menu ---
    m_menu = new ControlCenterMenu(this);
    connect(m_menu, &QMenu::aboutToHide, this, [this] {
        m_controlCenterButton->setChecked(false);
    });

    connect(m_menu, &ControlCenterMenu::screenSelected, this, [this](int index) {
        m_state.currentScreen = index;
        updateTabTitle();
        m_menu->setState(m_state);
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("screen")},
                                {QStringLiteral("index"), index}});
        showToast(QStringLiteral("已切换到显示器 %1").arg(index + 1));
    });
    connect(m_menu, &ControlCenterMenu::nextScreenRequested, this, [this] {
        const int count = qMax(1, m_state.monitors.size());
        m_state.currentScreen = (m_state.currentScreen + 1) % count;
        updateTabTitle();
        m_menu->setState(m_state);
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("screen")},
                                {QStringLiteral("next"), true}});
        showToast(QStringLiteral("正在切换下一个屏幕…"));
    });
    connect(m_menu, &ControlCenterMenu::qualityChanged, this,
            [this](const QString &preset, const QString &res, int fps, int kbps,
                   const QString &codec) {
                m_state.qualityPreset = preset;
                m_state.resolution = res;
                m_state.fps = fps;
                m_state.bitrateKbps = kbps;
                m_state.codec = codec;
                m_menu->setState(m_state);
                m_view->setQualityTag(preset == QLatin1String("auto") ? QStringLiteral("auto")
                                                                      : preset);
                sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("quality")},
                                        {QStringLiteral("resolution"), res},
                                        {QStringLiteral("fps"), fps},
                                        {QStringLiteral("bitrate_kbps"), kbps},
                                        {QStringLiteral("codec"), codec}});
                showToast(QStringLiteral("画质已切换：%1 · %2 fps · %3 Mbps · %4")
                              .arg(res.toUpper())
                              .arg(fps)
                              .arg(kbps / 1000)
                              .arg(codec == QLatin1String("hevc") ? QStringLiteral("H.265")
                                                                  : QStringLiteral("H.264")));
            });
    connect(m_menu, &ControlCenterMenu::scaleModeChanged, this,
            [this](RemoteView::ScaleMode mode) {
                m_state.scaleMode = mode;
                m_view->setScaleMode(mode);
                m_menu->setState(m_state);
                showToast(mode == RemoteView::ScaleMode::Fit ? QStringLiteral("窗口：自适应")
                                                             : QStringLiteral("窗口：实际大小 1:1"));
            });
    connect(m_menu, &ControlCenterMenu::vsyncToggled, this, [this](bool enabled) {
        m_state.vsync = enabled;
        m_view->setVsyncEnabled(enabled);
        m_menu->setState(m_state);
        showToast(enabled ? QStringLiteral("已开启垂直同步 (VSync)")
                          : QStringLiteral("已关闭垂直同步 (低延迟高帧率)"));
    });
    connect(m_menu, &ControlCenterMenu::miniWindowToggled, this,
            &RemoteViewWindow::toggleMiniWindow);
    connect(m_menu, &ControlCenterMenu::miniOpacityChanged, this,
            &RemoteViewWindow::applyMiniOpacity);
    connect(m_menu, &ControlCenterMenu::volumeChanged, this, [this](int vol, bool muted) {
        m_state.volume = vol;
        m_state.muted = muted;
        updateMuteIcon();
    });
    connect(m_menu, &ControlCenterMenu::lockOnDisconnectToggled, this, [this](bool enabled) {
        m_state.lockOnDisconnect = enabled;
        m_menu->setState(m_state);
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("lock_on_disconnect")},
                                {QStringLiteral("enabled"), enabled}});
        showToast(enabled ? QStringLiteral("已开启：远程结束后被控端自动锁屏")
                          : QStringLiteral("已关闭：远程结束后自动锁屏"));
    });
    connect(m_menu, &ControlCenterMenu::lockScreenNowRequested, this, [this] {
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("lock_screen")}});
        showToast(QStringLiteral("已向被控端发送锁屏指令"));
    });
    connect(m_menu, &ControlCenterMenu::muteHostToggled, this, [this](bool enabled) {
        m_state.muteHost = enabled;
        m_menu->setState(m_state);
        showToast(enabled ? QStringLiteral("已开启被控端静音运行")
                          : QStringLiteral("已关闭被控端静音运行"));
    });
    connect(m_menu, &ControlCenterMenu::privacyModeChanged, this, [this](const QString &mode) {
        m_state.privacyMode = mode;
        m_menu->setState(m_state);
        const bool off = (mode == QLatin1String("monitor_off"));
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("monitor_power")},
                                {QStringLiteral("off"), off}});
        showToast(off ? QStringLiteral("防窥模式：已发送关闭被控端显示屏")
                      : QStringLiteral("防窥模式：已关闭"));
    });
    connect(m_menu, &ControlCenterMenu::sendSystemKeysToggled, this, [this](bool enabled) {
        m_state.sendSystemKeys = enabled;
        m_view->setSendSystemKeys(enabled);
        m_menu->setState(m_state);
        showToast(enabled ? QStringLiteral("已开启系统快捷键透传")
                          : QStringLiteral("已关闭系统快捷键透传"));
    });
    connect(m_menu, &ControlCenterMenu::clipboardSyncToggled, this, [this](bool enabled) {
        m_state.clipboardSync = enabled;
        m_menu->setState(m_state);
        showToast(enabled ? QStringLiteral("已开启双向剪贴板同步")
                          : QStringLiteral("已关闭双向剪贴板同步"));
    });
    connect(m_menu, &ControlCenterMenu::mouseModeChanged, this,
            [this](RemoteView::MouseMode mode) {
                m_state.mouseMode = mode;
                m_view->setMouseMode(mode);
                m_menu->setState(m_state);
                const QString name = mode == RemoteView::MouseMode::Smart
                                         ? QStringLiteral("智能鼠标")
                                         : (mode == RemoteView::MouseMode::Remote
                                                ? QStringLiteral("使用被控端鼠标")
                                                : QStringLiteral("使用主控端鼠标"));
                showToast(QStringLiteral("鼠标模式：%1").arg(name));
            });
    connect(m_menu, &ControlCenterMenu::keyComboRequested, this,
            [this](const QString &label, const QList<quint16> &codes) {
                m_view->sendKeyCombo(codes);
                showToast(QStringLiteral("已发送组合键：%1").arg(label));
            });
    connect(m_menu, &ControlCenterMenu::screenshotRequested, this, [this] {
        QString dir = QSettings().value(QStringLiteral("settings/save_dir")).toString().trimmed();
        if (dir.isEmpty())
            dir = QStandardPaths::writableLocation(QStandardPaths::PicturesLocation);
        if (dir.isEmpty())
            dir = QDir::homePath();
        QDir().mkpath(dir);
        const QString file =
            QDir(dir).filePath(QStringLiteral("NyaDesk_%1.png")
                                   .arg(QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd_HHmmss"))));
        m_view->saveScreenshotAsync(file);
    });
    connect(m_view, &RemoteView::screenshotSaved, this,
            [this](const QString &file, bool ok) {
                showToast(ok ? QStringLiteral("截屏已保存：%1").arg(file)
                             : QStringLiteral("截屏失败"));
            });
    connect(m_menu, &ControlCenterMenu::viewOnlyToggled, this, [this](bool enabled) {
        m_state.viewOnly = enabled;
        m_view->setControlEnabled(!enabled && m_controlAllowed);
        m_menu->setState(m_state);
        showToast(enabled ? QStringLiteral("已进入观看模式（键鼠输入已暂停）")
                          : QStringLiteral("已恢复远程控制"));
    });
    connect(m_menu, &ControlCenterMenu::refreshFrameRequested, this, [this] {
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("force_idr")}});
        showToast(QStringLiteral("已请求刷新关键帧"));
    });
    connect(m_menu, &ControlCenterMenu::showStatsToggled, this, [this](bool enabled) {
        m_state.showStats = enabled;
        m_view->setOverlayVisible(enabled);
        m_menu->setState(m_state);
    });
    connect(m_menu, &ControlCenterMenu::hideFloatBallToggled, this, [this](bool enabled) {
        m_state.hideFloatBallInFullscreen = enabled;
        m_menu->setState(m_state);
        updateFloatingBarVisibility();
    });
    connect(m_menu, &ControlCenterMenu::openDebugLogRequested, this, [this] {
        DebugLog::showDialog(this);
    });
    connect(DebugLog::instance(), &DebugLog::forceIdrRequested, this, [this] {
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("force_idr")}});
        showToast(QStringLiteral("已请求刷新关键帧"));
    });
    connect(m_menu, &ControlCenterMenu::toggleFullscreenRequested, this,
            &RemoteViewWindow::toggleFullscreen);
    connect(m_menu, &ControlCenterMenu::disconnectRequested, this,
            &RemoteViewWindow::requestDisconnect);

    // --- Fullscreen Floating Control Pill ---
    m_floatingBar = new FloatingPill(m_view);
    auto *pillRow = new QHBoxLayout(m_floatingBar);
    pillRow->setContentsMargins(12, 5, 10, 5);
    pillRow->setSpacing(10);
    auto *pillDot = new QLabel(m_floatingBar);
    pillDot->setFixedSize(10, 10);
    pillDot->setAlignment(Qt::AlignCenter);
    pillDot->setPixmap(Icons::pixmap(QStringLiteral("dot"), QColor(0x22, 0xc5, 0x5e), 10));
    pillDot->setStyleSheet(QStringLiteral("background:transparent;"));
    pillRow->addWidget(pillDot);
    m_floatDuration = new QLabel(QStringLiteral("00:00:00"), m_floatingBar);
    m_floatDuration->setStyleSheet(QStringLiteral("color:#e6edf3;font-size:12px;background:transparent;"));
    pillRow->addWidget(m_floatDuration);
    m_floatMenuBtn = new QPushButton(QStringLiteral("控制中心"), m_floatingBar);
    m_floatMenuBtn->setIcon(Icons::icon(QStringLiteral("sliders"), QColor(0xff, 0xff, 0xff), 13));
    m_floatMenuBtn->setIconSize(QSize(13, 13));
    m_floatMenuBtn->setCursor(Qt::PointingHandCursor);
    m_floatMenuBtn->setFocusPolicy(Qt::NoFocus);
    m_floatMenuBtn->setStyleSheet(QStringLiteral(
        "QPushButton{background:rgba(255,255,255,0.12);color:#ffffff;border:none;border-radius:11px;padding:3px 10px;font-size:12px;}"
        "QPushButton:hover{background:rgba(255,255,255,0.22);}"));
    connect(m_floatMenuBtn, &QPushButton::clicked, this, [this] {
        openControlCenter(m_floatMenuBtn);
    });
    pillRow->addWidget(m_floatMenuBtn);
    auto *pillExitFs = new QPushButton(QStringLiteral("退出全屏"), m_floatingBar);
    pillExitFs->setIcon(Icons::icon(QStringLiteral("exit-fullscreen"), QColor(0xc9, 0xd1, 0xd9), 13));
    pillExitFs->setIconSize(QSize(13, 13));
    pillExitFs->setCursor(Qt::PointingHandCursor);
    pillExitFs->setFocusPolicy(Qt::NoFocus);
    pillExitFs->setStyleSheet(QStringLiteral(
        "QPushButton{background:transparent;color:#c9d1d9;border:none;border-radius:10px;padding:3px 8px;font-size:12px;}"
        "QPushButton:hover{background:rgba(255,255,255,0.14);color:#ffffff;}"));
    connect(pillExitFs, &QPushButton::clicked, this, &RemoteViewWindow::toggleFullscreen);
    pillRow->addWidget(pillExitFs);
    m_floatingBar->adjustSize();
    m_floatingBar->hide();

    // --- Unexpected Disconnect Reconnect Banner ---
    m_disconnectBanner = new QFrame(m_view);
    m_disconnectBanner->setObjectName(QStringLiteral("disconnectBanner"));
    m_disconnectBanner->setStyleSheet(QStringLiteral(
        "QFrame#disconnectBanner{background:rgba(20,24,32,238);border:1px solid rgba(255,255,255,0.14);"
        "border-radius:14px;}"
        "QLabel{background:transparent;color:#f3f6fb;}"
        "QPushButton#reconnectBtn{background:#2b6cf7;color:#ffffff;border:none;border-radius:8px;"
        "padding:7px 16px;font-size:13px;font-weight:600;}"
        "QPushButton#reconnectBtn:hover{background:#1e5ce0;}"
        "QPushButton#closeDiscBtn{background:rgba(255,255,255,0.12);color:#e6edf3;border:none;"
        "border-radius:8px;padding:7px 16px;font-size:13px;}"
        "QPushButton#closeDiscBtn:hover{background:rgba(255,255,255,0.20);}"));
    auto *discCol = new QVBoxLayout(m_disconnectBanner);
    discCol->setContentsMargins(24, 20, 24, 20);
    discCol->setSpacing(10);
    auto *discHead = new QHBoxLayout();
    discHead->setSpacing(8);
    auto *discIcon = new QLabel(m_disconnectBanner);
    discIcon->setPixmap(Icons::pixmap(QStringLiteral("wifi-off"), QColor(0xf8, 0x71, 0x71), 20));
    discHead->addWidget(discIcon);
    auto *discTitle = new QLabel(QStringLiteral("远程连接已断开"), m_disconnectBanner);
    discTitle->setStyleSheet(QStringLiteral("font-size:15px;font-weight:700;color:#ffffff;background:transparent;"));
    discHead->addWidget(discTitle);
    discHead->addStretch();
    discCol->addLayout(discHead);
    m_disconnectReason = new QLabel(QStringLiteral("对方已结束远程协助或网络已中断"), m_disconnectBanner);
    m_disconnectReason->setStyleSheet(QStringLiteral("font-size:12px;color:#b6c0ce;background:transparent;"));
    m_disconnectReason->setWordWrap(true);
    discCol->addWidget(m_disconnectReason);
    auto *discBtns = new QHBoxLayout();
    discBtns->setSpacing(10);
    auto *reconnectBtn = new QPushButton(QStringLiteral("重新连接"), m_disconnectBanner);
    reconnectBtn->setObjectName(QStringLiteral("reconnectBtn"));
    reconnectBtn->setIcon(Icons::icon(QStringLiteral("refresh"), QColor(0xff, 0xff, 0xff), 14));
    reconnectBtn->setIconSize(QSize(14, 14));
    reconnectBtn->setCursor(Qt::PointingHandCursor);
    connect(reconnectBtn, &QPushButton::clicked, this, [this] {
        m_userDisconnected = true;
        emit reconnectRequested();
        close();
    });
    discBtns->addWidget(reconnectBtn);
    auto *closeDiscBtn = new QPushButton(QStringLiteral("关闭窗口"), m_disconnectBanner);
    closeDiscBtn->setObjectName(QStringLiteral("closeDiscBtn"));
    closeDiscBtn->setIcon(Icons::icon(QStringLiteral("close"), QColor(0xe6, 0xed, 0xf3), 13));
    closeDiscBtn->setIconSize(QSize(13, 13));
    closeDiscBtn->setCursor(Qt::PointingHandCursor);
    connect(closeDiscBtn, &QPushButton::clicked, this, [this] {
        m_userDisconnected = true;
        close();
    });
    discBtns->addWidget(closeDiscBtn);
    discCol->addLayout(discBtns);
    m_disconnectBanner->setFixedWidth(340);
    m_disconnectBanner->adjustSize();
    m_disconnectBanner->hide();

    // --- Toast Notification Overlay ---
    m_toast = new QLabel(m_view);
    m_toast->setStyleSheet(QStringLiteral(
        "background:rgba(16,20,28,215);color:#f3f6fb;border:1px solid rgba(255,255,255,0.12);"
        "border-radius:16px;padding:6px 16px;font-size:12px;"));
    m_toast->hide();
    m_toastTimer.setSingleShot(true);
    m_toastTimer.setInterval(2400);
    connect(&m_toastTimer, &QTimer::timeout, m_toast, &QLabel::hide);

    // --- RemoteView input & shortcut wiring ---
    connect(m_view, &RemoteView::inputEvent, this, [this](const QJsonObject &ev) {
        if (m_controlAllowed && !m_state.viewOnly && m_net)
            m_net->sendInput(m_sessionId, ev);
    });
    connect(m_view, &RemoteView::fullscreenShortcut, this, &RemoteViewWindow::toggleFullscreen);
    connect(m_view, &RemoteView::escapePressed, this, [this] {
        if (m_state.fullscreen)
            toggleFullscreen();
    });
    connect(m_view, &RemoteView::nextScreenShortcut, this, [this] {
        const int count = qMax(1, m_state.monitors.size());
        m_state.currentScreen = (m_state.currentScreen + 1) % count;
        updateTabTitle();
        m_menu->setState(m_state);
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("screen")},
                                {QStringLiteral("next"), true}});
        showToast(QStringLiteral("已切换下一个屏幕"));
    });
    connect(m_view, &RemoteView::miniWindowShortcut, this, [this] {
        toggleMiniWindow(!m_state.miniWindow);
    });
    connect(m_view, &RemoteView::viewOnlyShortcut, this, [this] {
        m_state.viewOnly = !m_state.viewOnly;
        m_view->setControlEnabled(!m_state.viewOnly && m_controlAllowed);
        m_menu->setState(m_state);
        showToast(m_state.viewOnly ? QStringLiteral("已进入观看模式")
                                   : QStringLiteral("已恢复远程控制"));
    });
    connect(m_view, &RemoteView::toggleFloatBallShortcut, this, [this] {
        m_state.hideFloatBallInFullscreen = !m_state.hideFloatBallInFullscreen;
        m_menu->setState(m_state);
        updateFloatingBarVisibility();
    });
    connect(m_view, &RemoteView::screenChanged, this, [this](int idx) {
        m_state.currentScreen = idx;
        updateTabTitle();
        m_menu->setState(m_state);
    });
    connect(m_view, &RemoteView::idrRecoveryNeeded, this, [this] {
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("force_idr")}});
    });

    m_start.start();
    m_clock.setInterval(1000);
    connect(&m_clock, &QTimer::timeout, this, [this] {
        const qint64 secs = m_start.elapsed() / 1000;
        const QString text = QStringLiteral("%1:%2:%3")
                                 .arg(secs / 3600, 2, 10, QLatin1Char('0'))
                                 .arg((secs / 60) % 60, 2, 10, QLatin1Char('0'))
                                 .arg(secs % 60, 2, 10, QLatin1Char('0'));
        m_duration->setText(text);
        m_floatDuration->setText(text);
        updatePerfPill();
    });
    m_clock.start();

    if (QClipboard *cb = QGuiApplication::clipboard()) {
        const QByteArray initUtf8 = cb->text().toUtf8();
        if (!initUtf8.isEmpty())
            m_lastClipboardHash = QCryptographicHash::hash(initUtf8, QCryptographicHash::Sha256);
        connect(cb, &QClipboard::dataChanged, this, &RemoteViewWindow::onLocalClipboardChanged);
    }

    setPermission(true, true);
    m_menu->setState(m_state);
    m_view->setFocus();

    // Query remote monitor list right after connection establishes.
    QTimer::singleShot(350, this, [this] {
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("list_monitors")}});
    });
}

RemoteViewWindow::~RemoteViewWindow() {
    if (m_net)
        m_net->setVideoPacketSink(nullptr);
    if (m_videoGate) {
        std::lock_guard<std::mutex> lock(m_videoGate->mu);
        m_videoGate->view = nullptr;
    }
}

void RemoteViewWindow::sendControl(const QJsonObject &params) {
    if (m_net)
        m_net->sendSessionControl(m_sessionId, params);
}

void RemoteViewWindow::handleVideoFrame(const QByteArray &payload) {
    if (m_view)
        m_view->handleVideoFrame(payload);
}

void RemoteViewWindow::handleControlEvent(const QJsonObject &data) {
    const QString action = data.value(QStringLiteral("action")).toString();
    if (action == QLatin1String("host_stats")) {
        DebugLog::instance()->updateHostPerf(data);
        return;
    }
    if (action == QLatin1String("clipboard")) {
        if (!m_state.clipboardSync || !m_controlAllowed || m_state.viewOnly)
            return;
        const QString text = data.value(QStringLiteral("text")).toString();
        const QByteArray utf8 = text.toUtf8();
        if (utf8.isEmpty() || utf8.size() > 65536)
            return;
        const QByteArray hash = QCryptographicHash::hash(utf8, QCryptographicHash::Sha256);
        if (hash == m_lastClipboardHash)
            return;
        m_lastClipboardHash = hash;
        if (QClipboard *cb = QGuiApplication::clipboard())
            cb->setText(text);
        return;
    }
    if (action == QLatin1String("monitors")) {
        m_state.monitors.clear();
        const QJsonArray arr = data.value(QStringLiteral("monitors")).toArray();
        for (const QJsonValue &val : arr) {
            const QJsonObject o = val.toObject();
            RemoteMonitorInfo info;
            info.index = o.value(QStringLiteral("index")).toInt();
            info.name = o.value(QStringLiteral("name")).toString();
            info.width = o.value(QStringLiteral("width")).toInt();
            info.height = o.value(QStringLiteral("height")).toInt();
            info.primary = o.value(QStringLiteral("primary")).toBool();
            m_state.monitors.append(info);
        }
        m_state.currentScreen = data.value(QStringLiteral("current")).toInt(0);
        updateTabTitle();
        m_menu->setState(m_state);
    }
}

void RemoteViewWindow::setPermission(bool view, bool control) {
    m_viewAllowed = view;
    m_controlAllowed = control;
    m_view->setControlEnabled(control && !m_state.viewOnly);
    if (!view)
        m_view->clear();
}

void RemoteViewWindow::setStatus(double rttMs, const QString &addr) {
    m_rttMs = rttMs;
    updateSignalIndicator();
    updatePerfPill();
    if (!addr.isEmpty())
        m_view->setRemoteAddr(addr);
    m_view->setStatistics(m_rttMs, m_state.showStats);
}

void RemoteViewWindow::notifyRemoteDisconnected(const QString &reason) {
    m_sessionEnded = true;
    m_clock.stop();
    m_view->setControlEnabled(false);
    if (m_userDisconnected)
        return;
    if (m_disconnectReason) {
        m_disconnectReason->setText(
            reason.trimmed().isEmpty() ? QStringLiteral("对方已结束远程协助或网络已中断")
                                       : reason.trimmed());
    }
    if (m_disconnectBanner) {
        m_disconnectBanner->adjustSize();
        positionDisconnectBanner();
        m_disconnectBanner->show();
        m_disconnectBanner->raise();
    }
}

void RemoteViewWindow::updateTabTitle() {
    QString label = QStringLiteral("显示器 %1").arg(m_state.currentScreen + 1);
    for (const auto &m : m_state.monitors) {
        if (m.index == m_state.currentScreen) {
            label = m.primary ? QStringLiteral("主屏幕 %1").arg(m.index + 1)
                              : QStringLiteral("显示器 %1").arg(m.index + 1);
            break;
        }
    }
    m_tabTitle->setText(label);
}

void RemoteViewWindow::updateSignalIndicator() {
    if (!m_signalBars)
        return;
    int level = 0;
    QColor color(0x9a, 0xa0, 0xa8);
    if (m_rttMs >= 0.0) {
        if (m_rttMs < 30.0) {
            level = 4;
            color = QColor(0x22, 0xc5, 0x5e);
        } else if (m_rttMs < 60.0) {
            level = 3;
            color = QColor(0x22, 0xc5, 0x5e);
        } else if (m_rttMs < 120.0) {
            level = 2;
            color = QColor(0xf5, 0x9e, 0x0b);
        } else {
            level = 1;
            color = QColor(0xef, 0x44, 0x44);
        }
        m_signalBars->setToolTip(QStringLiteral("UDP P2P · 延迟 %1 ms").arg(qRound(m_rttMs)));
    } else {
        m_signalBars->setToolTip(QStringLiteral("P2P 连接质量"));
    }
    m_signalBars->setPixmap(Icons::signalPixmap(level, color, 14));
}

void RemoteViewWindow::updatePerfPill() {
    if (!m_perfPill || !m_view)
        return;
    const QString rttStr =
        m_rttMs >= 0.0 ? QStringLiteral("%1ms").arg(qRound(m_rttMs)) : QStringLiteral("--ms");
    const int decFps = qRound(m_view->currentFps());
    const int renFps = qRound(m_view->currentRenderFps());
    const QString text = (renFps > 0 && renFps != decFps)
                             ? QStringLiteral("%1 · %2/%3fps").arg(rttStr).arg(decFps).arg(renFps)
                             : QStringLiteral("%1 · %2fps").arg(rttStr).arg(decFps);
    if (m_perfPill->text() != text)
        m_perfPill->setText(text);
}

void RemoteViewWindow::updateMuteIcon() {
    if (!m_muteButton)
        return;
    m_muteButton->setIcon(Icons::icon(
        m_state.muted ? QStringLiteral("volume-off") : QStringLiteral("volume-on"),
        QColor(0x4e, 0x59, 0x69), 15));
}

void RemoteViewWindow::onLocalClipboardChanged() {
    if (m_sessionEnded || !m_state.clipboardSync || !m_controlAllowed || m_state.viewOnly ||
        !isActiveWindow()) {
        return;
    }
    QClipboard *cb = QGuiApplication::clipboard();
    if (!cb)
        return;
    const QString text = cb->text();
    const QByteArray utf8 = text.toUtf8();
    if (utf8.isEmpty() || utf8.size() > 65536)
        return;
    const QByteArray hash = QCryptographicHash::hash(utf8, QCryptographicHash::Sha256);
    if (hash == m_lastClipboardHash)
        return;
    m_lastClipboardHash = hash;
    sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("clipboard")},
                            {QStringLiteral("text"), text}});
}

void RemoteViewWindow::positionDisconnectBanner() {
    if (!m_disconnectBanner || !m_view)
        return;
    m_disconnectBanner->move((m_view->width() - m_disconnectBanner->width()) / 2,
                             (m_view->height() - m_disconnectBanner->height()) / 2);
}

bool RemoteViewWindow::event(QEvent *e) {
    if (e->type() == QEvent::WindowActivate)
        onLocalClipboardChanged();
    return FramelessWindow::event(e);
}

void RemoteViewWindow::openControlCenter(QWidget *anchor) {
    m_controlCenterButton->setChecked(anchor == m_controlCenterButton);
    m_menu->setState(m_state);
    m_menu->popupBelow(anchor);
}

void RemoteViewWindow::toggleFullscreen() {
    if (m_state.miniWindow)
        toggleMiniWindow(false);
    m_state.fullscreen = !m_state.fullscreen;
    if (m_state.fullscreen) {
        setTitleBarVisible(false);
        showFullScreen();
    } else {
        showNormal();
        setTitleBarVisible(true);
    }
    m_menu->setState(m_state);
    updateFloatingBarVisibility();
}

void RemoteViewWindow::toggleMiniWindow(bool enabled) {
    if (m_state.miniWindow == enabled)
        return;
    if (enabled && m_state.fullscreen)
        toggleFullscreen();
    m_state.miniWindow = enabled;
    if (enabled) {
        m_normalGeometry = geometry();
        setWindowFlag(Qt::WindowStaysOnTopHint, true);
        show();
        resize(640, 400);
        setWindowOpacity(double(m_state.miniOpacity) / 100.0);
        showToast(QStringLiteral("已开启小窗置顶模式 (Ctrl+Alt+U 退出)"));
    } else {
        setWindowFlag(Qt::WindowStaysOnTopHint, false);
        setWindowOpacity(1.0);
        show();
        if (m_normalGeometry.isValid())
            setGeometry(m_normalGeometry);
        showToast(QStringLiteral("已退出小窗模式"));
    }
    m_menu->setState(m_state);
}

void RemoteViewWindow::applyMiniOpacity(int percent) {
    m_state.miniOpacity = qBound(30, percent, 100);
    if (m_state.miniWindow)
        setWindowOpacity(double(m_state.miniOpacity) / 100.0);
    m_menu->setState(m_state);
    showToast(QStringLiteral("小窗不透明度：%1%").arg(m_state.miniOpacity));
}

void RemoteViewWindow::updateFloatingBarVisibility() {
    if (!m_floatingBar)
        return;
    const bool showPill = m_state.fullscreen && !m_state.hideFloatBallInFullscreen;
    m_floatingBar->setVisible(showPill);
    if (showPill) {
        m_floatingBar->adjustSize();
        m_floatingBar->move((m_view->width() - m_floatingBar->width()) / 2, 12);
        m_floatingBar->raise();
    }
}

void RemoteViewWindow::showToast(const QString &message) {
    if (!m_toast || !m_view)
        return;
    m_toast->setText(message);
    m_toast->adjustSize();
    const int y = m_state.fullscreen && m_floatingBar->isVisible() ? 54 : 16;
    m_toast->move((m_view->width() - m_toast->width()) / 2, y);
    m_toast->show();
    m_toast->raise();
    m_toastTimer.start();
}

void RemoteViewWindow::resizeEvent(QResizeEvent *event) {
    FramelessWindow::resizeEvent(event);
    if (m_floatingBar && m_floatingBar->isVisible())
        m_floatingBar->move((m_view->width() - m_floatingBar->width()) / 2, 12);
    if (m_toast && m_toast->isVisible()) {
        const int y = m_state.fullscreen && m_floatingBar->isVisible() ? 54 : 16;
        m_toast->move((m_view->width() - m_toast->width()) / 2, y);
    }
    if (m_disconnectBanner && m_disconnectBanner->isVisible())
        positionDisconnectBanner();
}

void RemoteViewWindow::requestDisconnect() {
    m_userDisconnected = true;
    if (m_net && !m_sessionEnded)
        m_net->closeSession(m_sessionId);
    m_sessionEnded = true;
    close();
}

void RemoteViewWindow::closeEvent(QCloseEvent *event) {
    DebugLog::instance()->resetSessionPerf();
    if (m_net && !m_sessionEnded) {
        m_sessionEnded = true;
        m_net->closeSession(m_sessionId);
    }
    emit closed(m_sessionId);
    FramelessWindow::closeEvent(event);
}
