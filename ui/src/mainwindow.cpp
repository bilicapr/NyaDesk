#include "mainwindow.h"

#include <QClipboard>
#include <QCloseEvent>
#include <QColor>
#include <QCoreApplication>
#include <QElapsedTimer>
#include <QFrame>
#include <QGuiApplication>
#include <QHBoxLayout>
#include <QIcon>
#include <QJsonArray>
#include <QLabel>
#include <QListWidget>
#include <QMenu>
#include <QMessageBox>
#include <QPushButton>
#include <QRegularExpression>
#include <QSettings>
#include <QStackedWidget>
#include <QSystemTrayIcon>
#include <QThread>
#include <QTimer>
#include <QVBoxLayout>
#include <QWidget>

#include "approvalpopup.h"
#include "debuglog.h"
#include "icons.h"
#include "netclient.h"
#include "pages.h"
#include "processmanager.h"
#include "remoteviewwindow.h"

MainWindow::MainWindow(QWidget *parent) : FramelessWindow(parent) {
    setWindowTitle(QStringLiteral("NyaDesk"));
    resize(980, 660);

    auto *central = new QWidget(this);
    central->setObjectName(QStringLiteral("contentRoot"));
    auto *rootLayout = new QHBoxLayout(central);
    rootLayout->setContentsMargins(0, 0, 0, 0);
    rootLayout->setSpacing(0);

    // --- 左侧导航 ---
    auto *sidebar = new QWidget(central);
    sidebar->setObjectName(QStringLiteral("sidebar"));
    sidebar->setFixedWidth(208);
    auto *sideLayout = new QVBoxLayout(sidebar);
    sideLayout->setContentsMargins(10, 18, 10, 16);
    sideLayout->setSpacing(8);

    auto *appTitle = new QLabel(QStringLiteral("NyaDesk"), sidebar);
    appTitle->setObjectName(QStringLiteral("appTitle"));
    sideLayout->addWidget(appTitle);
    sideLayout->addSpacing(8);

    m_nav = new QListWidget(sidebar);
    m_nav->setObjectName(QStringLiteral("nav"));
    m_nav->setFrameShape(QFrame::NoFrame);
    m_nav->setVerticalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    m_nav->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);
    m_nav->setIconSize(QSize(16, 16));

    auto addHeader = [this](const QString &text) {
        auto *item = new QListWidgetItem(text, m_nav);
        item->setFlags(Qt::NoItemFlags);
        item->setSizeHint(QSize(0, 30));
    };
    auto addPage = [this](const QString &iconName, const QString &text, int page) {
        auto *item = new QListWidgetItem(text, m_nav);
        item->setData(Qt::UserRole, page);
        item->setData(Qt::UserRole + 1, iconName);
        item->setIcon(Icons::icon(iconName, QColor(0x3c, 0x40, 0x48), 16));
        item->setSizeHint(QSize(0, 38));
    };
    addHeader(QStringLiteral("远程协助"));
    addPage(QStringLiteral("link"), QStringLiteral("开始协助"), 0);
    addPage(QStringLiteral("bookmark-star"), QStringLiteral("收藏设备"), 1);
    sideLayout->addWidget(m_nav);

    m_signalRow = new QWidget(sidebar);
    auto *sigLayout = new QHBoxLayout(m_signalRow);
    sigLayout->setContentsMargins(16, 6, 12, 6);
    sigLayout->setSpacing(6);
    m_signalIcon = new QLabel(m_signalRow);
    m_signalIcon->setFixedSize(16, 16);
    m_signalIcon->setAlignment(Qt::AlignCenter);
    m_signalIcon->setStyleSheet(QStringLiteral("background:transparent;"));
    m_signalText = new QLabel(QStringLiteral("正在连接信令…"), m_signalRow);
    m_signalText->setStyleSheet(QStringLiteral("color:#d97706;font-size:12px;background:transparent;"));
    sigLayout->addWidget(m_signalIcon);
    sigLayout->addWidget(m_signalText, 1);
    sideLayout->addWidget(m_signalRow);
    setSignalingBadge(false, true);

    m_debugButton = new QPushButton(QStringLiteral("调试日志"), sidebar);
    m_debugButton->setObjectName(QStringLiteral("navButton"));
    m_debugButton->setIcon(Icons::icon(QStringLiteral("bug"), QColor(0x3c, 0x40, 0x48), 15));
    m_debugButton->setIconSize(QSize(15, 15));
    m_debugButton->setCursor(Qt::PointingHandCursor);
    connect(m_debugButton, &QPushButton::clicked, this, [this] {
        DebugLog::showDialog(this);
    });
    sideLayout->addWidget(m_debugButton);

    m_settingsButton = new QPushButton(QStringLiteral("设置"), sidebar);
    m_settingsButton->setObjectName(QStringLiteral("navButton"));
    m_settingsButton->setIcon(Icons::icon(QStringLiteral("settings"), QColor(0x3c, 0x40, 0x48), 15));
    m_settingsButton->setIconSize(QSize(15, 15));
    m_settingsButton->setCheckable(true);
    m_settingsButton->setCursor(Qt::PointingHandCursor);
    sideLayout->addWidget(m_settingsButton);

    rootLayout->addWidget(sidebar);

    // --- 右侧页面 ---
    auto *rightPane = new QWidget(central);
    auto *rightLayout = new QVBoxLayout(rightPane);
    rightLayout->setContentsMargins(0, 0, 0, 0);
    rightLayout->setSpacing(0);

    // 被控端常驻提示条：让用户随时知道本机正在被远程控制，并可直接断开。
    m_controlledBar = new QWidget(rightPane);
    m_controlledBar->setObjectName(QStringLiteral("controlledBar"));
    m_controlledBar->setStyleSheet(QStringLiteral(
        "#controlledBar{background:#2b6cf7;}"
        "#controlledBar QLabel{color:#ffffff;background:transparent;font-size:13px;}"
        "#controlledDisconnect{color:#ffffff;background:rgba(255,255,255,0.18);"
        "border:1px solid rgba(255,255,255,0.55);border-radius:6px;padding:4px 14px;}"
        "#controlledDisconnect:hover{background:rgba(255,255,255,0.32);}"));
    auto *barLayout = new QHBoxLayout(m_controlledBar);
    barLayout->setContentsMargins(16, 8, 16, 8);
    barLayout->setSpacing(12);
    auto *barDot = new QLabel(QStringLiteral("●"), m_controlledBar);
    barDot->setStyleSheet(QStringLiteral("color:#7dd3fc;font-size:12px;background:transparent;"));
    barLayout->addWidget(barDot);
    m_controlledText = new QLabel(QStringLiteral("本机正被远程控制"), m_controlledBar);
    barLayout->addWidget(m_controlledText, 1);
    m_controlledDisconnect = new QPushButton(QStringLiteral("断开"), m_controlledBar);
    m_controlledDisconnect->setObjectName(QStringLiteral("controlledDisconnect"));
    m_controlledDisconnect->setCursor(Qt::PointingHandCursor);
    connect(m_controlledDisconnect, &QPushButton::clicked, this, [this] {
        if (!m_controlledSessionId.isEmpty() && m_net && m_net->isConnected())
            m_net->closeSession(m_controlledSessionId);
        hideControlledBanner();
    });
    barLayout->addWidget(m_controlledDisconnect);
    m_controlledBar->setVisible(false);
    rightLayout->addWidget(m_controlledBar);

    m_pages = new QStackedWidget(rightPane);
    m_assist = new AssistPage(m_pages);
    m_favorites = new FavoritesPage(m_pages);
    m_settings = new SettingsPage(m_pages);
    m_pages->addWidget(m_assist);    // 0
    m_pages->addWidget(m_favorites); // 1
    m_pages->addWidget(m_settings);  // 2
    rightLayout->addWidget(m_pages, 1);
    rootLayout->addWidget(rightPane, 1);

    setCentralWidget(central);

    auto *titleLeft = new QWidget(this);
    auto *titleRow = new QHBoxLayout(titleLeft);
    titleRow->setContentsMargins(2, 0, 0, 0);
    titleRow->setSpacing(8);
    auto *icon = new QLabel(titleLeft);
    icon->setPixmap(QIcon(QStringLiteral(":/nyadesk.png")).pixmap(20, 20));
    titleRow->addWidget(icon);
    auto *titleText = new QLabel(QStringLiteral("NyaDesk"), titleLeft);
    titleText->setObjectName(QStringLiteral("titleText"));
    titleRow->addWidget(titleText);
    installTitleBar(titleLeft);

    connect(m_nav, &QListWidget::currentRowChanged, this, [this](int row) {
        if (row < 0) {
            updateNavIcons();
            return;
        }
        const QVariant page = m_nav->item(row)->data(Qt::UserRole);
        if (!page.isValid())
            return;
        m_settingsButton->setChecked(false);
        m_pages->setCurrentIndex(page.toInt());
        updateNavIcons();
    });
    connect(m_settingsButton, &QPushButton::toggled, this, [this](bool checked) {
        m_settingsButton->setIcon(Icons::icon(
            QStringLiteral("settings"),
            checked ? QColor(0x2b, 0x6c, 0xf7) : QColor(0x3c, 0x40, 0x48), 15));
        if (!checked)
            return;
        m_nav->clearSelection();
        m_nav->setCurrentRow(-1);
        m_pages->setCurrentIndex(2);
    });

    // --- IPC 与页面信号 ---
    m_net = new NetClient(this);
    connect(m_net, &NetClient::daemonConnected, this, &MainWindow::onDaemonConnected);
    connect(m_net, &NetClient::daemonDisconnected, this,
            &MainWindow::onDaemonDisconnected);
    connect(m_net, &NetClient::connectFailed, this, &MainWindow::onDaemonConnectFailed);
    connect(m_net, &NetClient::response, this, &MainWindow::onResponse);
    connect(m_net, &NetClient::eventReceived, this, &MainWindow::onEvent);
    connect(m_net, &NetClient::videoFrame, this, [this](const QByteArray &payload) {
        if (m_remoteWindow)
            m_remoteWindow->handleVideoFrame(payload);
    });
    connect(m_net, &NetClient::errorOccurred, this, &MainWindow::onError);

    connect(m_assist, &AssistPage::connectRequested, this, &MainWindow::onConnectRequested);
    connect(m_assist, &AssistPage::cancelRequested, this, &MainWindow::onCancelConnectRequested);
    connect(m_assist, &AssistPage::policyChanged, this, &MainWindow::onPolicyChanged);
    connect(m_assist, &AssistPage::favoritesChanged, m_favorites, &FavoritesPage::reload);
    connect(m_assist, &AssistPage::busyChanged, m_favorites, &FavoritesPage::setBusy);
    connect(m_favorites, &FavoritesPage::favoritesChanged, m_assist, &AssistPage::refreshRecents);
    connect(m_favorites, &FavoritesPage::connectRequested, this,
            [this](const QString &deviceId, const QString &pairingCode) {
                // 发起连接时自动切回开始协助页，方便查看连接进度或取消。
                m_settingsButton->setChecked(false);
                m_nav->setCurrentRow(1);
                onConnectRequested(deviceId, pairingCode);
            });
    connect(m_assist, &AssistPage::pairingRequested, this, [this] {
        if (!m_net->isConnected()) {
            appendLog(QStringLiteral("守护进程未连接，操作已忽略。"));
            return;
        }
        const QString id = m_net->sendRequest(QStringLiteral("pairing.create"), {});
        m_pending.insert(id, QStringLiteral("pairing.create"));
    });
    auto syncPairingPolicy = [this](const QString &refresh, const QString &mode,
                                    const QString &customCode) {
        m_assist->setPairingPolicy(refresh, mode, customCode);
        m_settings->setPairingPolicy(refresh, mode, customCode);
        if (!m_net->isConnected()) {
            appendLog(QStringLiteral("守护进程未连接，验证码策略未保存。"));
            return;
        }
        QJsonObject params{
            {QStringLiteral("pairing_refresh"), refresh},
            {QStringLiteral("pairing_mode"), mode},
            {QStringLiteral("pairing_custom_code"), customCode},
        };
        const QString id = m_net->sendRequest(QStringLiteral("settings.update"), params);
        m_pending.insert(id, QStringLiteral("pairing.policy"));
    };
    connect(m_assist, &AssistPage::pairingPolicyChanged, this, syncPairingPolicy);
    connect(m_settings, &SettingsPage::pairingPolicyChanged, this, syncPairingPolicy);
    connect(m_settings, &SettingsPage::policyChanged, this, &MainWindow::onPolicyChanged);
    connect(m_settings, &SettingsPage::saveRequested, this,
            [this](const QString &url, const QStringList &stun, int fps, int bitrateKbps,
                   const QString &resolution, const QString &codec, bool allowInsecureHttp,
                   bool preferPhysicalUdp) {
#ifndef Q_OS_WIN
                Q_UNUSED(preferPhysicalUdp);
#endif
                if (!m_net->isConnected()) {
                    m_settings->setSaveResult(false, QStringLiteral("守护进程未连接"));
                    return;
                }
                QJsonObject params{
                    {QStringLiteral("server_url"), url},
                    {QStringLiteral("stun"), QJsonArray::fromStringList(stun)},
                    {QStringLiteral("fps"), fps},
                    {QStringLiteral("bitrate_kbps"), bitrateKbps},
                    {QStringLiteral("resolution"), resolution},
                    {QStringLiteral("codec"), codec},
                    {QStringLiteral("allow_insecure_http"), allowInsecureHttp},
#ifdef Q_OS_WIN
                    {QStringLiteral("prefer_physical_udp"), preferPhysicalUdp},
#endif
                };
                const QString id =
                    m_net->sendRequest(QStringLiteral("settings.update"), params);
                m_pending.insert(id, QStringLiteral("settings.update"));
            });

    m_nav->setCurrentRow(1);
    setupTrayIcon();

    m_profile = qEnvironmentVariable("NYADESK_PROFILE", QStringLiteral("default"));
    m_procs = new ProcessManager(this);
    m_attachTimer = new QTimer(this);
    m_attachTimer->setInterval(40);
    connect(m_attachTimer, &QTimer::timeout, this, &MainWindow::tryAttachDaemon);
    connect(qApp, &QCoreApplication::aboutToQuit, this, [this] {
        m_quitting = true;
        if (m_tray)
            m_tray->hide();
        if (m_procs)
            m_procs->stop();
    });
    // 远程协助剪贴板识别：自动检测形如「设备 ID：xxx / 配对码：xxx」的分享文案。
    if (QClipboard *clip = QGuiApplication::clipboard()) {
        connect(clip, &QClipboard::dataChanged, this, [this, clip] {
            if (!QSettings().value(QStringLiteral("settings/clipboard_detect"), true).toBool())
                return;
            const QString text = clip->text().trimmed();
            if (text.isEmpty() || text.size() > 300)
                return;
            static QString s_lastSeen;
            if (text == s_lastSeen)
                return;
            static const QRegularExpression idRe(
                QStringLiteral(R"(设备\s*ID[：:]\s*([23456789A-HJ-NP-Z]{3}\s?[23456789A-HJ-NP-Z]{3}\s?[23456789A-HJ-NP-Z]{3}))"),
                QRegularExpression::CaseInsensitiveOption);
            const QRegularExpressionMatch idMatch = idRe.match(text);
            if (!idMatch.hasMatch())
                return;
            QString targetId = idMatch.captured(1).simplified();
            targetId.remove(QLatin1Char(' '));
            targetId = targetId.toUpper();
            if (targetId.isEmpty() || targetId == m_deviceId)
                return;
            s_lastSeen = text;
            QString targetCode;
            static const QRegularExpression codeRe(
                QStringLiteral(R"((?:配对码|验证码)[：:]\s*(\d{3}\s?\d{3}))"));
            const QRegularExpressionMatch codeMatch = codeRe.match(text);
            if (codeMatch.hasMatch()) {
                targetCode = codeMatch.captured(1);
                targetCode.remove(QLatin1Char(' '));
            }
            m_assist->fillPeerInput(targetId);
            if (QMessageBox::question(
                    this, QStringLiteral("识别到远程协助邀请"),
                    QStringLiteral("检测到剪贴板中的设备 ID：%1%2\n是否立即发起远程控制？")
                        .arg(targetId,
                             targetCode.isEmpty() ? QString()
                                                  : QStringLiteral("（含配对码）")),
                    QMessageBox::Yes | QMessageBox::No, QMessageBox::Yes) == QMessageBox::Yes) {
                m_settingsButton->setChecked(false);
                m_nav->setCurrentRow(1);
                onConnectRequested(targetId, targetCode);
            }
        });
    }

    // Start attaching right after the window is shown so startup feels instant.
    QTimer::singleShot(0, this, &MainWindow::startDaemonConnection);

    // Test hook: capture the new layout itself (window-only, no desktop grab).
    const QString mainShot = qEnvironmentVariable("NYADESK_MAIN_SCREENSHOT");
    if (!mainShot.isEmpty()) {
        QTimer::singleShot(3000, this, [this, mainShot] { grab().save(mainShot); });
    }
}

