#include "appstyle.h"
#include "preferences.h"
#include "remoteviewwindow.h"

#include <QAction>
#include <QClipboard>
#include <QCloseEvent>
#include <QColor>
#include <QCryptographicHash>
#include <QDateTime>
#include <QDir>
#include <QEvent>
#include <QFontMetrics>
#include <QFrame>
#include <QGuiApplication>
#include <QHBoxLayout>
#include <QJsonArray>
#include <QLabel>
#include <QMimeData>
#include <QMouseEvent>
#include <QPushButton>
#include <QResizeEvent>
#include <QScreen>
#include <QSettings>
#include <QSignalBlocker>
#include <QStandardPaths>
#include <QTabBar>
#include <QVBoxLayout>

#include "androidnavrail.h"
#include "debuglog.h"
#include "icons.h"
#include "netclient.h"
#include "remoteview.h"
#include "remoteview_p.h"
#include "screenshot_path.h"

namespace {

const auto kRemoteClipboardFormat = QStringLiteral("application/x-nyadesk-remote-clipboard");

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
    : FramelessWindow(parent), m_net(net), m_sessionId(sessionId) {
    setWindowTitle(QStringLiteral("NyaDesk — %1").arg(peerTitle));
    setAttribute(Qt::WA_DeleteOnClose);
    resize(1280, 800);

    m_view = new RemoteView(this);
    m_view->setSessionId(sessionId.toULongLong());
    setCentralWidget(m_view);

    // Wire zero-GUI-hop direct video packet delivery from NetClient's Media IO thread.
    m_videoGate = std::make_shared<VideoSinkGate>();
    m_videoGate->view = m_view;
    if (m_net) {
        auto gate = m_videoGate;
        m_net->setVideoPacketSink(sessionId.toULongLong(), [gate](VideoPacket &&pkt) {
            std::lock_guard<std::mutex> lock(gate->mu);
            if (gate->view)
                gate->view->enqueueVideoPacket(std::move(pkt));
        });
    }

    auto *leftBar = new QWidget(this);
    auto *leftRow = new QHBoxLayout(leftBar);
    leftRow->setContentsMargins(0, 4, 0, 4);
    leftRow->setSpacing(8);

    auto *deviceLabel = new QLabel(leftBar);
    deviceLabel->setObjectName(QStringLiteral("remoteDeviceName"));
    deviceLabel->setTextFormat(Qt::PlainText);
    deviceLabel->setText(deviceLabel->fontMetrics().elidedText(peerTitle, Qt::ElideRight, 148));
    deviceLabel->setAccessibleName(peerTitle);
    deviceLabel->setToolTip(peerTitle.toHtmlEscaped());
    leftRow->addWidget(deviceLabel);

    m_screenTabs = new QTabBar(leftBar);
    m_screenTabs->setObjectName(QStringLiteral("remoteScreenTabs"));
    I18n::bind(m_screenTabs, &QWidget::setAccessibleName, QT_TRANSLATE_NOOP("NyaDesk", "被控端显示器"));
    m_screenTabs->setExpanding(false);
    m_screenTabs->setDrawBase(false);
    m_screenTabs->setUsesScrollButtons(true);
    m_screenTabs->setElideMode(Qt::ElideRight);
    m_screenTabs->setIconSize(QSize(14, 14));
    m_screenTabs->setCursor(Qt::PointingHandCursor);
    leftRow->addWidget(m_screenTabs, 1);
    connect(m_screenTabs, &QTabBar::currentChanged, this, [this](int tab) {
        if (tab >= 0)
            selectScreen(m_screenTabs->tabData(tab).toInt());
    });
    connect(m_screenTabs, &QTabBar::tabBarClicked, this, [this](int tab) {
        if (tab >= 0) {
            // A mouse click returns input to the desktop; keyboard users can
            // still focus the tab bar and use its arrows to select a screen.
            QTimer::singleShot(0, m_view, [this] { m_view->setFocus(Qt::MouseFocusReason); });
        }
    });
    rebuildScreenTabs();

    m_screenSwitchTimer.setSingleShot(true);
    m_screenSwitchTimer.setInterval(3000);
    connect(&m_screenSwitchTimer, &QTimer::timeout, this, [this] {
        m_requestedScreen = -1;
        if (m_renderedScreen >= 0)
            updateSelectedScreen(m_renderedScreen);
        requestMonitorList();
    });

    m_signalBars = new QLabel(leftBar);
    m_signalBars->setFixedSize(16, 16);
    m_signalBars->setAlignment(Qt::AlignCenter);
    m_signalBars->setStyleSheet(QStringLiteral("background:transparent;"));
    leftRow->addWidget(m_signalBars);
    updateSignalIndicator();

    m_perfPill = new QLabel(QStringLiteral("--ms · 0fps"), leftBar);
    m_perfPill->setObjectName(QStringLiteral("remotePerfPill"));
    I18n::bind(m_perfPill, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "实时延迟与解码帧率"));
    leftRow->addWidget(m_perfPill);

    m_duration = new QLabel(QStringLiteral("00:00:00"), leftBar);
    m_duration->setObjectName(QStringLiteral("remoteDuration"));
    leftRow->addWidget(m_duration);

    installTitleBar(leftBar);
    if (auto *tb = findChild<QWidget *>(QStringLiteral("titleBar")))
        tb->setProperty("remote", true);

