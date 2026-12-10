#include "mainwindow.h"

#include <QCoreApplication>
#include <QJsonArray>
#include <QStringList>
#include <QSystemTrayIcon>
#include <QTimer>

#include <chrono>
#include <cstdlib>
#include <thread>

#include "assistpage.h"
#include "debuglog.h"
#include "netclient.h"
#include "pages.h"
#include "preferences.h"
#include "processmanager.h"

void MainWindow::setupDaemonConnection() {
    m_net = new NetClient(this);
    connect(m_net, &NetClient::daemonConnected, this, &MainWindow::onDaemonConnected);
    connect(m_net, &NetClient::daemonDisconnected, this,
            &MainWindow::onDaemonDisconnected);
    connect(m_net, &NetClient::connectFailed, this, &MainWindow::onDaemonConnectFailed);
    connect(m_net, &NetClient::response, this, &MainWindow::onResponse);
    connect(m_net, &NetClient::eventReceived, this, &MainWindow::onEvent);
    connect(m_net, &NetClient::errorOccurred, this, &MainWindow::onError);

    connect(m_assist, &AssistPage::pairingRequested, this, [this] {
        if (!m_net->isConnected()) {
            if (AssistPairing::clearIfExpired(*m_assist))
                m_pairCode.clear();
            appendLog(I18n::tr("守护进程未连接，操作已忽略。"));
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
            appendLog(I18n::tr("守护进程未连接，验证码策略未保存。"));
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
    connect(m_assist, &AssistPage::policyChanged, this, &MainWindow::onPolicyChanged);
    connect(m_settings, &SettingsPage::policyChanged, this, &MainWindow::onPolicyChanged);
    connect(m_settings, &SettingsPage::allowControlChanged, this, [this](bool allowControl) {
        if (!m_net->isConnected()) {
            appendLog(I18n::tr("守护进程未连接，策略未保存。"));
            return;
        }
        const QString id = m_net->sendRequest(
            QStringLiteral("settings.update"),
            QJsonObject{{QStringLiteral("allow_control"), allowControl}});
        m_pending.insert(id, QStringLiteral("allow_control.update"));
        appendLog(allowControl
                      ? I18n::tr("已允许远程控制（键鼠），后续会话可使用键盘和鼠标")
                      : I18n::tr("已关闭远程控制（键鼠），后续会话默认仅观看"));
    });
    connect(m_settings, &SettingsPage::qualitySaveRequested, this, [this](const QJsonObject &settings) {
        if (!m_net->isConnected()) {
            m_settings->setSaveResult(false, I18n::tr("守护进程未连接"));
            return;
        }
        const QString id = m_net->sendRequest(QStringLiteral("settings.update"), settings);
        m_pending.insert(id, QStringLiteral("quality.save"));
    });
    connect(m_settings, &SettingsPage::networkSaveRequested, this, [this](const QJsonObject &settings) {
        if (!m_net->isConnected()) {
            m_settings->setNetworkDisconnected();
            return;
        }
        m_networkSaveId = m_net->sendRequest(QStringLiteral("settings.update"), settings);
    });

    m_profile = qEnvironmentVariable("NYADESK_PROFILE", QStringLiteral("default"));
    m_procs = new ProcessManager(this);
    m_attachTimer = new QTimer(this);
    m_attachTimer->setInterval(40);
    connect(m_attachTimer, &QTimer::timeout, this, &MainWindow::tryAttachDaemon);
}

void MainWindow::startDaemonConnection() {
    // Non-blocking async probe so startup never stalls the GUI main thread.
    // An empty profile would make the pipe name invalid, so fall back before
    // the first probe instead of reporting a confusing "invalid name".
    if (m_profile.isEmpty())
        m_profile = QStringLiteral("default");
    DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                                 QStringLiteral("attach probe profile='%1'").arg(m_profile));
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
        appendLog(I18n::tr("无法连接本地 nyadesk-net 守护进程。"));
        setSignalingBadge(false, false, I18n::tr("本地服务未响应"));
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
            appendLog(I18n::tr("本机服务启动失败：%1").arg(m_procs->lastError()));
            setSignalingBadge(false, false, m_procs->lastError());
            return;
        }
        m_attachAttempts = 0;
        m_attachTimer->start();
    }
}