void MainWindow::setupTrayIcon() {
    if (!QSystemTrayIcon::isSystemTrayAvailable())
        return;

    m_tray = new QSystemTrayIcon(QIcon(QStringLiteral(":/nyadesk.png")), this);
    m_tray->setToolTip(QStringLiteral("NyaDesk 远程协助"));

    auto *trayMenu = new QMenu(this);
    const QColor iconColor(0x3c, 0x40, 0x48);

    auto *actShow = trayMenu->addAction(
        Icons::icon(QStringLiteral("monitor"), iconColor, 15), QStringLiteral("显示主窗口"));
    connect(actShow, &QAction::triggered, this, [this] {
        showNormal();
        raise();
        activateWindow();
    });

    trayMenu->addSeparator();

    auto *actQuit = trayMenu->addAction(
        Icons::icon(QStringLiteral("log-out"), QColor(0xe5, 0x39, 0x35), 15),
        QStringLiteral("退出 NyaDesk"));
    connect(actQuit, &QAction::triggered, this, [this] {
        m_quitting = true;
        closeAllApprovalPopups();
        if (m_remoteWindow)
            m_remoteWindow->close();
        if (m_tray)
            m_tray->hide();
        qApp->quit();
    });

    m_tray->setContextMenu(trayMenu);
    connect(m_tray, &QSystemTrayIcon::activated, this,
            [this](QSystemTrayIcon::ActivationReason reason) {
                if (reason == QSystemTrayIcon::Trigger ||
                    reason == QSystemTrayIcon::DoubleClick) {
                    showNormal();
                    raise();
                    activateWindow();
                }
            });
    m_tray->show();
}