    // --- Top bar right actions: remote-audio switch + quick mute icon + debug + "控制中心" pill ---
    m_audioAction = new QAction(this);
    m_audioAction->setCheckable(true);
    m_audioAction->setChecked(!m_state.muted);
    connect(m_audioAction, &QAction::toggled, this, [this](bool enabled) {
        applyAudioMute(!enabled);
        showToast(enabled ? I18n::tr("已开启远程声音") : I18n::tr("已静音远程声音"));
    });

    m_audioButton = new QPushButton(this);
    m_audioButton->setObjectName(QStringLiteral("controlCenterBtn"));
    m_audioButton->setCheckable(true);
    m_audioButton->setIconSize(QSize(14, 14));
    m_audioButton->setCursor(Qt::PointingHandCursor);
    m_audioButton->setFixedHeight(28);
    m_audioButton->setFocusPolicy(Qt::NoFocus);
    I18n::bind(m_audioButton, &QWidget::setToolTip,
               QT_TRANSLATE_NOOP("NyaDesk", "开启或关闭远程声音"));
    connect(m_audioButton, &QPushButton::clicked, m_audioAction, &QAction::toggle);
    addTitleAction(m_audioButton);
    updateAudioButton();

    m_muteButton = new QPushButton(this);
    m_muteButton->setObjectName(QStringLiteral("titleIconBtn"));
    m_muteButton->setFixedSize(28, 28);
    m_muteButton->setIconSize(QSize(15, 15));
    m_muteButton->setCursor(Qt::PointingHandCursor);
    m_muteButton->setFocusPolicy(Qt::NoFocus);
    I18n::bind(m_muteButton, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "切换静音"));
    updateMuteIcon();
    connect(m_muteButton, &QPushButton::clicked, this, [this] {
        applyAudioMute(!m_state.muted);
        m_menu->setState(m_state);
        showToast(m_state.muted ? I18n::tr("已静音远程声音") : I18n::tr("已开启远程声音"));
    });
    addTitleAction(m_muteButton);

    // Floating Android navigation rail (scrcpy style); hidden unless the peer
    // reports Android and the first frame is ready.
    m_androidRail = new AndroidNavRail(m_view);
    m_androidRail->hide();
    connect(m_androidRail, &AndroidNavRail::navKeysRequested, this,
            &RemoteViewWindow::sendAndroidNavKeys);
    connect(m_androidRail, &AndroidNavRail::fullscreenRequested, this,
            &RemoteViewWindow::toggleFullscreen);

    m_debugButton = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "调试"), this);
    m_debugButton->setObjectName(QStringLiteral("controlCenterBtn"));
    AppStyle::bindColorIcon(m_debugButton, QStringLiteral("bug"), QColor(0x1f, 0x23, 0x29), 14);
    m_debugButton->setIconSize(QSize(14, 14));
    m_debugButton->setCursor(Qt::PointingHandCursor);
    m_debugButton->setFixedHeight(28);
    m_debugButton->setFocusPolicy(Qt::NoFocus);
    I18n::bind(m_debugButton, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "打开调试日志与性能诊断（查看丢帧与低帧率原因）"));
    connect(m_debugButton, &QPushButton::clicked, this, [this] {
        DebugLog::showDialog(this, m_sessionId);
    });
    addTitleAction(m_debugButton);

    m_controlCenterButton = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "控制中心"), this);
    m_controlCenterButton->setObjectName(QStringLiteral("controlCenterBtn"));
    AppStyle::bindColorIcon(m_controlCenterButton, QStringLiteral("sliders"), QColor(0x1f, 0x23, 0x29), 14);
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

    connect(m_menu, &ControlCenterMenu::screenSelected, this, &RemoteViewWindow::selectScreen);
    connect(m_menu, &ControlCenterMenu::nextScreenRequested, this, &RemoteViewWindow::selectNextScreen);
    connect(m_menu, &ControlCenterMenu::qualityChanged, this,
            [this](const QString &preset, const QString &res, int fps, int kbps) {
                m_state.qualityPreset = preset;
                m_state.resolution = res;
                m_state.fps = fps;
                m_state.bitrateKbps = kbps;
                m_menu->setState(m_state);
                m_view->setQualityTag(preset == QLatin1String("auto") ? QStringLiteral("auto")
                                                                      : preset);
                sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("quality")},
                                        {QStringLiteral("resolution"), res},
                                        {QStringLiteral("fps"), fps},
                                        {QStringLiteral("bitrate_kbps"), kbps}});
                showToast(I18n::tr("画质已切换：%1 · %2 fps · %3 Mbps · %4")
                              .arg(res.toUpper())
                              .arg(fps)
                              .arg(kbps / 1000)
                              .arg(RemoteViewDetail::codecLabel(m_view->decodedCodecId())));
            });
    connect(m_menu, &ControlCenterMenu::videoCodecRequested, this, [this](int codecId) {
        const bool hevc = codecId == NYADESK_CODEC_HEVC;
        if (hevc && !m_state.hevcAvailable)
            return;
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("quality")},
                                {QStringLiteral("codec"),
                                 hevc ? QStringLiteral("hevc") : QStringLiteral("h264")}});
    });
    connect(m_menu, &ControlCenterMenu::scaleModeChanged, this,
            [this](RemoteView::ScaleMode mode) {
                m_state.scaleMode = mode;
                m_view->setScaleMode(mode);
                positionAndroidRail();
                m_menu->setState(m_state);
                showToast(mode == RemoteView::ScaleMode::Fit ? I18n::tr("窗口：自适应")
                                                             : I18n::tr("窗口：实际大小 1:1"));
            });
    connect(m_menu, &ControlCenterMenu::vsyncToggled, this, [this](bool enabled) {
        m_state.vsync = enabled;
        m_view->setVsyncEnabled(enabled);
        m_menu->setState(m_state);
        showToast(enabled ? I18n::tr("已开启垂直同步 (VSync)")
                          : I18n::tr("已关闭垂直同步 (低延迟高帧率)"));
    });
    connect(m_menu, &ControlCenterMenu::miniWindowToggled, this,
            &RemoteViewWindow::toggleMiniWindow);
    connect(m_menu, &ControlCenterMenu::miniOpacityChanged, this,
            &RemoteViewWindow::applyMiniOpacity);
    connect(m_menu, &ControlCenterMenu::volumeChanged, this, [this](int vol, bool muted) {
        m_state.volume = vol;
        // Do not call setState here: rebuilding the menu while the volume
        // slider is being dragged would destroy the slider under the cursor.
        applyAudioMute(muted);
    });
    connect(m_menu, &ControlCenterMenu::lockOnDisconnectToggled, this, [this](bool enabled) {
        if (!hasEffectiveControl()) {
            m_menu->setState(m_state);
            return;
        }
        m_state.lockOnDisconnect = enabled;
        m_menu->setState(m_state);
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("lock_on_disconnect")},
                                {QStringLiteral("enabled"), enabled}});
        showToast(enabled ? I18n::tr("已开启：远程结束后被控端自动锁屏")
                          : I18n::tr("已关闭：远程结束后自动锁屏"));
    });
    connect(m_menu, &ControlCenterMenu::lockScreenNowRequested, this, [this] {
        if (!hasEffectiveControl())
            return;
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("lock_screen")}});
        showToast(I18n::tr("已向被控端发送锁屏指令"));
    });
    connect(m_menu, &ControlCenterMenu::revokeControlRequested, this,
            &RemoteViewWindow::revokeRemoteControl);
    connect(m_menu, &ControlCenterMenu::muteHostToggled, this, [this](bool enabled) {
        m_state.muteHost = enabled;
        m_menu->setState(m_state);
        showToast(enabled ? I18n::tr("已开启被控端静音运行")
                          : I18n::tr("已关闭被控端静音运行"));
    });
    connect(m_menu, &ControlCenterMenu::privacyModeChanged, this, [this](const QString &mode) {
        if (!hasEffectiveControl()) {
            m_menu->setState(m_state);
            return;
        }
        m_state.privacyMode = mode;
        m_menu->setState(m_state);
        const bool off = (mode == QLatin1String("monitor_off"));
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("monitor_power")},
                                {QStringLiteral("off"), off}});
        showToast(off ? I18n::tr("防窥模式：已发送关闭被控端显示屏")
                      : I18n::tr("防窥模式：已关闭"));
    });
    connect(m_menu, &ControlCenterMenu::sendSystemKeysToggled, this, [this](bool enabled) {
        m_state.sendSystemKeys = enabled;
        m_view->setSendSystemKeys(enabled);
        m_menu->setState(m_state);
        showToast(enabled ? I18n::tr("已开启系统快捷键透传")
                          : I18n::tr("已关闭系统快捷键透传"));
    });
    connect(m_menu, &ControlCenterMenu::clipboardSyncToggled, this, [this](bool enabled) {
        m_state.clipboardSync = enabled;
        sendClipboardSyncIntent();
        m_menu->setState(m_state);
        showToast(enabled ? I18n::tr("已开启双向剪贴板同步")
                          : I18n::tr("已关闭双向剪贴板同步"));
    });
    connect(m_menu, &ControlCenterMenu::mouseModeChanged, this,
            [this](RemoteView::MouseMode mode) {
                m_state.mouseMode = mode;
                m_view->setMouseMode(mode);
                m_menu->setState(m_state);
                const QString name = mode == RemoteView::MouseMode::Smart
                                         ? I18n::tr("智能鼠标")
                                         : (mode == RemoteView::MouseMode::Remote
                                                ? I18n::tr("使用被控端鼠标")
                                                : I18n::tr("使用主控端鼠标"));
                showToast(I18n::tr("鼠标模式：%1").arg(name));
            });
    connect(m_menu, &ControlCenterMenu::keyComboRequested, this,
            [this](const QString &label, const QList<quint16> &codes) {
                m_view->sendKeyCombo(codes);
                showToast(I18n::tr("已发送组合键：%1").arg(label));
            });
    connect(m_menu, &ControlCenterMenu::screenshotRequested, this, [this] {
        QString dir = QSettings().value(QStringLiteral("settings/save_dir")).toString().trimmed();
        if (dir.isEmpty())
            dir = QStandardPaths::writableLocation(QStandardPaths::PicturesLocation);
        if (dir.isEmpty())
            dir = QDir::homePath();
        QDir().mkpath(dir);
        const QString file = allocateScreenshotPath(dir);
        m_view->saveScreenshotAsync(file);
    });
    connect(m_view, &RemoteView::screenshotSaved, this,
            [this](const QString &file, bool ok) {
                showToast(ok ? I18n::tr("截屏已保存：%1").arg(file)
                             : I18n::tr("截屏失败"));
            });
    connect(m_menu, &ControlCenterMenu::viewOnlyToggled, this, [this](bool enabled) {
        setViewOnly(enabled);
    });
    connect(m_menu, &ControlCenterMenu::refreshFrameRequested, this, [this] {
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("force_idr")}});
        showToast(I18n::tr("已请求刷新关键帧"));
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
        DebugLog::showDialog(this, m_sessionId);
    });
    connect(DebugLog::instance(), &DebugLog::forceIdrRequested, this, [this](QWidget *owner) {
        if (owner != this || m_sessionEnded)
            return;
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("force_idr")}});
        showToast(I18n::tr("已请求刷新关键帧"));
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
    AppStyle::bindPixmap(pillDot, QStringLiteral("dot"), QColor(0x22, 0xc5, 0x5e), 10);
    pillDot->setStyleSheet(QStringLiteral("background:transparent;"));
    pillRow->addWidget(pillDot);
    m_floatDuration = new QLabel(QStringLiteral("00:00:00"), m_floatingBar);
    m_floatDuration->setStyleSheet(QStringLiteral("color:#e6edf3;font-size:12px;background:transparent;"));
    pillRow->addWidget(m_floatDuration);
    m_floatMenuBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "控制中心"), m_floatingBar);
    AppStyle::bindColorIcon(m_floatMenuBtn, QStringLiteral("sliders"), QColor(0xff, 0xff, 0xff), 13);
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
    auto *pillExitFs = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "退出全屏"), m_floatingBar);
    AppStyle::bindColorIcon(pillExitFs, QStringLiteral("exit-fullscreen"), QColor(0xc9, 0xd1, 0xd9), 13);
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
    AppStyle::bindPixmap(discIcon, QStringLiteral("wifi-off"), QColor(0xf8, 0x71, 0x71), 20);
    discHead->addWidget(discIcon);
    auto *discTitle = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "远程连接已断开"), m_disconnectBanner);
    discTitle->setStyleSheet(QStringLiteral("font-size:15px;font-weight:700;color:#ffffff;background:transparent;"));
    discHead->addWidget(discTitle);
    discHead->addStretch();
    discCol->addLayout(discHead);
    m_disconnectReason = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "对方已结束远程协助或网络已中断"), m_disconnectBanner);
    m_disconnectReason->setStyleSheet(QStringLiteral("font-size:12px;color:#b6c0ce;background:transparent;"));
    m_disconnectReason->setWordWrap(true);
    m_disconnectReason->setTextFormat(Qt::PlainText);
    discCol->addWidget(m_disconnectReason);
    auto *discBtns = new QHBoxLayout();
    discBtns->setSpacing(10);
    auto *reconnectBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "重新连接"), m_disconnectBanner);
    reconnectBtn->setObjectName(QStringLiteral("reconnectBtn"));
    AppStyle::bindColorIcon(reconnectBtn, QStringLiteral("refresh"), QColor(0xff, 0xff, 0xff), 14);
    reconnectBtn->setIconSize(QSize(14, 14));
    reconnectBtn->setCursor(Qt::PointingHandCursor);
    connect(reconnectBtn, &QPushButton::clicked, this, [this] {
        emit reconnectRequested();
    });
    discBtns->addWidget(reconnectBtn);
    auto *closeDiscBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "关闭窗口"), m_disconnectBanner);
    closeDiscBtn->setObjectName(QStringLiteral("closeDiscBtn"));
    AppStyle::bindColorIcon(closeDiscBtn, QStringLiteral("close"), QColor(0xe6, 0xed, 0xf3), 13);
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
        if (!m_sessionEnded && m_controlAllowed && m_net)
            m_net->sendInput(m_sessionId, ev);
    });
    connect(m_view, &RemoteView::fullscreenShortcut, this, &RemoteViewWindow::toggleFullscreen);
    connect(m_view, &RemoteView::escapePressed, this, [this] {
        if (m_state.fullscreen)
            toggleFullscreen();
    });
    connect(m_view, &RemoteView::nextScreenShortcut, this, &RemoteViewWindow::selectNextScreen);
    connect(m_view, &RemoteView::miniWindowShortcut, this, [this] {
        toggleMiniWindow(!m_state.miniWindow);
    });
    connect(m_view, &RemoteView::viewOnlyShortcut, this, [this] {
        setViewOnly(!m_state.viewOnly);
    });
    connect(m_view, &RemoteView::toggleFloatBallShortcut, this, [this] {
        m_state.hideFloatBallInFullscreen = !m_state.hideFloatBallInFullscreen;
        m_menu->setState(m_state);
        updateFloatingBarVisibility();
    });
    connect(m_view, &RemoteView::screenChanged, this, [this](int index) {
        m_renderedScreen = index;
        m_frameReady = true;
        updateAndroidNav();
        positionAndroidRail();
        if (m_requestedScreen >= 0 && m_requestedScreen != index)
            return;
        m_requestedScreen = -1;
        m_screenSwitchTimer.stop();
        updateSelectedScreen(index);
    });
    connect(m_view, &RemoteView::sourceSizeChanged, this, [this](const QSize &size) {
        m_frameReady = size.isValid() && !size.isEmpty() && !m_sessionEnded;
        updateAndroidNav();
        applyAndroidWindowOrientation(size);
        positionAndroidRail();
    }, Qt::QueuedConnection);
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

    setPermission(true, false);
    if (m_net)
        m_net->setAudioMuted(m_state.muted);
    m_menu->setState(m_state);
    m_view->setFocus();

    connect(Preferences::instance(), &Preferences::themeChanged, this, [this] {
        rebuildScreenTabs();
        updateMuteIcon();
    });
    I18n::update(this, [this] {
        rebuildScreenTabs();
        updateSignalIndicator();
        updateMuteIcon();
        updateAudioButton();
        m_floatingBar->adjustSize();
        if (m_disconnectBanner->isVisible()) {
            m_disconnectBanner->adjustSize();
            positionDisconnectBanner();
        }
    });
    QTimer::singleShot(350, this, &RemoteViewWindow::requestMonitorList);
}

