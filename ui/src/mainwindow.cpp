#include "mainwindow.h"

#include <QCoreApplication>
#include <QFrame>
#include <QHBoxLayout>
#include <QIcon>
#include <QJsonArray>
#include <QLabel>
#include <QListWidget>
#include <QMessageBox>
#include <QPushButton>
#include <QStackedWidget>
#include <QThread>
#include <QTimer>
#include <QVBoxLayout>
#include <QWidget>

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

    auto addHeader = [this](const QString &text) {
        auto *item = new QListWidgetItem(text, m_nav);
        item->setFlags(Qt::NoItemFlags);
        item->setSizeHint(QSize(0, 30));
    };
    auto addPage = [this](const QString &text, int page) {
        auto *item = new QListWidgetItem(text, m_nav);
        item->setData(Qt::UserRole, page);
        item->setSizeHint(QSize(0, 38));
    };
    addHeader(QStringLiteral("我的设备"));
    addPage(QStringLiteral("本机"), 0);
    addHeader(QStringLiteral("远程协助"));
    addPage(QStringLiteral("开始协助"), 1);
    sideLayout->addWidget(m_nav);

    m_settingsButton = new QPushButton(QStringLiteral("设置"), sidebar);
    m_settingsButton->setObjectName(QStringLiteral("navButton"));
    m_settingsButton->setCheckable(true);
    m_settingsButton->setCursor(Qt::PointingHandCursor);
    sideLayout->addWidget(m_settingsButton);

    rootLayout->addWidget(sidebar);

    // --- 右侧页面 ---
    m_pages = new QStackedWidget(central);
    m_device = new DevicePage(m_pages);
    m_assist = new AssistPage(m_pages);
    m_settings = new SettingsPage(m_pages);
    m_pages->addWidget(m_device);   // 0
    m_pages->addWidget(m_assist);   // 1
    m_pages->addWidget(m_settings); // 2
    rootLayout->addWidget(m_pages, 1);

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
        if (row < 0)
            return;
        const QVariant page = m_nav->item(row)->data(Qt::UserRole);
        if (!page.isValid())
            return;
        m_settingsButton->setChecked(false);
        m_pages->setCurrentIndex(page.toInt());
    });
    connect(m_settingsButton, &QPushButton::toggled, this, [this](bool checked) {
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
    connect(m_net, &NetClient::response, this, &MainWindow::onResponse);
    connect(m_net, &NetClient::eventReceived, this, &MainWindow::onEvent);
    connect(m_net, &NetClient::videoFrame, this, [this](const QByteArray &payload) {
        if (m_remoteWindow)
            m_remoteWindow->handleVideoFrame(payload);
    });
    connect(m_net, &NetClient::errorOccurred, this, &MainWindow::onError);

    connect(m_assist, &AssistPage::connectRequested, this, &MainWindow::onConnectRequested);
    connect(m_assist, &AssistPage::policyChanged, this, &MainWindow::onPolicyChanged);
    connect(m_assist, &AssistPage::pairingRequested, this, [this] {
        if (!m_net->isConnected()) {
            appendLog(QStringLiteral("守护进程未连接，操作已忽略。"));
            return;
        }
        const QString id = m_net->sendRequest(QStringLiteral("pairing.create"), {});
        m_pending.insert(id, QStringLiteral("pairing.create"));
    });
    connect(m_settings, &SettingsPage::saveRequested, this,
            [this](const QString &url, const QStringList &stun, int fps, int bitrateKbps,
                   const QString &resolution, const QString &codec, bool allowInsecureHttp) {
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
                };
                const QString id =
                    m_net->sendRequest(QStringLiteral("settings.update"), params);
                m_pending.insert(id, QStringLiteral("settings.update"));
            });

    m_nav->setCurrentRow(3);

    const QString profile = qEnvironmentVariable("NYADESK_PROFILE", QStringLiteral("default"));
    m_procs = new ProcessManager(this);
    bool connected = m_net->connectToDaemon(profile, 300);
    if (!connected && m_procs->start(profile)) {
        for (int attempt = 0; attempt < 15 && !connected; ++attempt) {
            QCoreApplication::processEvents();
            QThread::msleep(200);
            connected = m_net->connectToDaemon(profile, 500);
        }
        if (connected)
            appendLog(QStringLiteral("已启动本机服务（nyadesk-net / nyadesk-host）。"));
        else
            appendLog(QStringLiteral("本机服务启动失败：%1").arg(m_procs->lastError()));
    }
    if (!connected)
        appendLog(QStringLiteral("无法连接本地 nyadesk-net 守护进程。"));
    m_settings->setServiceStatus(
        m_procs->managed() ? QStringLiteral("由本程序启动（退出 NyaDesk 即停止）")
                           : QStringLiteral("外部守护进程"));
    connect(qApp, &QCoreApplication::aboutToQuit, this, [this] {
        if (m_procs)
            m_procs->stop();
    });

    // Test hook: capture the new layout itself (window-only, no desktop grab).
    const QString mainShot = qEnvironmentVariable("NYADESK_MAIN_SCREENSHOT");
    if (!mainShot.isEmpty()) {
        QTimer::singleShot(3000, this, [this, mainShot] { grab().save(mainShot); });
    }
}