void MainWindow::updateNavIcons() {
    if (!m_nav)
        return;
    const int cur = m_nav->currentRow();
    for (int i = 0; i < m_nav->count(); ++i) {
        QListWidgetItem *item = m_nav->item(i);
        const QString iconName = item->data(Qt::UserRole + 1).toString();
        if (iconName.isEmpty())
            continue;
        const QColor col = (i == cur) ? QColor(0x2b, 0x6c, 0xf7) : QColor(0x3c, 0x40, 0x48);
        item->setIcon(Icons::icon(iconName, col, 16));
    }
}

void MainWindow::closeEvent(QCloseEvent *event) {
    const bool minimizeToTray =
        QSettings().value(QStringLiteral("settings/minimize_to_tray"), true).toBool();
    if (!m_quitting && minimizeToTray && m_tray && m_tray->isVisible()) {
        event->ignore();
        hide();
        if (!m_trayNotified) {
            m_trayNotified = true;
            m_tray->showMessage(
                QStringLiteral("NyaDesk"),
                QStringLiteral("NyaDesk 已最小化到系统托盘，仍可接收远程协助"),
                QSystemTrayIcon::Information, 3000);
        }
        return;
    }
    m_quitting = true;
    closeAllApprovalPopups();
    if (m_remoteWindow)
        m_remoteWindow->close();
    if (m_tray)
        m_tray->hide();
    FramelessWindow::closeEvent(event);
    qApp->quit();
}