RemoteViewWindow::~RemoteViewWindow() { detachVideoSink(); }

void RemoteViewWindow::detachVideoSink() {
    if (!m_videoGate)
        return;
    if (m_net)
        m_net->setVideoPacketSink(m_sessionId.toULongLong(), nullptr);
    auto gate = std::move(m_videoGate);
    std::lock_guard<std::mutex> lock(gate->mu);
    gate->view = nullptr;
}

void RemoteViewWindow::sendControl(const QJsonObject &params) {
    if (m_sessionEnded || !m_net)
        return;
    // Single gate for session-permission sensitive requests: even if a menu
    // action or a stale UI state slips through, a view-only session must not
    // send clipboard contents or lock-screen requests to the controlled side.
    const QString action = params.value(QStringLiteral("action")).toString();
    if (action == QLatin1String("clipboard") || action == QLatin1String("lock_screen")) {
        if (!hasEffectiveControl())
            return;
    } else if (action == QLatin1String("clipboard_sync") &&
               params.value(QStringLiteral("enabled")).toBool() && !hasEffectiveControl()) {
        return;
    }
    m_net->sendSessionControl(m_sessionId, params);
}

bool RemoteViewWindow::hasControlGrant() const {
    return !m_sessionEnded && !m_controlRevoked && m_viewAllowed && m_controlAllowed;
}

