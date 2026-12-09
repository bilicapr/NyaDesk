#pragma once

#include <QElapsedTimer>
#include <QHash>
#include <QJsonObject>
#include <QPointer>
#include <QSet>
#include <QString>

#include "framelesswindow.h"

class ApprovalPopup;
class AssistPage;
class FavoritesPage;
class NetClient;
class ProcessManager;
class QCloseEvent;
class QEvent;
class QLabel;
class QLineEdit;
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
    void changeEvent(QEvent *event) override;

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
    void onPolicyChanged(bool autoAccept);

private:
    void setupTrayIcon();
    void updateNavIcons();
    void setSignalingBadge(bool online, bool connecting, const QString &error = {});
    void appendLog(const QString &text);
    void activateMainWindow();
    void handleIncoming(const QJsonObject &data);
    void closeApprovalPopup(const QString &sessionId);
    void closeAllApprovalPopups();
    void showControlledBanner(const QString &sessionId, bool waitingForPermission = false);
    void hideControlledBanner();
    void updateControlledBanner();
    bool clientLocked() const;
    void lockClientOnMinimize();
    void updateClientLockPage();
    void setClientLockSession(const QString &sessionId, bool active);
    void submitClientUnlock();

    void setupDaemonConnection();
    void startDaemonConnection();
    void tryAttachDaemon();
    void shutdownDaemonConnection();
    void stopDaemonProcesses();
    void quitAfterSavingSettings();
    QString logRequestError(const QJsonObject &error);

    struct RemoteTarget {
        QString deviceId;
        QString pairingCode;
    };
    struct RemoteConnection {
        RemoteTarget target;
        QPointer<RemoteViewWindow> window;
    };

    void autoConnectFromEnvironment();
    bool connectToTarget(const QString &deviceId, const QString &pairingCode = {});
    void finishConnectAttempt();
    void openRemoteWindow(const QString &sessionId, const RemoteTarget &target);
    void closeRemoteWindows();
    void notifyRemoteWindowsDisconnected();
    bool handleOutgoingResponse(const QString &kind, const QString &id, bool ok,
                                const QJsonObject &result, const QJsonObject &error);
    void handleSessionEvent(const QString &event, const QJsonObject &data);
    void handleSessionState(const QJsonObject &data);

    NetClient *m_net = nullptr;
    ProcessManager *m_procs = nullptr;
    QStackedWidget *m_pages = nullptr;
    QListWidget *m_nav = nullptr;
    QPushButton *m_debugButton = nullptr;
    QPushButton *m_settingsButton = nullptr;
    QWidget *m_clientLockPage = nullptr;
    QLabel *m_clientLockMessage = nullptr;
    QLineEdit *m_clientLockPassword = nullptr;
    QLabel *m_clientLockError = nullptr;
    QPushButton *m_clientUnlockButton = nullptr;
    QWidget *m_signalRow = nullptr;
    QLabel *m_signalIcon = nullptr;
    QLabel *m_signalText = nullptr;
    bool m_signalingOnline = false;
    bool m_signalingConnecting = true;
    QString m_signalingError;
    QSystemTrayIcon *m_tray = nullptr;
    QTimer *m_attachTimer = nullptr;
    int m_attachAttempts = 0;
    bool m_initialProbe = false;
    bool m_attachInFlight = false;
    QString m_profile;
    AssistPage *m_assist = nullptr;
    FavoritesPage *m_favorites = nullptr;
    SettingsPage *m_settings = nullptr;
    QHash<QString, QString> m_pending;
    QHash<QString, RemoteConnection> m_remoteWindows;
    QHash<QString, QPointer<ApprovalPopup>> m_approvalPopups;
    QWidget *m_controlledBar = nullptr;
    QLabel *m_controlledText = nullptr;
    QPushButton *m_controlledDisconnect = nullptr;
    QTimer *m_controlledTimer = nullptr;
    QElapsedTimer m_controlledSince;
    QString m_controlledSessionId;
    bool m_waitingForDesktopPermission = false;
    QHash<QString, QString> m_incomingPeers;
    QSet<QString> m_assistedLockSessions;
    bool m_minimizeLockActive = false;
    int m_pageBeforeClientLock = 0;
    RemoteTarget m_connectingTarget;
    QString m_connectRequestId;
    QString m_networkSaveId;
    QString m_connectingSessionId;
    bool m_quitting = false;
    bool m_trayHintShown = false;
    QString m_deviceId;
    QString m_pairCode;
};