void MainWindow::startDaemonConnection() {
    // Non-blocking async probe so startup never stalls the GUI main thread.
    m_initialProbe = true;
    m_attachInFlight = true;
    m_net->connectToDaemonAsync(m_profile);
}

void MainWindow::tryAttachDaemon() {
    if (m_net->isConnected()) {
        m_attachTimer->stop();
        return;
    }
    if (m_attachInFlight)
        return;
    if (++m_attachAttempts >= 75) {
        m_attachTimer->stop();
        appendLog(QStringLiteral("无法连接本地 nyadesk-net 守护进程。"));
        setSignalingBadge(false, false, QStringLiteral("本地服务未响应"));
        return;
    }
    m_attachInFlight = true;
    m_net->connectToDaemonAsync(m_profile);
}

void MainWindow::onDaemonConnectFailed(const QString &) {
    m_attachInFlight = false;
    if (m_initialProbe) {
        m_initialProbe = false;
        if (!m_procs->start(m_profile)) {
            appendLog(QStringLiteral("本机服务启动失败：%1").arg(m_procs->lastError()));
            setSignalingBadge(false, false, m_procs->lastError());
            m_settings->setServiceStatus(QStringLiteral("本机服务启动失败"));
            return;
        }
        m_settings->setServiceStatus(QStringLiteral("由本程序启动（退出 NyaDesk 即停止）"));
        m_attachAttempts = 0;
        m_attachTimer->start();
    }
}

void MainWindow::setSignalingBadge(bool online, bool connecting, const QString &error) {
    if (!m_signalRow || !m_signalIcon || !m_signalText)
        return;
    if (online) {
        m_signalIcon->setPixmap(Icons::pixmap(QStringLiteral("wifi"), QColor(0x1a, 0x9c, 0x5b), 14));
        m_signalText->setText(QStringLiteral("信令已连接"));
        m_signalText->setStyleSheet(QStringLiteral("color:#1a9c5b;font-size:12px;background:transparent;"));
        m_signalRow->setToolTip(QStringLiteral("已连接信令服务器，可随时发起或接受远控"));
    } else if (connecting) {
        m_signalIcon->setPixmap(Icons::pixmap(QStringLiteral("loader"), QColor(0xd9, 0x77, 0x06), 14));
        m_signalText->setText(QStringLiteral("正在连接信令…"));
        m_signalText->setStyleSheet(QStringLiteral("color:#d97706;font-size:12px;background:transparent;"));
        m_signalRow->setToolTip(QStringLiteral("正在连接信令服务器…"));
    } else {
        m_signalIcon->setPixmap(Icons::pixmap(QStringLiteral("wifi-off"), QColor(0xd6, 0x45, 0x45), 14));
        m_signalText->setText(QStringLiteral("信令离线"));
        m_signalText->setStyleSheet(QStringLiteral("color:#d64545;font-size:12px;background:transparent;"));
        m_signalRow->setToolTip(error.isEmpty() ? QStringLiteral("信令服务器离线") : error);
    }
}

MainWindow::~MainWindow() {
    closeAllApprovalPopups();
    // Destroy order matters: stopping the daemon makes the sockets emit
    // disconnect signals, which must not reach a half-destroyed window.
    if (m_net) {
        QObject::disconnect(m_net, nullptr, this, nullptr);
        m_net->shutdown();
    }
    if (m_procs) {
        QObject::disconnect(m_procs, nullptr, this, nullptr);
        m_procs->stop();
    }
}