bool RemoteViewWindow::hasEffectiveControl() const {
    return hasControlGrant() && !m_state.viewOnly;
}

void RemoteViewWindow::sendClipboardSyncIntent() {
    const bool enabled = m_state.clipboardSync && hasEffectiveControl();
    sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("clipboard_sync")},
                            {QStringLiteral("enabled"), enabled}});
}

void RemoteViewWindow::setViewOnly(bool enabled) {
    if (m_state.viewOnly == enabled)
        return;

    if (!enabled && m_controlRevoked) {
        // Revoking control is a one-way action for this session: the grant is
        // not silently reclaimed just because net re-sends control=true.
        showToast(I18n::tr("键鼠控制已撤销，本会话将仅观看画面"));
        return;
    }

    if (enabled) {
        // Queue revocations before changing local state or accepting further clipboard changes.
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("clipboard_sync")},
                                {QStringLiteral("enabled"), false}});
        if (hasControlGrant() && m_state.lockOnDisconnect) {
            sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("lock_on_disconnect")},
                                    {QStringLiteral("enabled"), false}});
        }
        m_state.lockOnDisconnect = false;
    }

    m_state.viewOnly = enabled;
    m_state.hostControlGranted = hasControlGrant();
    m_state.hostControlAllowed = hasEffectiveControl();
    m_view->setControlEnabled(m_state.hostControlAllowed);
    m_menu->setState(m_state);
    updateAndroidNav();
    if (!enabled)
        sendClipboardSyncIntent();
    showToast(enabled ? I18n::tr("已进入观看模式（键鼠输入已暂停）")
                      : I18n::tr("已恢复远程控制"));
}

