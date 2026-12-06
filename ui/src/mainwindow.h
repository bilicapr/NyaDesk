#pragma once

#include <QHash>
#include <QJsonObject>
#include <QString>

#include "framelesswindow.h"

class AssistPage;
class DevicePage;
class NetClient;
class ProcessManager;
class QListWidget;
class QPushButton;
class QStackedWidget;
class RemoteViewWindow;
class SettingsPage;

class MainWindow : public FramelessWindow {
    Q_OBJECT

public:
    explicit MainWindow(QWidget *parent = nullptr);
    ~MainWindow() override;

private slots:
    void onDaemonConnected();
    void onDaemonDisconnected();
    void onResponse(const QString &id, bool ok, const QJsonObject &result,
                    const QJsonObject &error);
    void onEvent(const QString &event, const QJsonObject &data);
    void onError(const QString &message);
    void onConnectRequested(const QString &input, const QString &password);
    void onPolicyChanged(bool autoAccept, bool allowControl);

private:
    void appendLog(const QString &text);
    void connectToTarget(const QString &deviceId, const QString &password);
    void openRemoteWindow(const QString &sessionId, const QString &title);
    void handleIncoming(const QJsonObject &data);

    NetClient *m_net = nullptr;
    ProcessManager *m_procs = nullptr;
    QStackedWidget *m_pages = nullptr;
    QListWidget *m_nav = nullptr;
    QPushButton *m_settingsButton = nullptr;
    AssistPage *m_assist = nullptr;
    DevicePage *m_device = nullptr;
    SettingsPage *m_settings = nullptr;
    QHash<QString, QString> m_pending;
    RemoteViewWindow *m_remoteWindow = nullptr;
    QString m_pendingDeviceId;
    QString m_password;
    QString m_deviceId;
};