void MainWindow::appendLog(const QString &text) {
    m_settings->appendLog(text);
    DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"), text);
}

void MainWindow::onDaemonConnected() {
    m_attachInFlight = false;
    if (m_attachTimer && m_attachTimer->isActive()) {
        m_attachTimer->stop();
        appendLog(QStringLiteral("已启动本机服务（nyadesk-net / nyadesk-host）。"));
    } else if (m_initialProbe) {
        m_initialProbe = false;
        m_settings->setServiceStatus(QStringLiteral("外部守护进程"));
    }
    appendLog(QStringLiteral("已连接 nyadesk-net。"));
    const QString id = m_net->sendRequest(QStringLiteral("device.info"), {});
    m_pending.insert(id, QStringLiteral("device.info"));

    // Optional automation/CLI entry: connect to this device id right away.
    const QString autoId = qEnvironmentVariable("NYADESK_AUTOCONNECT");
    if (!autoId.isEmpty()) {
        QString autoCode = qEnvironmentVariable("NYADESK_PAIRING_CODE");
        if (autoCode.isEmpty())
            autoCode = qEnvironmentVariable("NYADESK_PASSWORD");
        connectToTarget(autoId, autoCode);
    }
}

void MainWindow::onDaemonDisconnected() {
    closeAllApprovalPopups();
    m_connectingSessionId.clear();
    m_cancelPendingJoin = false;
    appendLog(QStringLiteral("与 nyadesk-net 的连接已断开。"));
    m_assist->setBusy(false);
    setSignalingBadge(false, false, QStringLiteral("与本地守护进程断开"));
}

void MainWindow::connectToTarget(const QString &deviceId, const QString &pairingCode) {
    m_cancelPendingJoin = false;
    m_connectingSessionId.clear();
    m_pendingPairingCode = pairingCode;
    m_lastTargetDeviceId = deviceId;
    m_lastTargetPairingCode = pairingCode;
    const QString id = m_net->connectSession(deviceId, QString(), QStringLiteral("control"),
                                             pairingCode);
    m_pending.insert(id, QStringLiteral("session.connect"));
    if (pairingCode.isEmpty()) {
        m_assist->setBusy(true, QStringLiteral("等待对方同意连接…"));
        appendLog(QStringLiteral("正在直连设备 %1（未使用配对码，等待对方确认…）").arg(deviceId));
    } else {
        m_assist->setBusy(true, QStringLiteral("正在建立直连…"));
        appendLog(QStringLiteral("正在使用配对码连接设备 %1 …").arg(deviceId));
    }
}

void MainWindow::onConnectRequested(const QString &input, const QString &pairingCode) {
    if (!m_net->isConnected()) {
        appendLog(QStringLiteral("守护进程未连接，操作已忽略。"));
        m_assist->setConnectingStatus(QStringLiteral("本机服务未连接，请稍后重试"), true);
        return;
    }
    m_cancelPendingJoin = false;
    static const QString alphabet = QStringLiteral("23456789ABCDEFGHJKLMNPQRSTUVWXYZ");
    const QString upper = input.toUpper();
    bool isDeviceId = upper.size() == 9;
    for (const QChar c : upper) {
        if (!alphabet.contains(c)) {
            isDeviceId = false;
            break;
        }
    }
    if (isDeviceId) {
        connectToTarget(upper, pairingCode);
        return;
    }

    m_pendingPairingCode = input;
    m_connectingSessionId.clear();
    QJsonObject params{{QStringLiteral("code"), input}};
    const QString id = m_net->sendRequest(QStringLiteral("pairing.join"), params);
    m_pending.insert(id, QStringLiteral("pairing.join"));
    m_assist->setBusy(true, QStringLiteral("正在查找设备…"));
    appendLog(QStringLiteral("正在查找设备 %1 …").arg(input));
}

void MainWindow::onCancelConnectRequested() {
    m_pendingPairingCode.clear();
    if (!m_connectingSessionId.isEmpty() && m_net && m_net->isConnected()) {
        const QString sid = m_connectingSessionId;
        m_connectingSessionId.clear();
        m_net->closeSession(sid);
        appendLog(QStringLiteral("已取消连接：%1").arg(sid));
    } else {
        m_cancelPendingJoin = true;
        appendLog(QStringLiteral("已取消连接请求。"));
    }
    m_assist->setBusy(false, QStringLiteral("已取消连接"));
}

void MainWindow::onPolicyChanged(bool autoAccept) {
    m_assist->setPolicy(autoAccept);
    m_settings->setPolicy(autoAccept);
    if (!m_net->isConnected()) {
        appendLog(QStringLiteral("守护进程未连接，策略未保存。"));
        return;
    }
    // The assist page no longer offers a view-only mode, so control is always
    // granted alongside an accepted session.
    QJsonObject params{{QStringLiteral("auto_accept"), autoAccept},
                       {QStringLiteral("allow_control"), true}};
    const QString id = m_net->sendRequest(QStringLiteral("settings.update"), params);
    m_pending.insert(id, QStringLiteral("policy.update"));
    appendLog(QStringLiteral("本机被控策略已更新：%1")
                  .arg(autoAccept ? QStringLiteral("自动接受") : QStringLiteral("需确认")));
}