void RemoteViewWindow::revokeRemoteControl() {
    if (m_sessionEnded || !hasControlGrant())
        return;
    // Ask the controlling side to drop its keyboard/mouse grant while keeping
    // the video stream. `control_revoked` is the existing session.control
    // action from proto/protocol.md; no new wire field is introduced.
    sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("control_revoked")}});
    if (!m_state.viewOnly)
        setViewOnly(true);
    m_controlRevoked = true;
    m_state.hostControlGranted = false;
    m_state.hostControlAllowed = false;
    m_view->setControlEnabled(false);
    m_menu->setState(m_state);
    updateAndroidNav();
    showToast(I18n::tr("已撤销键鼠控制，继续观看画面"));
}

void RemoteViewWindow::handleControlEvent(const QJsonObject &data) {
    if (m_sessionEnded)
        return;
    const QString action = data.value(QStringLiteral("action")).toString();
    if (action == QLatin1String("control_revoked")) {
        setPermission(m_viewAllowed, false);
        m_controlRevoked = true;
        m_state.hostControlGranted = false;
        m_state.hostControlAllowed = false;
        m_view->setControlEnabled(false);
        m_menu->setState(m_state);
        updateAndroidNav();
        return;
    }
    if (action == QLatin1String("host_stats")) {
        DebugLog::instance()->updateHostPerf(m_sessionId, data);
        return;
    }
    if (action == QLatin1String("clipboard")) {
        if (!canSyncClipboard())
            return;
        const QString text = data.value(QStringLiteral("text")).toString();
        const QByteArray utf8 = text.toUtf8();
        if (utf8.isEmpty() || utf8.size() > 65536)
            return;
        const QByteArray hash = QCryptographicHash::hash(utf8, QCryptographicHash::Sha256);
        if (hash == m_lastClipboardHash)
            return;
        m_lastClipboardHash = hash;
        if (QClipboard *cb = QGuiApplication::clipboard()) {
            auto *mime = new QMimeData;
            mime->setText(text);
            mime->setData(kRemoteClipboardFormat, QByteArrayLiteral("1"));
            cb->setMimeData(mime);
        }
        return;
    }
    if (action == QLatin1String("monitors")) {
        m_state.monitors.clear();
        const QJsonArray arr = data.value(QStringLiteral("monitors")).toArray();
        for (const QJsonValue &val : arr) {
            const QJsonObject o = val.toObject();
            RemoteMonitorInfo info;
            info.index = o.value(QStringLiteral("index")).toInt(-1);
            if (info.index < 0 || info.index > 255)
                continue;
            info.name = o.value(QStringLiteral("name")).toString();
            info.width = o.value(QStringLiteral("width")).toInt();
            info.height = o.value(QStringLiteral("height")).toInt();
            info.primary = o.value(QStringLiteral("primary")).toBool();
            m_state.monitors.append(info);
        }
        if (m_requestedScreen < 0) {
            m_state.currentScreen = m_renderedScreen >= 0
                                        ? m_renderedScreen
                                        : data.value(QStringLiteral("current")).toInt(0);
        }
        rebuildScreenTabs();
        m_menu->setState(m_state);
    }
}

