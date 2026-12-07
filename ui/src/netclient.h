#pragma once

#include <QByteArray>
#include <QJsonObject>
#include <QLocalSocket>
#include <QObject>
#include <QString>

// NetClient speaks the NyaDesk local IPC protocol (proto/protocol.md §2)
// to the nyadesk-net daemon: a control connection (JSON-RPC + input events)
// and a media connection (binary video frames).
class NetClient : public QObject {
    Q_OBJECT

public:
    explicit NetClient(QObject *parent = nullptr);

    // Connects control + media sockets and sends the protocol hello.
    // Returns false on control-connection failure.
    bool connectToDaemon(const QString &profile = QStringLiteral("default"),
                          int timeoutMs = 3000);

    bool isConnected() const;
    // Detach the sockets so no signal reaches a half-destroyed receiver.
    void shutdown();
    QString profile() const { return m_profile; }

    // Low-level request; returns the request id used in the response signal.
    QString sendRequest(const QString &method, const QJsonObject &params);

    // RPC helpers.
    void requestDeviceInfo();
    void createPairing();
    void joinPairing(const QString &code, const QString &password = {});
    QString connectSession(const QString &deviceId, const QString &password,
                           const QString &mode, const QString &pairingCode = {});
    void acceptSession(const QString &sessionId, bool view, bool control);
    void rejectSession(const QString &sessionId, const QString &reason);
    void closeSession(const QString &sessionId);
    void updateSettings(const QJsonObject &settings);

    // Input events (type 3) for an active session.
    void sendInput(const QString &sessionId, const QJsonObject &event);
    // Live session control RPC (quality, fps, resolution, monitor, security).
    void sendSessionControl(const QString &sessionId, const QJsonObject &params);

signals:
    void daemonConnected();
    void daemonDisconnected();
    void response(const QString &id, bool ok, const QJsonObject &result,
                  const QJsonObject &error);
    void eventReceived(const QString &event, const QJsonObject &data);
    void videoFrame(const QByteArray &payload);
    void errorOccurred(const QString &message);

private slots:
    void onControlReadyRead();
    void onMediaReadyRead();
    void onControlDisconnected();

private:
    QString sendRpc(const QString &method, const QJsonObject &params);
    QString sendRpcOn(QLocalSocket *socket, const QString &method,
                      const QJsonObject &params);
    static void sendFrame(QLocalSocket *socket, quint8 type,
                          const QByteArray &payload);
    void processBuffer(QLocalSocket *socket, QByteArray &buffer);

    static QString controlServerName(const QString &profile);
    static QString mediaServerName(const QString &profile);

    QLocalSocket m_control;
    QLocalSocket m_media;
    QByteArray m_controlBuffer;
    QByteArray m_mediaBuffer;
    QString m_profile;
    bool m_connecting = false;
    quint64 m_nextId = 1;
};