void MainWindow::onResponse(const QString &id, bool ok, const QJsonObject &result,
                            const QJsonObject &error) {
    const QString kind = m_pending.take(id);
    if (!ok) {
        const QString message =
            QStringLiteral("请求失败 [%1]: %2")
                .arg(error.value(QStringLiteral("code")).toString(),
                     error.value(QStringLiteral("message")).toString());
        appendLog(message);
        if (kind == QLatin1String("settings.update"))
            m_settings->setSaveResult(false, message);
        if (kind == QLatin1String("session.connect") ||
            kind == QLatin1String("pairing.join")) {
            m_pendingPairingCode.clear();
            m_connectingSessionId.clear();
            m_cancelPendingJoin = false;
            m_assist->setBusy(false);
            const QString errMsg = error.value(QStringLiteral("message")).toString();
            m_assist->setConnectingStatus(
                errMsg.isEmpty() ? message : QStringLiteral("连接失败：%1").arg(errMsg), true);
        }
        return;
    }

    if (kind == QLatin1String("device.info") || kind.isEmpty()) {
        if (!result.contains(QStringLiteral("device_id")))
            return;
        m_deviceId = result.value(QStringLiteral("device_id")).toString();
        const QString name = result.value(QStringLiteral("name")).toString();
        const bool online =
            result.value(QStringLiteral("server_connected")).toBool();
        const bool autoAccept = result.value(QStringLiteral("auto_accept")).toBool();
        bool allowControl = result.value(QStringLiteral("allow_control")).toBool();
        // The assist page dropped the view-only switch, so an older settings
        // file that still says false would leave the daemon in a mode the UI
        // can no longer change back.
        if (!allowControl) {
            allowControl = true;
            if (m_net->isConnected()) {
                const QString id = m_net->sendRequest(
                    QStringLiteral("settings.update"),
                    QJsonObject{{QStringLiteral("allow_control"), true}});
                m_pending.insert(id, QStringLiteral("policy.update"));
            }
        }
        const QString pairRefresh = result.value(QStringLiteral("pairing_refresh")).toString();
        const QString pairMode = result.value(QStringLiteral("pairing_mode")).toString();
        const QString pairCustom = result.value(QStringLiteral("pairing_custom_code")).toString();
        m_assist->setDeviceId(m_deviceId, name);
        m_assist->setPolicy(autoAccept);
        m_assist->setPairingPolicy(pairRefresh, pairMode, pairCustom);
        m_settings->setPolicy(autoAccept);
        m_settings->setPairingPolicy(pairRefresh, pairMode, pairCustom);
        const QString pairCode = result.value(QStringLiteral("pairing_code")).toString();
        if (!pairCode.isEmpty()) {
            m_pairCode = pairCode;
            m_assist->setPairingCode(pairCode);
        }
        setSignalingBadge(online, !online);
        QStringList stun;
        for (const auto &value : result.value(QStringLiteral("stun")).toArray())
            stun.append(value.toString());
        m_settings->setSettings(result.value(QStringLiteral("server_url")).toString(), stun,
                                result.value(QStringLiteral("fps")).toInt(),
                                result.value(QStringLiteral("bitrate_kbps")).toInt(),
                                result.value(QStringLiteral("resolution")).toString(),
                                result.value(QStringLiteral("codec")).toString(),
                                result.value(QStringLiteral("allow_insecure_http")).toBool(),
                                result.value(QStringLiteral("prefer_physical_udp")).toBool());
        return;
    }

    if (kind == QLatin1String("pairing.create")) {
        m_pairCode = result.value(QStringLiteral("code")).toString();
        m_assist->setPairingCode(m_pairCode);
        appendLog(QStringLiteral("已刷新配对码。"));
        return;
    }

    if (kind == QLatin1String("pairing.join")) {
        if (m_cancelPendingJoin) {
            m_cancelPendingJoin = false;
            m_pendingPairingCode.clear();
            m_assist->setBusy(false);
            return;
        }
        m_pendingDeviceId = result.value(QStringLiteral("device_id")).toString();
        const QString pairingCode = m_pendingPairingCode;
        m_pendingPairingCode.clear();
        appendLog(QStringLiteral("找到设备 %1，正在建立连接 …").arg(m_pendingDeviceId));
        connectToTarget(m_pendingDeviceId, pairingCode);
        return;
    }

    if (kind == QLatin1String("session.connect")) {
        const QString sid = result.value(QStringLiteral("session_id")).toString();
        if (m_cancelPendingJoin) {
            m_cancelPendingJoin = false;
            if (!sid.isEmpty() && m_net && m_net->isConnected())
                m_net->closeSession(sid);
            m_connectingSessionId.clear();
            m_assist->setBusy(false);
            return;
        }
        m_connectingSessionId = sid;
        appendLog(QStringLiteral("会话已创建：%1").arg(sid));
        return;
    }

    if (kind == QLatin1String("settings.update")) {
        m_settings->setSaveResult(true, QString());
        // Pull the new server URL/STUN/policy so the pages reflect the save and
        // the signaling status refreshes once the daemon reconnects.
        const QString info = m_net->sendRequest(QStringLiteral("device.info"), {});
        m_pending.insert(info, QStringLiteral("device.info"));
        return;
    }
}