void MainWindow::shutdownDaemonConnection() {
    // Destroy order matters: stopping the daemon makes the sockets emit
    // disconnect signals, which must not reach a half-destroyed window.
    if (m_net) {
        QObject::disconnect(m_net, nullptr, this, nullptr);
        m_net->shutdown();
    }
    if (m_procs)
        QObject::disconnect(m_procs, nullptr, this, nullptr);
    stopDaemonProcesses();
}

void MainWindow::stopDaemonProcesses() {
    if (m_procs)
        m_procs->stop();
}

void MainWindow::onDaemonConnected() {
    m_attachInFlight = false;
    if (m_attachTimer && m_attachTimer->isActive()) {
        m_attachTimer->stop();
        appendLog(I18n::tr("已启动本机服务。"));
    } else if (m_initialProbe) {
        m_initialProbe = false;
    }
    appendLog(I18n::tr("已连接 nyadesk-net。"));
    const QString id = m_net->sendRequest(QStringLiteral("device.info"), {});
    m_pending.insert(id, QStringLiteral("device.info"));
    autoConnectFromEnvironment();
}

void MainWindow::onDaemonDisconnected() {
    closeAllApprovalPopups();
    finishConnectAttempt();
    m_pending.clear();
    m_networkSaveId.clear();
    m_settings->setNetworkDisconnected();
    if (m_quitting)
        qApp->quit();
    hideControlledBanner();
    m_incomingPeers.clear();
    notifyRemoteWindowsDisconnected();
    appendLog(I18n::tr("与 nyadesk-net 的连接已断开。"));
    m_assist->setBusy(false);
    setSignalingBadge(false, false, I18n::tr("与本地守护进程断开"));
}

void MainWindow::onPolicyChanged(bool autoAccept) {
    m_assist->setPolicy(autoAccept);
    m_settings->setPolicy(autoAccept);
    if (!m_net->isConnected()) {
        appendLog(I18n::tr("守护进程未连接，策略未保存。"));
        return;
    }
    QJsonObject params{{QStringLiteral("auto_accept"), autoAccept}};
    const QString id = m_net->sendRequest(QStringLiteral("settings.update"), params);
    m_pending.insert(id, QStringLiteral("policy.update"));
    appendLog(I18n::tr("本机被控策略已更新：%1")
                  .arg(autoAccept ? I18n::tr("自动接受") : I18n::tr("需确认")));
}

void MainWindow::onResponse(const QString &id, bool ok, const QJsonObject &result,
                            const QJsonObject &error) {
    if (!m_networkSaveId.isEmpty() && id == m_networkSaveId) {
        m_networkSaveId.clear();
        if (!ok)
            appendLog(I18n::tr("网络设置未保存：%1").arg(error.value(QStringLiteral("message")).toString()));
        m_settings->finishNetworkSave(ok);
        if (m_quitting && m_networkSaveId.isEmpty())
            qApp->quit();
        return;
    }
    const QString kind = m_pending.take(id);
    if (handleOutgoingResponse(kind, id, ok, result, error))
        return;

    if (!ok) {
        const QString message = logRequestError(error);
        if (kind == QLatin1String("quality.save"))
            m_settings->setSaveResult(false, message);
        if (kind == QLatin1String("pairing.create") && AssistPairing::clearIfExpired(*m_assist))
            m_pairCode.clear();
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
        const bool allowControl = result.value(QStringLiteral("allow_control")).toBool(true);
        const QString pairRefresh = result.value(QStringLiteral("pairing_refresh")).toString();
        const QString pairMode = result.value(QStringLiteral("pairing_mode")).toString();
        const QString pairCustom = result.value(QStringLiteral("pairing_custom_code")).toString();
        m_assist->setDeviceId(m_deviceId, name);
        m_assist->setPolicy(autoAccept);
        m_assist->setPairingPolicy(pairRefresh, pairMode, pairCustom);
        m_settings->setPolicy(autoAccept);
        m_settings->setAllowControl(allowControl);
        m_settings->setPairingPolicy(pairRefresh, pairMode, pairCustom);
        m_pairCode = AssistPairing::setCode(*m_assist,
            result.value(QStringLiteral("pairing_code")).toString(),
            result.value(QStringLiteral("pairing_expires_at")).toInteger());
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
        m_pairCode = AssistPairing::setCode(*m_assist,
            result.value(QStringLiteral("code")).toString(),
            result.value(QStringLiteral("expires_at")).toInteger());
        if (!m_pairCode.isEmpty())
            appendLog(I18n::tr("已刷新配对码。"));
        return;
    }

    if (kind == QLatin1String("quality.save")) {
        m_settings->setSaveResult(true, QString());
        return;
    }
}