void RemoteViewWindow::setPermission(bool view, bool control) {
    const bool hadEffectiveControl = hasEffectiveControl();
    const bool hasNewControlGrant = view && control && !m_sessionEnded;
    if (hadEffectiveControl && !hasNewControlGrant) {
        sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("clipboard_sync")},
                                {QStringLiteral("enabled"), false}});
    }
    m_viewAllowed = view;
    m_controlAllowed = control;
    m_state.hostControlGranted = hasControlGrant();
    m_state.hostControlAllowed = hasEffectiveControl();
    m_view->setControlEnabled(m_state.hostControlAllowed);
    m_screenTabs->setEnabled(!m_sessionEnded && view);
    m_menu->setState(m_state);
    updateAndroidNav();
    if (!view)
        m_view->clear();
    if (!hadEffectiveControl && hasEffectiveControl())
        sendClipboardSyncIntent();
}

void RemoteViewWindow::setStatus(double rttMs, const QString &addr, const QString &transport) {
    m_rttMs = rttMs;
    if (!transport.isEmpty()) {
        m_transport = transport;
        m_view->setTransport(transport);
    }
    updateSignalIndicator();
    updatePerfPill();
    if (!addr.isEmpty())
        m_view->setRemoteAddr(addr);
    m_view->setStatistics(m_rttMs, m_state.showStats);
}

void RemoteViewWindow::notifyRemoteDisconnected(const QString &reason) {
    m_sessionEnded = true;
    m_peerPlatform.clear();
    m_frameReady = false;
    resetAndroidWindowOrientation();
    m_state.hostControlGranted = false;
    m_state.hostControlAllowed = false;
    m_menu->setState(m_state);
    updateAndroidNav();
    detachVideoSink();
    m_screenTabs->setEnabled(false);
    m_screenSwitchTimer.stop();
    m_clock.stop();
    m_view->setControlEnabled(false);
    if (m_userDisconnected)
        return;
    if (m_disconnectReason) {
        m_disconnectReason->setText(
            reason.trimmed().isEmpty() ? I18n::tr("对方已结束远程协助或网络已中断")
                                       : reason.trimmed());
    }
    if (m_disconnectBanner) {
        m_disconnectBanner->adjustSize();
        positionDisconnectBanner();
        m_disconnectBanner->show();
        m_disconnectBanner->raise();
    }
}

void RemoteViewWindow::rebuildScreenTabs() {
    const QSignalBlocker blocker(m_screenTabs);
    while (m_screenTabs->count() > 0)
        m_screenTabs->removeTab(m_screenTabs->count() - 1);

    const auto icon = Icons::icon(QStringLiteral("monitor"), QColor(0x3c, 0x40, 0x48), 14);
    for (const auto &monitor : m_state.monitors) {
        const QString label = monitor.primary
                                  ? I18n::tr("主屏幕 %1").arg(monitor.index + 1)
                                  : I18n::tr("显示器 %1").arg(monitor.index + 1);
        const QString name = monitor.name.trimmed();
        const bool hasFriendlyName = !name.isEmpty() && !name.startsWith(QStringLiteral(R"(\\.\DISPLAY)"));
        const QString caption = hasFriendlyName ? QStringLiteral("%1 (%2)").arg(label, name) : label;
        const int tab = m_screenTabs->addTab(icon, caption);
        m_screenTabs->setTabData(tab, monitor.index);
        m_screenTabs->setTabToolTip(tab, QStringLiteral("%1 · %2 × %3")
                                           .arg(caption.toHtmlEscaped()).arg(monitor.width).arg(monitor.height));
        if (monitor.index == m_state.currentScreen)
            m_screenTabs->setCurrentIndex(tab);
    }
    if (m_screenTabs->count() == 0) {
        const int tab = m_screenTabs->addTab(icon, I18n::tr("显示器 %1").arg(m_state.currentScreen + 1));
        m_screenTabs->setTabData(tab, m_state.currentScreen);
    }
}