void MainWindow::onEvent(const QString &event, const QJsonObject &data) {
    if (event == QLatin1String("session.state")) {
        const QString state = data.value(QStringLiteral("state")).toString();
        const QString sessionId = data.value(QStringLiteral("session_id")).toString();
        const bool asHost = data.value(QStringLiteral("role")).toString() == QLatin1String("host");
        if (state == QLatin1String("connected")) {
            closeApprovalPopup(sessionId);
            if (asHost) {
                // 本机是被控端：不打开远程窗口，改为常驻的被控提示条。
                showControlledBanner(sessionId);
                appendLog(QStringLiteral("本机开始被远程控制：%1（%2 %3）")
                              .arg(m_incomingPeers.value(sessionId, sessionId),
                                   data.value(QStringLiteral("transport")).toString(),
                                   data.value(QStringLiteral("addr")).toString()));
            } else {
                if (sessionId == m_connectingSessionId)
                    m_connectingSessionId.clear();
                m_assist->setBusy(false);
                appendLog(QStringLiteral("会话 %1 已连接（%2 %3）")
                              .arg(sessionId,
                                   data.value(QStringLiteral("transport")).toString(),
                                   data.value(QStringLiteral("addr")).toString()));
                openRemoteWindow(sessionId, QStringLiteral("远程设备 %1").arg(sessionId));
            }
        } else if (state == QLatin1String("failed")) {
            const bool wasPopup = m_approvalPopups.contains(sessionId);
            closeApprovalPopup(sessionId);
            const QString errText = data.value(QStringLiteral("error")).toString();
            if (asHost) {
                if (sessionId == m_controlledSessionId)
                    hideControlledBanner();
                m_incomingPeers.remove(sessionId);
                appendLog(QStringLiteral("被控会话异常结束：%1").arg(errText));
                return;
            }
            if (!wasPopup && (sessionId == m_connectingSessionId || m_connectingSessionId.isEmpty())) {
                if (sessionId == m_connectingSessionId)
                    m_connectingSessionId.clear();
                m_assist->setBusy(false);
                m_assist->setConnectingStatus(
                    errText.isEmpty() ? QStringLiteral("连接失败")
                                      : QStringLiteral("连接失败：%1").arg(errText),
                    true);
            }
            appendLog(QStringLiteral("会话 %1 失败：%2").arg(sessionId, errText));
            if (m_remoteWindow && m_remoteWindow->sessionId() == sessionId)
                m_remoteWindow->notifyRemoteDisconnected(errText);
        } else if (state == QLatin1String("closed")) {
            const bool wasPopup = m_approvalPopups.contains(sessionId);
            closeApprovalPopup(sessionId);
            if (asHost) {
                if (sessionId == m_controlledSessionId)
                    hideControlledBanner();
                m_incomingPeers.remove(sessionId);
                appendLog(QStringLiteral("本机被控结束：%1").arg(sessionId));
                return;
            }
            if (!wasPopup && !sessionId.isEmpty() && sessionId == m_connectingSessionId) {
                m_connectingSessionId.clear();
                m_assist->setBusy(false);
                m_assist->setConnectingStatus(QStringLiteral("连接已取消"), false);
            }
            appendLog(QStringLiteral("会话 %1 已关闭").arg(sessionId));
            if (m_remoteWindow && m_remoteWindow->sessionId() == sessionId)
                m_remoteWindow->notifyRemoteDisconnected(QStringLiteral("对方已结束远程协助"));
        } else if (state == QLatin1String("connecting")) {
            if (sessionId == m_connectingSessionId) {
                m_assist->setConnectingStatus(
                    m_lastTargetPairingCode.isEmpty() ? QStringLiteral("等待对方同意连接…")
                                                      : QStringLiteral("正在建立直连…"),
                    false);
            }
            appendLog(QStringLiteral("会话 %1 状态：%2").arg(sessionId, state));
        } else if (state == QLatin1String("authorizing")) {
            if (sessionId == m_connectingSessionId)
                m_assist->setConnectingStatus(QStringLiteral("正在验证权限…"), false);
            appendLog(QStringLiteral("会话 %1 状态：%2").arg(sessionId, state));
        } else {
            appendLog(QStringLiteral("会话 %1 状态：%2").arg(sessionId, state));
        }
        return;
    }

    if (event == QLatin1String("session.incoming")) {
        handleIncoming(data);
        return;
    }

    if (event == QLatin1String("pairing.updated")) {
        const QString code = data.value(QStringLiteral("code")).toString();
        m_pairCode = code;
        m_assist->setPairingCode(code);
        appendLog(QStringLiteral("配对码已自动更新。"));
        return;
    }

    if (event == QLatin1String("device.status")) {
        const bool online = data.value(QStringLiteral("online")).toBool();
        const QString error = data.value(QStringLiteral("error")).toString();
        setSignalingBadge(online, false, error);
        appendLog(online ? QStringLiteral("信令服务器已连接")
                         : QStringLiteral("信令服务器断开：%1").arg(
                               error.isEmpty() ? QStringLiteral("连接失败") : error));
        return;
    }

    if (event == QLatin1String("session.stats")) {
        if (m_remoteWindow &&
            m_remoteWindow->sessionId() == data.value(QStringLiteral("session_id")).toString()) {
            m_remoteWindow->setStatus(data.value(QStringLiteral("rtt_ms")).toDouble(),
                                      data.value(QStringLiteral("addr")).toString());
        }
        return;
    }

    if (event == QLatin1String("session.permission")) {
        if (m_remoteWindow &&
            m_remoteWindow->sessionId() == data.value(QStringLiteral("session_id")).toString()) {
            m_remoteWindow->setPermission(
                data.value(QStringLiteral("view")).toBool(),
                data.value(QStringLiteral("control")).toBool());
        }
        return;
    }

    if (event == QLatin1String("session.control")) {
        if (m_remoteWindow &&
            m_remoteWindow->sessionId() == data.value(QStringLiteral("session_id")).toString()) {
            m_remoteWindow->handleControlEvent(data);
        }
        return;
    }

    if (event == QLatin1String("error")) {
        const QString code = data.value(QStringLiteral("code")).toString();
        const QString message = data.value(QStringLiteral("message")).toString();
        appendLog(QStringLiteral("守护进程错误：%1 %2").arg(code, message));
        // An offer aimed at an offline device is rejected before any
        // session.state arrives, so the assist page would keep showing
        // "connecting" until the answer timeout. Report it right away.
        if (code == QLatin1String("DEVICE_OFFLINE")) {
            m_connectingSessionId.clear();
            m_assist->setBusy(false);
            m_assist->setConnectingStatus(QStringLiteral("对方设备未上线"), true);
        }
        return;
    }
}