void MainWindow::onEvent(const QString &event, const QJsonObject &data) {
    if (event.startsWith(QLatin1String("session."))) {
        handleSessionEvent(event, data);
        return;
    }

    if (event == QLatin1String("pairing.updated")) {
        const QString previousCode = m_pairCode;
        // A renewal can extend the deadline without changing the code.
        m_pairCode = AssistPairing::setCode(*m_assist,
            data.value(QStringLiteral("code")).toString(),
            data.value(QStringLiteral("expires_at")).toInteger());
        if (!m_pairCode.isEmpty() && m_pairCode != previousCode)
            appendLog(I18n::tr("配对码已自动更新。"));
        return;
    }

    if (event == QLatin1String("device.status")) {
        const bool online = data.value(QStringLiteral("online")).toBool();
        const QString error = data.value(QStringLiteral("error")).toString();
        setSignalingBadge(online, false, error);
        appendLog(online ? I18n::tr("信令服务器已连接")
                         : I18n::tr("信令服务器断开：%1").arg(
                               error.isEmpty() ? I18n::tr("连接失败") : error));
        return;
    }

    if (event == QLatin1String("error")) {
        const QString code = data.value(QStringLiteral("code")).toString();
        const QString message = data.value(QStringLiteral("message")).toString();
        appendLog(I18n::tr("守护进程错误：%1 %2").arg(code, message));
        return;
    }
}

QString MainWindow::logRequestError(const QJsonObject &error) {
    const QString message =
        I18n::tr("请求失败 [%1]: %2")
            .arg(error.value(QStringLiteral("code")).toString(),
                 error.value(QStringLiteral("message")).toString());
    appendLog(message);
    return message;
}

void MainWindow::quitAfterSavingSettings() {
    DebugLog *log = DebugLog::instance();
    if (m_quitting) {
        // A second request means the first one is still waiting on the daemon
        // or a modal loop swallowed it. Stop now instead of ignoring the click.
        log->append(QStringLiteral("UI"), QStringLiteral("WARN"),
                    QStringLiteral("quit requested again; forcing exit"));
        QCoreApplication::exit(0);
        return;
    }
    m_quitting = true;
    log->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                QStringLiteral("quit requested (pending network save=%1)")
                    .arg(m_networkSaveId.isEmpty() ? QStringLiteral("no")
                                                   : QStringLiteral("yes")));
    // Immediate feedback: leaving the window and tray icon visible while
    // settings flush and helpers stop reads as "quit did nothing".
    hide();
    if (m_tray)
        m_tray->hide();
    m_settings->saveNetworkText();
    closeAllApprovalPopups();
    closeRemoteWindows();
    // Last resort: a helper stuck in the kernel or a nested modal loop must not
    // keep the process alive after the user asked it to leave. The Windows job
    // object and the daemon's UI watchdog clean up the children either way.
    std::thread([] {
        std::this_thread::sleep_for(std::chrono::seconds(12));
        std::_Exit(0);
    }).detach();
    if (m_networkSaveId.isEmpty()) {
        qApp->quit();
    } else {
        QTimer::singleShot(1500, qApp, &QCoreApplication::quit);
    }
}

void MainWindow::onError(const QString &message) { appendLog(message); }
