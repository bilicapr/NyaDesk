#pragma once

#include <QElapsedTimer>
#include <QHash>
#include <QJsonObject>
#include <QPointer>
#include <QString>

#include "framelesswindow.h"

class ApprovalPopup;
class AssistPage;
class DevicePage;
class NetClient;
class ProcessManager;
class QCloseEvent;
class QLabel;
class QListWidget;
class QPushButton;
class QStackedWidget;
class QSystemTrayIcon;
class QTimer;
class RemoteViewWindow;
class SettingsPage;

class MainWindow : public FramelessWindow {
    Q_OBJECT

public:
    explicit MainWindow(QWidget *parent = nullptr);
    ~MainWindow() override;

protected:
    void closeEvent(QCloseEvent *event) override;

private slots:
    void onDaemonConnected();
    void onDaemonDisconnected();
    void onDaemonConnectFailed(const QString &reason);
    void onResponse(const QString &id, bool ok, const QJsonObject &result,
                    const QJsonObject &error);
    void onEvent(const QString &event, const QJsonObject &data);
    void onError(const QString &message);
    void onConnectRequested(const QString &input, const QString &pairingCode);
    void onCancelConnectRequested();
    void onPolicyChanged(bool autoAccept, bool allowControl);

private:
    void setupTrayIcon();
    void updateNavIcons();
    void startDaemonConnection();
    void tryAttachDaemon();
    void setSignalingBadge(bool online, bool connecting, const QString &error = {});
    void appendLog(const QString &text);
    void connectToTarget(const QString &deviceId, const QString &pairingCode = {});
    void openRemoteWindow(const QString &sessionId, const QString &title);
    void handleIncoming(const QJsonObject &data);
    void closeApprovalPopup(const QString &sessionId);
    void closeAllApprovalPopups();
    void showControlledBanner(const QString &sessionId);
    void hideControlledBanner();
    void updateControlledBanner();

    NetClient *m_net = nullptr;
    ProcessManager *m_procs = nullptr;
    QStackedWidget *m_pages = nullptr;
    QListWidget *m_nav = nullptr;
    QPushButton *m_debugButton = nullptr;
    QPushButton *m_settingsButton = nullptr;
    QWidget *m_signalRow = nullptr;
    QLabel *m_signalIcon = nullptr;
    QLabel *m_signalText = nullptr;
    QSystemTrayIcon *m_tray = nullptr;
    QTimer *m_attachTimer = nullptr;
    int m_attachAttempts = 0;
    bool m_initialProbe = false;
    bool m_attachInFlight = false;
    QString m_profile;
    AssistPage *m_assist = nullptr;
    DevicePage *m_device = nullptr;
    SettingsPage *m_settings = nullptr;
    QHash<QString, QString> m_pending;
    RemoteViewWindow *m_remoteWindow = nullptr;
    QHash<QString, QPointer<ApprovalPopup>> m_approvalPopups;
    QWidget *m_controlledBar = nullptr;
    QLabel *m_controlledText = nullptr;
    QPushButton *m_controlledDisconnect = nullptr;
    QTimer *m_controlledTimer = nullptr;
    QElapsedTimer m_controlledSince;
    QString m_controlledSessionId;
    QHash<QString, QString> m_incomingPeers;
    QString m_pendingDeviceId;
    QString m_pendingPairingCode;
    QString m_connectingSessionId;
    QString m_lastTargetDeviceId;
    QString m_lastTargetPairingCode;
    bool m_cancelPendingJoin = false;
    bool m_quitting = false;
    bool m_trayNotified = false;
    QString m_deviceId;
    QString m_pairCode;
};
