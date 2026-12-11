#include "appstyle.h"
#include "preferences.h"
#include "mainwindow.h"

#include <QClipboard>
#include <QCloseEvent>
#include <QColor>
#include <QCoreApplication>
#include <QEvent>
#include <QFrame>
#include <QGuiApplication>
#include <QHBoxLayout>
#include <QIcon>
#include <QLineEdit>
#include <QLabel>
#include <QListWidget>
#include <QMenu>
#include <QPushButton>
#include <QRegularExpression>
#include <QSettings>
#include <QStackedWidget>
#include <QSystemTrayIcon>
#include <QTimer>
#include <QVBoxLayout>
#include <QWidget>

#include "approvalpopup.h"
#include "debuglog.h"
#include "framelessdialog.h"
#include "icons.h"
#include "netclient.h"
#include "pagewidgets.h"
#include "pages.h"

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

    auto addHeader = [this](const char *source) {
        auto *item = new QListWidgetItem(m_nav);
        I18n::update(m_nav, [item, source] { item->setText(I18n::tr(source)); });
        item->setFlags(Qt::NoItemFlags);
        item->setSizeHint(QSize(0, 30));
    };
    auto addPage = [this](const QString &iconName, const char *source, int page) {
        auto *item = new QListWidgetItem(m_nav);
        I18n::update(m_nav, [item, source] { item->setText(I18n::tr(source)); });
        item->setData(Qt::UserRole, page);
        item->setData(Qt::UserRole + 1, iconName);
        item->setIcon(Icons::icon(iconName, QColor(0x3c, 0x40, 0x48), 16));
        item->setSizeHint(QSize(0, 38));
    };
    addHeader(QT_TRANSLATE_NOOP("NyaDesk", "远程协助"));
    addPage(QStringLiteral("link"), QT_TRANSLATE_NOOP("NyaDesk", "开始协助"), 0);
    addPage(QStringLiteral("bookmark-star"), QT_TRANSLATE_NOOP("NyaDesk", "收藏设备"), 1);
    sideLayout->addWidget(m_nav);

    m_signalRow = new QWidget(sidebar);
    auto *sigLayout = new QHBoxLayout(m_signalRow);
    sigLayout->setContentsMargins(16, 6, 12, 6);
    sigLayout->setSpacing(6);
    m_signalIcon = new QLabel(m_signalRow);
    m_signalIcon->setFixedSize(16, 16);
    m_signalIcon->setAlignment(Qt::AlignCenter);
    m_signalIcon->setStyleSheet(QStringLiteral("background:transparent;"));
    m_signalText = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "正在连接信令…"), m_signalRow);
    m_signalText->setObjectName(QStringLiteral("signalingBadge"));
    AppStyle::setState(m_signalText, "signalState", QStringLiteral("pending"));
    sigLayout->addWidget(m_signalIcon);
    sigLayout->addWidget(m_signalText, 1);
    sideLayout->addWidget(m_signalRow);
    setSignalingBadge(false, true);

    m_debugButton = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "调试日志"), sidebar);
    m_debugButton->setObjectName(QStringLiteral("navButton"));
    AppStyle::bindColorIcon(m_debugButton, QStringLiteral("bug"), QColor(0x3c, 0x40, 0x48), 15);
    m_debugButton->setIconSize(QSize(15, 15));
    m_debugButton->setCursor(Qt::PointingHandCursor);
    connect(m_debugButton, &QPushButton::clicked, this, [this] {
        DebugLog::showDialog(this);
    });
    sideLayout->addWidget(m_debugButton);

    m_settingsButton = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "设置"), sidebar);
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
    m_controlledText = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "本机正在共享桌面"), m_controlledBar);
    barLayout->addWidget(m_controlledText, 1);
    m_controlledDisconnect = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "断开"), m_controlledBar);
    m_controlledDisconnect->setObjectName(QStringLiteral("controlledDisconnect"));
    m_controlledDisconnect->setCursor(Qt::PointingHandCursor);
    connect(m_controlledDisconnect, &QPushButton::clicked, this, [this] {
        if (!m_controlledSessionId.isEmpty() && m_net && m_net->isConnected())
            m_net->stopSharing(m_controlledSessionId);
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

    m_clientLockPage = new QWidget(m_pages);
    auto *lockPageLayout = new QVBoxLayout(m_clientLockPage);
    lockPageLayout->addStretch();
    auto *lockCard = PageWidgets::makeCard(m_clientLockPage);
    lockCard->setMaximumWidth(440);
    auto *lockCardLayout = new QVBoxLayout(lockCard);
    lockCardLayout->setContentsMargins(28, 26, 28, 26);
    lockCardLayout->setSpacing(14);
    auto *lockTitle = PageWidgets::makePageTitle(QT_TRANSLATE_NOOP("NyaDesk", "客户端已锁定"), lockCard);
    lockCardLayout->addWidget(lockTitle);
    m_clientLockMessage = PageWidgets::makeHint(QString(), lockCard);
    lockCardLayout->addWidget(m_clientLockMessage);
    m_clientLockPassword = new QLineEdit(lockCard);
    I18n::bind(m_clientLockPassword, &QLineEdit::setPlaceholderText,
               QT_TRANSLATE_NOOP("NyaDesk", "输入安全密码"));
    m_clientLockPassword->setEchoMode(QLineEdit::Password);
    m_clientLockPassword->setFixedHeight(36);
    lockCardLayout->addWidget(m_clientLockPassword);
    m_clientLockError = new QLabel(lockCard);
    m_clientLockError->setObjectName(QStringLiteral("errorLabel"));
    m_clientLockError->hide();
    lockCardLayout->addWidget(m_clientLockError);
    m_clientUnlockButton = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "解锁"), lockCard);
    m_clientUnlockButton->setObjectName(QStringLiteral("primary"));
    m_clientUnlockButton->setMinimumHeight(36);
    lockCardLayout->addWidget(m_clientUnlockButton);
    lockPageLayout->addWidget(lockCard, 0, Qt::AlignHCenter);
    lockPageLayout->addStretch();
    m_pages->addWidget(m_clientLockPage); // 3
    connect(m_clientUnlockButton, &QPushButton::clicked, this, &MainWindow::submitClientUnlock);
    connect(m_clientLockPassword, &QLineEdit::returnPressed,
            this, &MainWindow::submitClientUnlock);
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
        if (row < 0 || clientLocked()) {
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
    });
    connect(m_settingsButton, &QPushButton::clicked, this, [this] {
        if (m_pages->currentWidget() == m_settings) {
            m_settingsButton->setChecked(true);
            return;
        }
        m_settingsButton->setChecked(false);
        if (clientLocked() || !ClientLock::authorizeSettings(this) || clientLocked())
            return;
        m_settingsButton->setChecked(true);
        m_nav->clearSelection();
        m_nav->setCurrentRow(-1);
        m_pages->setCurrentIndex(2);
    });

    setupDaemonConnection();
    if (m_net) {
        connect(m_net, &NetClient::daemonDisconnected, this, [this] {
            m_assistedLockSessions.clear();
            updateClientLockPage();
        });
    }

    connect(m_assist, &AssistPage::connectRequested, this, &MainWindow::onConnectRequested);
    connect(m_assist, &AssistPage::cancelRequested, this, &MainWindow::onCancelConnectRequested);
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
    m_nav->setCurrentRow(1);
    setupTrayIcon();
    connect(Preferences::instance(), &Preferences::themeChanged, this, [this] {
        updateNavIcons();
        m_settingsButton->setIcon(Icons::icon(QStringLiteral("settings"),
            m_settingsButton->isChecked() ? QColor(0x2b, 0x6c, 0xf7) : QColor(0x3c, 0x40, 0x48), 15));
        setSignalingBadge(m_signalingOnline, m_signalingConnecting, m_signalingError);
    });
    I18n::update(this, [this] {
        setSignalingBadge(m_signalingOnline, m_signalingConnecting, m_signalingError);
        if (!m_controlledSessionId.isEmpty())
            updateControlledBanner();
    });

    connect(qApp, &QCoreApplication::aboutToQuit, this, [this] {
        m_quitting = true;
        DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                                     QStringLiteral("aboutToQuit: stopping helpers"));
        closeRemoteWindows();
        if (m_tray)
            m_tray->hide();
        stopDaemonProcesses();
        DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                                     QStringLiteral("aboutToQuit: helpers stopped"));
        // Clears the black-box heartbeat; a leftover one is what tells the next
        // launch that this process died instead of exiting.
        DebugLog::instance()->markCleanExit();
    });
    // 远程协助剪贴板识别：自动检测形如「设备 ID：xxx / 配对码：xxx」的分享文案。
    if (QClipboard *clip = QGuiApplication::clipboard()) {
        connect(clip, &QClipboard::dataChanged, this, [this, clip] {
            if (clientLocked() ||
                !QSettings().value(QStringLiteral("settings/clipboard_detect"), true).toBool())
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
                QStringLiteral(R"((?:配对码|验证码)[：:][ \t]*([A-Za-z0-9]{3})[ \t]*([A-Za-z0-9]{3})[ \t]*\r?$)"),
                QRegularExpression::MultilineOption);
            const QRegularExpressionMatch codeMatch = codeRe.match(text);
            if (codeMatch.hasMatch())
                targetCode = codeMatch.captured(1) + codeMatch.captured(2);
            m_assist->fillPeerInput(targetId);
            if (FramelessDialog::confirm(
                    this, QT_TRANSLATE_NOOP("NyaDesk", "识别到远程协助邀请"),
                    [&] {
                        return I18n::tr("检测到剪贴板中的设备 ID：%1%2\n是否立即发起远程控制？")
                            .arg(targetId, targetCode.isEmpty() ? QString() : I18n::tr("（含配对码）"));
                    }, true) && !clientLocked()) {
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

    // Test hook: drive the tray/shortcut quit path without a physical click.
    // NYADESK_TEST_QUIT_MS=<ms>[,<ms>...] fires quitAfterSavingSettings once
    // per comma-separated delay, which also covers the "clicked twice" case.
    const QString quitPlan = qEnvironmentVariable("NYADESK_TEST_QUIT_MS");
    if (!quitPlan.isEmpty()) {
        for (const QString &part : quitPlan.split(QLatin1Char(','))) {
            bool ok = false;
            const int delay = part.trimmed().toInt(&ok);
            if (ok && delay >= 0)
                QTimer::singleShot(delay, this, &MainWindow::quitAfterSavingSettings);
        }
    }
}

void MainWindow::setupTrayIcon() {
    if (!QSystemTrayIcon::isSystemTrayAvailable())
        return;

    m_tray = new QSystemTrayIcon(QIcon(QStringLiteral(":/nyadesk.png")), this);
    I18n::bind(m_tray, &QSystemTrayIcon::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "NyaDesk 远程协助"));

    auto *trayMenu = new QMenu(this);
    const QColor iconColor(0x3c, 0x40, 0x48);

    auto *actShow = trayMenu->addAction(
        Icons::icon(QStringLiteral("monitor"), iconColor, 15), I18n::tr("显示主窗口"));
    I18n::bind(actShow, &QAction::setText, QT_TRANSLATE_NOOP("NyaDesk", "显示主窗口"));
    connect(actShow, &QAction::triggered, this, [this] {
        showNormal();
        raise();
        activateWindow();
    });

    trayMenu->addSeparator();

    auto *actQuit = trayMenu->addAction(
        Icons::icon(QStringLiteral("log-out"), QColor(0xe5, 0x39, 0x35), 15),
        I18n::tr("退出 NyaDesk"));
    I18n::bind(actQuit, &QAction::setText, QT_TRANSLATE_NOOP("NyaDesk", "退出 NyaDesk"));
    connect(actQuit, &QAction::triggered, this, [this] {
        // Leave a trace before touching any quit state: a missing line here
        // means the menu never reached the app, not that quitting stalled.
        DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                                     QStringLiteral("tray quit action triggered"));
        quitAfterSavingSettings();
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
    m_settings->saveNetworkText();
    const bool minimizeToTray =
        QSettings().value(QStringLiteral("settings/minimize_to_tray"), true).toBool();
    if (!m_quitting && minimizeToTray && m_tray && m_tray->isVisible()) {
        event->ignore();
        appendLog(QStringLiteral("close requested: hiding to tray"));
        lockClientOnMinimize();
        hide();
        // Without a hint the window simply vanishes and the process keeps
        // running, which reads as "quit did nothing".
        if (!m_trayHintShown) {
            m_trayHintShown = true;
            m_tray->showMessage(
                QStringLiteral("NyaDesk"),
                I18n::tr("NyaDesk 仍在后台运行。左键打开窗口，右键托盘图标可退出。"),
                QSystemTrayIcon::Information, 5000);
        }
        return;
    }
    event->ignore();
    appendLog(QStringLiteral("close requested: quitting"));
    quitAfterSavingSettings();
}

void MainWindow::changeEvent(QEvent *event) {
    FramelessWindow::changeEvent(event);
    if (event->type() == QEvent::WindowStateChange && isMinimized())
        lockClientOnMinimize();
}

bool MainWindow::clientLocked() const {
    return m_minimizeLockActive || !m_assistedLockSessions.isEmpty();
}

void MainWindow::lockClientOnMinimize() {
    if (!m_minimizeLockActive && ClientLock::enabledFor(ClientLock::Trigger::Minimize)) {
        m_minimizeLockActive = true;
        updateClientLockPage();
    }
}

void MainWindow::setClientLockSession(const QString &sessionId, bool active) {
    if (sessionId.isEmpty())
        return;
    if (active) {
        if (ClientLock::enabledFor(ClientLock::Trigger::Assistance))
            m_assistedLockSessions.insert(sessionId);
    } else {
        m_assistedLockSessions.remove(sessionId);
    }
    updateClientLockPage();
}

void MainWindow::updateClientLockPage() {
    if (!m_pages || !m_clientLockPage)
        return;

    const bool sessionLocked = !m_assistedLockSessions.isEmpty();
    const bool locked = clientLocked();
    if (locked && m_pages->currentWidget() != m_clientLockPage) {
        m_pageBeforeClientLock = m_pages->currentIndex();
        m_nav->setEnabled(false);
        m_settingsButton->setEnabled(false);
        m_debugButton->setEnabled(false);
        m_pages->setCurrentWidget(m_clientLockPage);
        for (QDialog *dialog : m_settings->findChildren<QDialog *>()) {
            if (dialog->isVisible())
                dialog->reject();
        }
    } else if (!locked && m_pages->currentWidget() == m_clientLockPage) {
        const int lastPage = m_pages->indexOf(m_clientLockPage) - 1;
        m_pages->setCurrentIndex(qBound(0, m_pageBeforeClientLock, lastPage));
        m_nav->setEnabled(true);
        m_settingsButton->setEnabled(true);
        m_debugButton->setEnabled(true);
    }

    if (!locked)
        return;
    m_clientLockPassword->clear();
    m_clientLockError->hide();
    m_clientLockPassword->setVisible(!sessionLocked);
    m_clientUnlockButton->setVisible(!sessionLocked);
    if (sessionLocked && m_minimizeLockActive) {
        m_clientLockMessage->setText(
            I18n::tr("远程协助结束后，仍需输入安全密码解锁客户端"));
    } else if (sessionLocked) {
        m_clientLockMessage->setText(
            I18n::tr("远程协助期间，客户端已锁定，会话结束后自动解锁"));
    } else {
        m_clientLockMessage->setText(I18n::tr("输入安全密码以解锁客户端"));
        m_clientLockPassword->setFocus();
    }
}

void MainWindow::submitClientUnlock() {
    if (!m_minimizeLockActive || !m_assistedLockSessions.isEmpty())
        return;
    if (!ClientLock::matchesPassword(m_clientLockPassword->text())) {
        m_clientLockPassword->clear();
        m_clientLockError->setText(I18n::tr("安全密码不正确"));
        m_clientLockError->show();
        m_clientLockPassword->setFocus();
        return;
    }
    m_minimizeLockActive = false;
    m_clientLockPassword->clear();
    updateClientLockPage();
}

void MainWindow::setSignalingBadge(bool online, bool connecting, const QString &error) {
    m_signalingOnline = online;
    m_signalingConnecting = connecting;
    m_signalingError = error;
    if (!m_signalRow || !m_signalIcon || !m_signalText)
        return;
    if (online) {
        m_signalIcon->setPixmap(Icons::pixmap(QStringLiteral("wifi"), QColor(0x1a, 0x9c, 0x5b), 14));
        m_signalText->setText(I18n::tr("信令已连接"));
        AppStyle::setState(m_signalText, "signalState", QStringLiteral("online"));
        m_signalRow->setToolTip(I18n::tr("已连接信令服务器，可随时发起或接受远控"));
    } else if (connecting) {
        m_signalIcon->setPixmap(Icons::pixmap(QStringLiteral("loader"), QColor(0xd9, 0x77, 0x06), 14));
        m_signalText->setText(I18n::tr("正在连接信令…"));
        AppStyle::setState(m_signalText, "signalState", QStringLiteral("pending"));
        m_signalRow->setToolTip(I18n::tr("正在连接信令服务器…"));
    } else {
        m_signalIcon->setPixmap(Icons::pixmap(QStringLiteral("wifi-off"), QColor(0xd6, 0x45, 0x45), 14));
        m_signalText->setText(I18n::tr("信令离线"));
        AppStyle::setState(m_signalText, "signalState", QStringLiteral("offline"));
        m_signalRow->setToolTip(error.isEmpty() ? I18n::tr("信令服务器离线") : error);
    }
}

MainWindow::~MainWindow() {
    closeAllApprovalPopups();
    closeRemoteWindows();
    shutdownDaemonConnection();
}

void MainWindow::appendLog(const QString &text) {
    m_settings->appendLog(text);
    DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"), text);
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
    appendLog(I18n::tr("收到远程协助请求：%1 [%2 / %3]")
                  .arg(displayFrom,
                       req.fromPlatform.trimmed().isEmpty() ? I18n::tr("未知")
                                                            : req.fromPlatform.trimmed(),
                       req.fromPublicIp.trimmed().isEmpty() ? I18n::tr("局域网直连 / 未知")
                                                            : req.fromPublicIp.trimmed()));

    connect(popup, &ApprovalPopup::accepted, this,
            [this, displayFrom](const QString &sid, bool view, bool control) {
                m_approvalPopups.remove(sid);
                m_incomingPeers.insert(sid, displayFrom);
                if (m_net && m_net->isConnected()) {
                    setClientLockSession(sid, true);
                    m_net->acceptSession(sid, view, control);
                }
                appendLog(control ? I18n::tr("已同意远程控制：%1").arg(displayFrom)
                                  : I18n::tr("已同意仅观看：%1").arg(displayFrom));
            });
    connect(popup, &ApprovalPopup::rejected, this,
            [this, displayFrom](const QString &sid, const QString &reason) {
                m_approvalPopups.remove(sid);
                if (m_net && m_net->isConnected())
                    m_net->rejectSession(sid, reason);
                appendLog(I18n::tr("已拒绝连接请求：%1（%2）").arg(displayFrom, reason));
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

void MainWindow::showControlledBanner(const QString &sessionId, bool waitingForPermission) {
    m_controlledSessionId = sessionId;
    m_waitingForDesktopPermission = waitingForPermission;
    m_controlledSince.start();
    if (!m_controlledTimer) {
        m_controlledTimer = new QTimer(this);
        m_controlledTimer->setInterval(1000);
        connect(m_controlledTimer, &QTimer::timeout, this, &MainWindow::updateControlledBanner);
    }
    if (waitingForPermission)
        m_controlledTimer->stop();
    else
        m_controlledTimer->start();
    if (m_controlledBar)
        m_controlledBar->setVisible(true);
    updateControlledBanner();
}

void MainWindow::updateControlledBanner() {
    if (!m_controlledText || m_controlledSessionId.isEmpty())
        return;
    const QString peer = m_incomingPeers.value(m_controlledSessionId).trimmed();
    const QString who = peer.isEmpty() ? I18n::tr("未知设备") : peer;
    if (m_waitingForDesktopPermission) {
        m_controlledText->setText(I18n::tr("正在等待系统桌面授权  ·  %1").arg(who));
        return;
    }
    const qint64 secs = m_controlledSince.elapsed() / 1000;
    const QString clock = QStringLiteral("%1:%2:%3")
                              .arg(secs / 3600, 2, 10, QLatin1Char('0'))
                              .arg((secs % 3600) / 60, 2, 10, QLatin1Char('0'))
                              .arg(secs % 60, 2, 10, QLatin1Char('0'));
    m_controlledText->setText(I18n::tr("本机正在共享桌面  %1  ·  %2").arg(clock, who));
}

void MainWindow::hideControlledBanner() {
    if (m_controlledTimer)
        m_controlledTimer->stop();
    m_controlledSessionId.clear();
    m_waitingForDesktopPermission = false;
    if (m_controlledBar)
        m_controlledBar->setVisible(false);
}

void MainWindow::activateMainWindow() {
    showNormal();
    raise();
    activateWindow();
}