void MainWindow::handleIncoming(const QJsonObject &data) {
    const QString sessionId = data.value(QStringLiteral("session_id")).toString();
    if (sessionId.isEmpty())
        return;

    ApprovalPopup::Request req;
    req.sessionId = sessionId;
    req.fromDeviceId = data.value(QStringLiteral("from_device_id")).toString();
    req.fromName = data.value(QStringLiteral("from_name")).toString();
    req.fromPlatform = data.value(QStringLiteral("from_platform")).toString();
    req.fromPublicIp = data.value(QStringLiteral("from_public_ip")).toString();
    req.allowControl = data.value(QStringLiteral("allow_control")).toBool(true);
    req.hasPairingCode = data.value(QStringLiteral("has_pairing_code")).toBool(false);

    closeApprovalPopup(sessionId);

    int activeCount = 0;
    for (auto it = m_approvalPopups.begin(); it != m_approvalPopups.end();) {
        if (it.value().isNull()) {
            it = m_approvalPopups.erase(it);
        } else {
            ++activeCount;
            ++it;
        }
    }

    auto *popup = new ApprovalPopup(req, nullptr);
    popup->setAttribute(Qt::WA_DeleteOnClose);
    m_approvalPopups.insert(sessionId, popup);

    const QString displayFrom = req.fromName.trimmed().isEmpty()
                                    ? req.fromDeviceId
                                    : QStringLiteral("%1 (%2)").arg(req.fromName.trimmed(),
                                                                    req.fromDeviceId);
    appendLog(QStringLiteral("收到远程协助请求：%1 [%2 / %3]")
                  .arg(displayFrom,
                       req.fromPlatform.trimmed().isEmpty() ? QStringLiteral("未知")
                                                            : req.fromPlatform.trimmed(),
                       req.fromPublicIp.trimmed().isEmpty() ? QStringLiteral("局域网直连 / 未知")
                                                            : req.fromPublicIp.trimmed()));

    connect(popup, &ApprovalPopup::accepted, this,
            [this, displayFrom](const QString &sid, bool view, bool control) {
                m_approvalPopups.remove(sid);
                m_incomingPeers.insert(sid, displayFrom);
                if (m_net && m_net->isConnected())
                    m_net->acceptSession(sid, view, control);
                appendLog(control ? QStringLiteral("已同意远程控制：%1").arg(displayFrom)
                                  : QStringLiteral("已同意仅观看：%1").arg(displayFrom));
            });
    connect(popup, &ApprovalPopup::rejected, this,
            [this, displayFrom](const QString &sid, const QString &reason) {
                m_approvalPopups.remove(sid);
                if (m_net && m_net->isConnected())
                    m_net->rejectSession(sid, reason);
                appendLog(QStringLiteral("已拒绝连接请求：%1（%2）").arg(displayFrom, reason));
            });

    popup->positionBottomRight(activeCount);
    popup->show();
    popup->raise();
}

void MainWindow::closeApprovalPopup(const QString &sessionId) {
    auto popup = m_approvalPopups.take(sessionId);
    if (popup)
        popup->dismissSilently();
}

void MainWindow::closeAllApprovalPopups() {
    const auto popups = m_approvalPopups.values();
    m_approvalPopups.clear();
    for (const auto &popup : popups) {
        if (popup)
            popup->dismissSilently();
    }
}

void MainWindow::showControlledBanner(const QString &sessionId) {
    m_controlledSessionId = sessionId;
    m_controlledSince.start();
    if (!m_controlledTimer) {
        m_controlledTimer = new QTimer(this);
        m_controlledTimer->setInterval(1000);
        connect(m_controlledTimer, &QTimer::timeout, this, &MainWindow::updateControlledBanner);
    }
    m_controlledTimer->start();
    if (m_controlledBar)
        m_controlledBar->setVisible(true);
    updateControlledBanner();
}

void MainWindow::updateControlledBanner() {
    if (!m_controlledText || m_controlledSessionId.isEmpty())
        return;
    const qint64 secs = m_controlledSince.elapsed() / 1000;
    const QString clock = QStringLiteral("%1:%2:%3")
                              .arg(secs / 3600, 2, 10, QLatin1Char('0'))
                              .arg((secs % 3600) / 60, 2, 10, QLatin1Char('0'))
                              .arg(secs % 60, 2, 10, QLatin1Char('0'));
    const QString who = m_incomingPeers.value(m_controlledSessionId).trimmed();
    m_controlledText->setText(QStringLiteral("本机正被远程控制  %1  ·  %2")
                                  .arg(clock,
                                       who.isEmpty() ? QStringLiteral("未知设备") : who));
}

void MainWindow::hideControlledBanner() {
    if (m_controlledTimer)
        m_controlledTimer->stop();
    m_controlledSessionId.clear();
    if (m_controlledBar)
        m_controlledBar->setVisible(false);
}

void MainWindow::openRemoteWindow(const QString &sessionId, const QString &title) {
    if (m_remoteWindow && m_remoteWindow->sessionId() == sessionId) {
        m_remoteWindow->show();
        m_remoteWindow->raise();
        return;
    }
    if (m_remoteWindow)
        m_remoteWindow->close();
    m_remoteWindow = new RemoteViewWindow(m_net, sessionId, title, nullptr);
    m_remoteWindow->setAttribute(Qt::WA_DeleteOnClose);
    connect(m_remoteWindow, &RemoteViewWindow::closed, this,
            [this](const QString &) { m_remoteWindow = nullptr; });
    connect(m_remoteWindow, &RemoteViewWindow::newConnectionRequested, this, [this] {
        showNormal();
        raise();
        activateWindow();
    });
    connect(m_remoteWindow, &RemoteViewWindow::reconnectRequested, this, [this] {
        if (!m_lastTargetDeviceId.isEmpty() && m_net && m_net->isConnected()) {
            connectToTarget(m_lastTargetDeviceId, m_lastTargetPairingCode);
        } else {
            showNormal();
            raise();
            activateWindow();
        }
    });
    m_remoteWindow->setPermission(true, true);
    m_remoteWindow->show();

    // Test hook: save only the remote window once frames have arrived.
    const QString shot = qEnvironmentVariable("NYADESK_SCREENSHOT");
    if (!shot.isEmpty()) {
        QTimer::singleShot(6000, this, [this, shot] {
            if (!m_remoteWindow)
                return;
            const bool saved = m_remoteWindow->grab().save(shot);
            appendLog(saved ? QStringLiteral("截图已保存：%1").arg(shot)
                            : QStringLiteral("截图保存失败：%1").arg(shot));
        });
    }
}

void MainWindow::onError(const QString &message) { appendLog(message); }
