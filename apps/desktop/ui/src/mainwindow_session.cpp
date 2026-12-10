#include "mainwindow.h"

#include <QInputDialog>
#include <QJsonArray>
#include <QLineEdit>
#include <QTimer>

#include "debuglog.h"
#include "devicestore.h"
#include "netclient.h"
#include "pages.h"
#include "preferences.h"
#include "remoteviewwindow.h"

void MainWindow::autoConnectFromEnvironment() {
    // Optional automation/CLI entry: connect to this device id right away.
    const QString autoId = qEnvironmentVariable("NYADESK_AUTOCONNECT");
    if (!autoId.isEmpty()) {
        QString autoCode = qEnvironmentVariable("NYADESK_PAIRING_CODE");
        if (autoCode.isEmpty())
            autoCode = qEnvironmentVariable("NYADESK_PASSWORD");
        connectToTarget(autoId, autoCode);
    }
}

bool MainWindow::connectToTarget(const QString &deviceId, const QString &pairingCode) {
    if (m_quitting || !m_net->isConnected())
        return false;
    for (const auto &connection : m_remoteWindows) {
        auto *window = connection.window.data();
        if (window && !window->sessionEnded() && connection.target.deviceId == deviceId) {
            if (window->isMinimized())
                window->showNormal();
            window->raise();
            window->activateWindow();
            return true;
        }
    }
    if (!m_connectRequestId.isEmpty())
        return false;

    m_connectingTarget = {deviceId, {}};
    m_connectRequestId = m_net->connectSession(deviceId, QString(), QStringLiteral("control"),
                                                pairingCode);
    m_pending.insert(m_connectRequestId, QStringLiteral("session.connect"));
    m_assist->rememberDevice(deviceId);
    if (pairingCode.isEmpty()) {
        m_assist->setBusy(true, I18n::tr("等待对方同意连接…"));
        appendLog(I18n::tr("正在直连设备 %1（未使用配对码，等待对方确认…）").arg(deviceId));
    } else {
        m_assist->setBusy(true, I18n::tr("正在建立直连…"));
        appendLog(I18n::tr("正在使用配对码连接设备 %1 …").arg(deviceId));
    }
    return true;
}

void MainWindow::onConnectRequested(const QString &input, const QString &pairingCode) {
    if (!m_net->isConnected()) {
        appendLog(I18n::tr("守护进程未连接，操作已忽略。"));
        m_assist->setConnectingStatus(I18n::tr("本机服务未连接，请稍后重试"), true);
        return;
    }
    if (DeviceStore::isDeviceId(input)) {
        connectToTarget(input.toUpper(), pairingCode);
        return;
    }
    if (!m_connectRequestId.isEmpty())
        return;

    m_connectingTarget = {QString(), input};
    const QJsonObject params{{QStringLiteral("code"), input}};
    m_connectRequestId = m_net->sendRequest(QStringLiteral("pairing.join"), params);
    m_pending.insert(m_connectRequestId, QStringLiteral("pairing.join"));
    m_assist->setBusy(true, I18n::tr("正在查找设备…"));
    appendLog(I18n::tr("正在查找设备…"));
}

void MainWindow::finishConnectAttempt() {
    m_pending.remove(m_connectRequestId);
    m_connectRequestId.clear();
    m_connectingSessionId.clear();
    m_connectingTarget = {};
    m_assist->setBusy(false);
}

void MainWindow::onCancelConnectRequested() {
    if (!m_connectingSessionId.isEmpty()) {
        if (m_net->isConnected())
            m_net->closeSession(m_connectingSessionId);
        appendLog(I18n::tr("已取消连接：%1").arg(m_connectingSessionId));
    } else {
        // Keep the RPC entry so a late session.connect response can close its session.
        m_connectRequestId.clear();
        appendLog(I18n::tr("已取消连接请求。"));
    }
    finishConnectAttempt();
    m_assist->setConnectingStatus(I18n::tr("已取消连接"), false);
}