void RemoteViewWindow::updateSelectedScreen(int index) {
    m_state.currentScreen = index;
    const QSignalBlocker blocker(m_screenTabs);
    for (int tab = 0; tab < m_screenTabs->count(); ++tab) {
        if (m_screenTabs->tabData(tab).toInt() == index) {
            m_screenTabs->setCurrentIndex(tab);
            m_menu->setState(m_state);
            return;
        }
    }
    if (m_state.monitors.isEmpty())
        rebuildScreenTabs();
    m_menu->setState(m_state);
}

void RemoteViewWindow::selectScreen(int index) {
    if (m_sessionEnded || !m_viewAllowed || index == m_state.currentScreen)
        return;
    m_requestedScreen = index;
    updateSelectedScreen(index);
    m_screenSwitchTimer.start();
    sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("screen")},
                            {QStringLiteral("index"), index}});
}

void RemoteViewWindow::selectNextScreen() {
    if (m_screenTabs->count() > 1) {
        const int next = (m_screenTabs->currentIndex() + 1) % m_screenTabs->count();
        selectScreen(m_screenTabs->tabData(next).toInt());
    }
}

void RemoteViewWindow::requestMonitorList() {
    sendControl(QJsonObject{{QStringLiteral("action"), QStringLiteral("list_monitors")}});
}