MainWindow::~MainWindow() {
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

void MainWindow::appendLog(const QString &text) { m_settings->appendLog(text); }

void MainWindow::onDaemonConnected() {
    appendLog(QStringLiteral("已连接 nyadesk-net。"));
    const QString id = m_net->sendRequest(QStringLiteral("device.info"), {});
    m_pending.insert(id, QStringLiteral("device.info"));

    // Optional automation/CLI entry: connect to this device id right away.
    const QString autoId = qEnvironmentVariable("NYADESK_AUTOCONNECT");
    if (!autoId.isEmpty())
        connectToTarget(autoId, qEnvironmentVariable("NYADESK_PASSWORD"));
}

void MainWindow::onDaemonDisconnected() {
    appendLog(QStringLiteral("与 nyadesk-net 的连接已断开。"));
    m_assist->setBusy(false);
}

void MainWindow::connectToTarget(const QString &deviceId, const QString &password) {
    m_password = password;
    QJsonObject params{{QStringLiteral("device_id"), deviceId},
                       {QStringLiteral("mode"), QStringLiteral("control")}};
    if (!password.isEmpty())
        params.insert(QStringLiteral("password"), password);
    const QString id = m_net->sendRequest(QStringLiteral("session.connect"), params);
    m_pending.insert(id, QStringLiteral("session.connect"));
    m_assist->setBusy(true);
    appendLog(QStringLiteral("正在直连设备 %1 …").arg(deviceId));
}

void MainWindow::onConnectRequested(const QString &input, const QString &password) {
    if (!m_net->isConnected()) {
        appendLog(QStringLiteral("守护进程未连接，操作已忽略。"));
        return;
    }
    static const QString alphabet = QStringLiteral("23456789ABCDEFGHJKLMNPQRSTUVWXYZ");
    bool isDeviceId = input.size() == 9;
    for (const QChar c : input) {
        if (!alphabet.contains(c)) {
            isDeviceId = false;
            break;
        }
    }
    if (isDeviceId) {
        connectToTarget(input, password);
        return;
    }

    m_password = password;
    QJsonObject params{{QStringLiteral("code"), input}};
    if (!password.isEmpty())
        params.insert(QStringLiteral("password"), password);
    const QString id = m_net->sendRequest(QStringLiteral("pairing.join"), params);
    m_pending.insert(id, QStringLiteral("pairing.join"));
    m_assist->setBusy(true);
    appendLog(QStringLiteral("正在查找设备 %1 …").arg(input));
}

void MainWindow::onPolicyChanged(bool autoAccept, bool allowControl) {
    if (!m_net->isConnected()) {
        appendLog(QStringLiteral("守护进程未连接，策略未保存。"));
        return;
    }
    QJsonObject params{{QStringLiteral("auto_accept"), autoAccept},
                       {QStringLiteral("allow_control"), allowControl}};
    const QString id = m_net->sendRequest(QStringLiteral("settings.update"), params);
    m_pending.insert(id, QStringLiteral("policy.update"));
    appendLog(QStringLiteral("本机被控策略已更新：%1 / %2")
                  .arg(autoAccept ? QStringLiteral("自动接受") : QStringLiteral("需确认"),
                       allowControl ? QStringLiteral("允许键鼠") : QStringLiteral("仅观看")));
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
            kind == QLatin1String("pairing.join"))
            m_assist->setBusy(false);
        return;
    }

    if (kind == QLatin1String("device.info") || kind.isEmpty()) {
        if (!result.contains(QStringLiteral("device_id")))
            return;
        m_deviceId = result.value(QStringLiteral("device_id")).toString();
        const QString name = result.value(QStringLiteral("name")).toString();
        const QString platform = result.value(QStringLiteral("platform")).toString();
        const bool online =
            result.value(QStringLiteral("server_connected")).toBool();
        const bool autoAccept = result.value(QStringLiteral("auto_accept")).toBool();
        const bool allowControl = result.value(QStringLiteral("allow_control")).toBool();
        m_assist->setDeviceId(m_deviceId, name);
        m_assist->setPolicy(autoAccept, allowControl);
        m_device->setInfo(name, m_deviceId, platform, online, autoAccept, allowControl);
        QStringList stun;
        for (const auto &value : result.value(QStringLiteral("stun")).toArray())
            stun.append(value.toString());
        m_settings->setSettings(result.value(QStringLiteral("server_url")).toString(), stun,
                                result.value(QStringLiteral("fps")).toInt(),
                                result.value(QStringLiteral("bitrate_kbps")).toInt(),
                                result.value(QStringLiteral("resolution")).toString(),
                                result.value(QStringLiteral("codec")).toString(),
                                result.value(QStringLiteral("allow_insecure_http")).toBool());
        return;
    }

    if (kind == QLatin1String("pairing.create")) {
        m_assist->setPairingCode(result.value(QStringLiteral("code")).toString());
        appendLog(QStringLiteral("已生成一次性配对码（5 分钟内有效）。"));
        return;
    }

    if (kind == QLatin1String("pairing.join")) {
        m_pendingDeviceId = result.value(QStringLiteral("device_id")).toString();
        appendLog(QStringLiteral("找到设备 %1，正在建立连接 …").arg(m_pendingDeviceId));
        connectToTarget(m_pendingDeviceId, m_password);
        return;
    }

    if (kind == QLatin1String("session.connect")) {
        appendLog(QStringLiteral("会话已创建：%1")
                      .arg(result.value(QStringLiteral("session_id")).toString()));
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
        if (state == QLatin1String("connected")) {
            m_assist->setBusy(false);
            appendLog(QStringLiteral("会话 %1 已连接（%2 %3）")
                          .arg(sessionId,
                               data.value(QStringLiteral("transport")).toString(),
                               data.value(QStringLiteral("addr")).toString()));
            openRemoteWindow(sessionId, QStringLiteral("远程设备 %1").arg(sessionId));
        } else if (state == QLatin1String("failed")) {
            m_assist->setBusy(false);
            appendLog(QStringLiteral("会话 %1 失败：%2")
                          .arg(sessionId,
                               data.value(QStringLiteral("error")).toString()));
        } else if (state == QLatin1String("closed")) {
            m_assist->setBusy(false);
            appendLog(QStringLiteral("会话 %1 已关闭").arg(sessionId));
            if (m_remoteWindow && m_remoteWindow->sessionId() == sessionId)
                m_remoteWindow->close();
        } else {
            appendLog(QStringLiteral("会话 %1 状态：%2").arg(sessionId, state));
        }
        return;
    }

    if (event == QLatin1String("session.incoming")) {
        handleIncoming(data);
        return;
    }

    if (event == QLatin1String("device.status")) {
        const bool online = data.value(QStringLiteral("online")).toBool();
        const QString error = data.value(QStringLiteral("error")).toString();
        m_device->setSignaling(online, error);
        appendLog(online ? QStringLiteral("信令服务器已连接")
                         : QStringLiteral("信令服务器断开：%1").arg(
                               error.isEmpty() ? QStringLiteral("连接失败") : error));
        return;
    }

    if (event == QLatin1String("session.stats")) {
        if (m_remoteWindow &&
            m_remoteWindow->sessionId() == data.value(QStringLiteral("session_id")).toString())
            m_remoteWindow->setStatus(data.value(QStringLiteral("rtt_ms")).toDouble());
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

    if (event == QLatin1String("error")) {
        appendLog(QStringLiteral("守护进程错误：%1 %2")
                      .arg(data.value(QStringLiteral("code")).toString(),
                           data.value(QStringLiteral("message")).toString()));
    }
}