bool MainWindow::handleOutgoingResponse(const QString &kind, const QString &id, bool ok,
                                        const QJsonObject &result, const QJsonObject &error) {
    if (kind != QLatin1String("session.connect") && kind != QLatin1String("pairing.join"))
        return false;

    if (id != m_connectRequestId) {
        const QString sessionId = result.value(QStringLiteral("session_id")).toString();
        if (ok && !sessionId.isEmpty() && m_net->isConnected())
            m_net->closeSession(sessionId);
        return true;
    }
    if (!ok) {
        const QString message = logRequestError(error);
        finishConnectAttempt();
        const QString errMsg = error.value(QStringLiteral("message")).toString();
        m_assist->setConnectingStatus(
            errMsg.isEmpty() ? message : I18n::tr("连接失败：%1").arg(errMsg), true);
        return true;
    }

    if (kind == QLatin1String("pairing.join")) {
        const QString deviceId = result.value(QStringLiteral("device_id")).toString();
        const QString pairingCode = m_connectingTarget.pairingCode;
        finishConnectAttempt();
        if (!deviceId.isEmpty()) {
            appendLog(I18n::tr("找到设备 %1，正在建立连接 …").arg(deviceId));
            connectToTarget(deviceId, pairingCode);
        }
    } else {
        m_connectingSessionId = result.value(QStringLiteral("session_id")).toString();
        appendLog(I18n::tr("会话已创建：%1").arg(m_connectingSessionId));
    }
    return true;
}

void MainWindow::handleSessionEvent(const QString &event, const QJsonObject &data) {
    if (event == QLatin1String("session.state")) {
        handleSessionState(data);
        return;
    }

    if (event == QLatin1String("session.incoming")) {
        handleIncoming(data);
        return;
    }

    const QString sessionId = data.value(QStringLiteral("session_id")).toString();
    if (event == QLatin1String("session.waiting_desktop")) {
        if (!sessionId.isEmpty() && (m_controlledSessionId.isEmpty() || m_controlledSessionId == sessionId)) {
            closeApprovalPopup(sessionId);
            showControlledBanner(sessionId, true);
        }
        return;
    }
    if (auto *window = m_remoteWindows.value(sessionId).window.data()) {
        if (event == QLatin1String("session.stats")) {
            window->setStatus(data.value(QStringLiteral("rtt_ms")).toDouble(),
                              data.value(QStringLiteral("addr")).toString(),
                              data.value(QStringLiteral("transport")).toString());
        } else if (event == QLatin1String("session.permission")) {
            window->setPermission(data.value(QStringLiteral("view")).toBool(),
                                  data.value(QStringLiteral("control")).toBool());
        } else if (event == QLatin1String("session.control")) {
            window->handleControlEvent(data);
        }
    }
}

void MainWindow::handleSessionState(const QJsonObject &data) {
    const QString state = data.value(QStringLiteral("state")).toString();
    const QString sessionId = data.value(QStringLiteral("session_id")).toString();
    if (sessionId.isEmpty())
        return;
    const bool connected = state == QLatin1String("connected");
    const bool failed = state == QLatin1String("failed");
    const bool ended = failed || state == QLatin1String("closed");
    const QJsonValue error = data.value(QStringLiteral("error"));
    QString reason = error.isObject() ? error.toObject().value(QStringLiteral("message")).toString()
                                      : error.toString();
    if (error.toObject().value(QStringLiteral("code")).toString() == QLatin1String("DEVICE_OFFLINE"))
        reason = I18n::tr("对方设备未上线");
    const QString transport = data.value(QStringLiteral("transport")).toString();
    const QString address = data.value(QStringLiteral("addr")).toString();
    if (data.value(QStringLiteral("role")).toString() == QLatin1String("host")) {
        if (connected) {
            setClientLockSession(sessionId, true);
            closeApprovalPopup(sessionId);
            showControlledBanner(sessionId);
            appendLog(I18n::tr("本机开始共享桌面：%1（%2 %3）")
                          .arg(m_incomingPeers.value(sessionId, sessionId), transport, address));
        } else if (ended) {
            setClientLockSession(sessionId, false);
            closeApprovalPopup(sessionId);
            if (sessionId == m_controlledSessionId)
                hideControlledBanner();
            m_incomingPeers.remove(sessionId);
            appendLog(failed ? I18n::tr("被控会话异常结束：%1").arg(reason)
                             : I18n::tr("本机被控结束：%1").arg(sessionId));
        }
        return;
    }

    const QString requestId = data.value(QStringLiteral("request_id")).toString();
    const bool dialing = sessionId == m_connectingSessionId ||
                         (!requestId.isEmpty() && requestId == m_connectRequestId);
    if (dialing)
        m_connectingSessionId = sessionId;
    if (connected) {
        if (dialing) {
            const RemoteTarget target = m_connectingTarget;
            finishConnectAttempt();
            appendLog(I18n::tr("会话 %1 已连接（%2 %3）").arg(sessionId, transport, address));
            openRemoteWindow(sessionId, target);
            if (auto *window = m_remoteWindows.value(sessionId).window.data()) {
                window->setVideoCodecs(data.value(QStringLiteral("video_codecs")).toArray());
                window->setPeerPlatform(data.value(QStringLiteral("peer_platform")).toString());
                window->setStatus(-1.0, address, transport);
            }
        }
    } else if (ended) {
        if (dialing) {
            finishConnectAttempt();
            const QString status = failed ? (reason.isEmpty() ? I18n::tr("连接失败")
                                                            : I18n::tr("连接失败：%1").arg(reason))
                                          : I18n::tr("连接已取消");
            m_assist->setConnectingStatus(status, failed);
        }
        if (auto *window = m_remoteWindows.value(sessionId).window.data()) {
            window->notifyRemoteDisconnected(failed ? reason : I18n::tr("对方已结束远程协助"));
        }
        appendLog(failed ? I18n::tr("会话 %1 失败：%2").arg(sessionId, reason)
                         : I18n::tr("会话 %1 已关闭").arg(sessionId));
    } else {
        if (dialing && state == QLatin1String("authorizing"))
            m_assist->setConnectingStatus(I18n::tr("正在验证权限…"), false);
        appendLog(I18n::tr("会话 %1 状态：%2").arg(sessionId, state));
    }
}