void RemoteViewWindow::updateSignalIndicator() {
    if (!m_signalBars)
        return;
    int level = 0;
    QColor color(0x9a, 0xa0, 0xa8);
    const bool relay = m_transport == QLatin1String("relay");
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
        m_signalBars->setToolTip((relay ? I18n::tr("中继 · 延迟 %1 ms")
                                        : I18n::tr("UDP P2P · 延迟 %1 ms")).arg(qRound(m_rttMs)));
    } else {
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

void RemoteViewWindow::updateAudioButton() {
    if (!m_audioButton)
        return;
    const bool enabled = !m_state.muted;
    // The caption follows the state: 声音 when audible, 静音 when muted.
    const QString text = enabled ? I18n::tr("声音") : I18n::tr("静音");
    {
        const QSignalBlocker actionBlocker(m_audioAction);
        if (m_audioAction) {
            m_audioAction->setChecked(enabled);
            m_audioAction->setText(text);
        }
    }
    const QSignalBlocker buttonBlocker(m_audioButton);
    m_audioButton->setChecked(enabled);
    m_audioButton->setText(text);
    m_audioButton->setIcon(Icons::icon(
        enabled ? QStringLiteral("volume-on") : QStringLiteral("volume-off"),
        QColor(0x1f, 0x23, 0x29), 14));
}

void RemoteViewWindow::applyAudioMute(bool muted) {
    m_state.muted = muted;
    if (m_net)
        m_net->setAudioMuted(muted);
    updateMuteIcon();
    updateAudioButton();
}

bool RemoteViewWindow::canSyncClipboard() const {
    return !m_sessionEnded && m_state.clipboardSync && m_viewAllowed && m_controlAllowed &&
           !m_state.viewOnly && isActiveWindow();
}

void RemoteViewWindow::onLocalClipboardChanged() {
    if (!canSyncClipboard())
        return;
    QClipboard *cb = QGuiApplication::clipboard();
    if (!cb)
        return;
    const QMimeData *mime = cb->mimeData();
    if (!mime || mime->hasFormat(kRemoteClipboardFormat))
        return;
    const QString text = mime->text();
    const QByteArray utf8 = text.toUtf8();
    if (utf8.isEmpty() || utf8.size() > 65536)
        return;
    const QByteArray hash = QCryptographicHash::hash(utf8, QCryptographicHash::Sha256);
    if (hash == m_lastClipboardHash || !canSyncClipboard())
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

void RemoteViewWindow::setVideoCodecs(const QJsonArray &codecs) {
    m_state.hevcAvailable = codecs.contains(QStringLiteral("hevc"))
                            && nyadesk_decoder_supports_hevc();
    m_menu->setState(m_state);
}

void RemoteViewWindow::setPeerPlatform(const QString &platform) {
    const QString name = platform.trimmed();
    if (name == m_peerPlatform)
        return;
    m_peerPlatform = name;
    resetAndroidWindowOrientation();
    updateAndroidNav();
    applyAndroidWindowOrientation(m_view->sourceSize());
}

void RemoteViewWindow::updateAndroidNav() {
    const bool android =
        m_peerPlatform.compare(QStringLiteral("Android"), Qt::CaseInsensitive) == 0;
    m_state.peerAndroid = android;
    m_state.videoReady = m_frameReady;
    if (m_menu)
        m_menu->setState(m_state);
    if (!m_androidRail)
        return;
    const bool show = android && !m_sessionEnded && m_frameReady;
    m_androidRail->setControlEnabled(hasEffectiveControl());
    m_androidRail->setFullscreen(m_state.fullscreen);
    m_androidRail->setVisible(show);
    if (show) {
        positionAndroidRail();
        m_androidRail->raise();
    }
}

void RemoteViewWindow::positionAndroidRail() {
    if (!m_androidRail || !m_view)
        return;
    m_androidRail->placeIn(m_view->videoRect());
}

void RemoteViewWindow::resetAndroidWindowOrientation() {
    m_appliedOrientation = AppliedOrientation::None;
}

void RemoteViewWindow::applyAndroidWindowOrientation(const QSize &sourceSize) {
    if (m_sessionEnded || sourceSize.isEmpty() || !sourceSize.isValid())
        return;
    if (m_peerPlatform.compare(QStringLiteral("Android"), Qt::CaseInsensitive) != 0)
        return;
    // Fullscreen and the mini window own their geometry; re-evaluate on exit.
    if (m_state.fullscreen || m_state.miniWindow)
        return;

    const bool portrait = sourceSize.height() > sourceSize.width();
    const AppliedOrientation desired =
        portrait ? AppliedOrientation::Portrait : AppliedOrientation::Landscape;
    // Only react to an actual orientation change (or the first frame), so a
    // window resized by hand is never repeatedly overridden.
    if (m_appliedOrientation == desired)
        return;

    const QScreen *targetScreen = screen();
    if (!targetScreen)
        targetScreen = QGuiApplication::primaryScreen();
    const QRect avail = targetScreen ? targetScreen->availableGeometry()
                                     : QRect(0, 0, 1920, 1080);

    int targetWidth = 0;
    int videoHeight = 0;
    // resize() sizes the client area; keep room for the 40px title bar so the
    // video itself, not the decorated window, matches the source ratio.
    constexpr int kTitleBarHeight = 40;
    if (portrait) {
        videoHeight = qRound(avail.height() * 0.85);
        targetWidth = qRound(videoHeight * double(sourceSize.width()) / double(sourceSize.height()));
        targetWidth = qMax(300, targetWidth);
        if (targetWidth > qRound(avail.width() * 0.9)) {
            targetWidth = qRound(avail.width() * 0.9);
            videoHeight =
                qRound(targetWidth * double(sourceSize.height()) / double(sourceSize.width()));
        }
    } else {
        videoHeight = qMin(qRound(avail.height() * 0.8), 860);
        targetWidth = qRound(videoHeight * double(sourceSize.width()) / double(sourceSize.height()));
        targetWidth = qMax(640, targetWidth);
        if (targetWidth > qRound(avail.width() * 0.9)) {
            targetWidth = qRound(avail.width() * 0.9);
            videoHeight =
                qRound(targetWidth * double(sourceSize.height()) / double(sourceSize.width()));
        }
    }

    resize(targetWidth, videoHeight + kTitleBarHeight);
    const QRect frame = frameGeometry();
    if (avail.isValid() && !avail.contains(frame)) {
        move(avail.x() + qMax(0, (avail.width() - frame.width()) / 2),
             avail.y() + qMax(0, (avail.height() - frame.height()) / 2));
    }
    m_appliedOrientation = desired;
    positionAndroidRail();
}

void RemoteViewWindow::sendAndroidNavKeys(const QList<quint16> &codes) {
    if (m_sessionEnded || !hasEffectiveControl() || !m_view->controlEnabled())
        return;
    // Deliberately bypasses the sendSystemKeys filter: these are Android
    // navigation actions, not local system hotkeys.
    m_view->sendKeyCombo(codes);
}

void RemoteViewWindow::openControlCenter(QWidget *anchor) {
    m_controlCenterButton->setChecked(anchor == m_controlCenterButton);
    m_state.videoCodec = m_view->decodedCodecId();
    m_menu->setState(m_state);
    m_menu->popupBelow(anchor);
    requestMonitorList();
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
    if (m_androidRail) {
        m_androidRail->setFullscreen(m_state.fullscreen);
        positionAndroidRail();
    }
    if (!m_state.fullscreen)
        applyAndroidWindowOrientation(m_view->sourceSize());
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
        showToast(I18n::tr("已开启小窗置顶模式 (Ctrl+Alt+U 退出)"));
    } else {
        setWindowFlag(Qt::WindowStaysOnTopHint, false);
        setWindowOpacity(1.0);
        show();
        if (m_normalGeometry.isValid())
            setGeometry(m_normalGeometry);
        applyAndroidWindowOrientation(m_view->sourceSize());
        showToast(I18n::tr("已退出小窗模式"));
    }
    m_menu->setState(m_state);
}

void RemoteViewWindow::applyMiniOpacity(int percent) {
    m_state.miniOpacity = qBound(30, percent, 100);
    if (m_state.miniWindow)
        setWindowOpacity(double(m_state.miniOpacity) / 100.0);
    m_menu->setState(m_state);
    showToast(I18n::tr("小窗不透明度：%1%").arg(m_state.miniOpacity));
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
    positionAndroidRail();
}

void RemoteViewWindow::requestDisconnect() {
    m_userDisconnected = true;
    close();
}

void RemoteViewWindow::closeEvent(QCloseEvent *event) {
    m_view->setControlEnabled(false);
    m_peerPlatform.clear();
    m_frameReady = false;
    resetAndroidWindowOrientation();
    updateAndroidNav();
    detachVideoSink();
    m_view->clear();
    if (m_net && !m_sessionEnded) {
        m_sessionEnded = true;
        m_net->closeSession(m_sessionId);
    }
    emit closed(m_sessionId);
    FramelessWindow::closeEvent(event);
}