void MainWindow::handleIncoming(const QJsonObject &data) {
    const QString sessionId = data.value(QStringLiteral("session_id")).toString();
    const QString from = data.value(QStringLiteral("from_device_id")).toString();

    QMessageBox box(this);
    box.setWindowTitle(QStringLiteral("连接请求"));
    box.setText(QStringLiteral("设备 %1 请求连接本机。\n允许对方进行键鼠控制吗？").arg(from));
    auto *allowControl = box.addButton(QStringLiteral("允许控制"),
                                       QMessageBox::AcceptRole);
    auto *viewOnly = box.addButton(QStringLiteral("仅观看"), QMessageBox::ActionRole);
    box.addButton(QStringLiteral("拒绝"), QMessageBox::RejectRole);
    box.exec();

    if (box.clickedButton() == allowControl) {
        m_net->acceptSession(sessionId, true, true);
        appendLog(QStringLiteral("已允许控制：%1").arg(from));
    } else if (box.clickedButton() == viewOnly) {
        m_net->acceptSession(sessionId, true, false);
        appendLog(QStringLiteral("已允许仅观看：%1").arg(from));
    } else {
        m_net->rejectSession(sessionId, QStringLiteral("declined by user"));
        appendLog(QStringLiteral("已拒绝：%1").arg(from));
    }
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