void MainWindow::notifyRemoteWindowsDisconnected() {
    for (const auto &connection : m_remoteWindows) {
        if (connection.window && !connection.window->sessionEnded())
            connection.window->notifyRemoteDisconnected(I18n::tr("与本地服务的连接已断开"));
    }
}

void MainWindow::closeRemoteWindows() {
    const auto connections = m_remoteWindows.values();
    for (const auto &connection : connections) {
        if (connection.window)
            connection.window->close();
    }
}

void MainWindow::openRemoteWindow(const QString &sessionId, const RemoteTarget &target) {
    if (m_quitting || m_remoteWindows.contains(sessionId))
        return;
    const auto connections = m_remoteWindows.values();
    for (const auto &connection : connections) {
        if (connection.window && connection.window->sessionEnded() &&
            connection.target.deviceId == target.deviceId)
            connection.window->close();
    }
    const QString title = AssistPage::deviceDisplayName(target.deviceId);
    auto *window = new RemoteViewWindow(m_net, sessionId, title);
    m_remoteWindows.insert(sessionId, {target, window});
    connect(window, &RemoteViewWindow::closed, this, [this](const QString &id) {
        m_remoteWindows.remove(id);
        DebugLog::instance()->removeSessionPerf(id);
    });
    connect(window, &RemoteViewWindow::reconnectRequested, this, [this, window, deviceId = target.deviceId] {
        auto *dialog = new QInputDialog(window);
        dialog->setAttribute(Qt::WA_DeleteOnClose);
        dialog->setWindowTitle(I18n::tr("重新连接"));
        dialog->setLabelText(I18n::tr("设备验证码（选填，填写后可一键免确认直连）"));
        dialog->setTextEchoMode(QLineEdit::Password);
        dialog->setOkButtonText(I18n::tr("连接"));
        dialog->setCancelButtonText(I18n::tr("取消"));
        connect(dialog, &QInputDialog::textValueSelected, this, [this, window, deviceId](const QString &code) {
            if (connectToTarget(deviceId, code.trimmed()))
                window->close();
            else
                activateMainWindow();
        });
        dialog->open();
    });
    window->show();

    // Test hook: capture this session even if another window opens first.
    const QString shot = qEnvironmentVariable("NYADESK_SCREENSHOT");
    if (!shot.isEmpty()) {
        QTimer::singleShot(6000, window, [this, window, shot] {
            const bool saved = window->grab().save(shot);
            appendLog(saved ? I18n::tr("截图已保存：%1").arg(shot)
                            : I18n::tr("截图保存失败：%1").arg(shot));
        });
    }
}
