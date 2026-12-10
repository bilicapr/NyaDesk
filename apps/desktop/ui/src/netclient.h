#pragma once

#include <memory>

#include <QByteArray>
#include <QJsonObject>
#include <QHash>
#include <QLocalSocket>
#include <QObject>
#include <QString>
#include <QThread>

#include "mediareader.h"
#include <QTimer>

class AudioOutput;

// NetClient speaks the NyaDesk local IPC protocol (proto/protocol.md §2)
// to the nyadesk-net daemon: a control connection (JSON-RPC + input events)
// on the UI thread and a dedicated background IO thread for the binary media
// connection (eliminating GUI-thread blocking and extra payload copies).
class NetClient : public QObject {
    Q_OBJECT

public:
    explicit NetClient(QObject *parent = nullptr);
    ~NetClient() override;

    // Starts an asynchronous connection attempt to control + media sockets.
    // Emits daemonConnected() on success or connectFailed() on failure.
    void connectToDaemonAsync(const QString &profile = QStringLiteral("default"));

    bool isConnected() const;
    // Detach the sockets so no signal reaches a half-destroyed receiver.
    void shutdown();
    QString profile() const { return m_profile; }

    // Registers a thread-safe direct sink called from the Media IO thread
    // (zero GUI-thread hops for incoming video frames).
    void setVideoPacketSink(quint64 sessionId, MediaReaderWorker::VideoSink sink);

    // Remote system audio is played by a single AudioOutput owned here. Mute
    // state is shared by every control window (latest one wins).
    void setAudioMuted(bool muted);
    bool audioMuted() const;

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
    void stopSharing(const QString &sessionId);
    void updateSettings(const QJsonObject &settings);

    // Input events (type 3) for an active session (non-blocking write, no forced flush).
    void sendInput(const QString &sessionId, const QJsonObject &event);
    // Live session control RPC (quality, fps, resolution, monitor, security).
    void sendSessionControl(const QString &sessionId, const QJsonObject &params);

signals:
    void daemonConnected();
    void daemonDisconnected();
    void connectFailed(const QString &reason);
    void response(const QString &id, bool ok, const QJsonObject &result,
                  const QJsonObject &error);
    void eventReceived(const QString &event, const QJsonObject &data);
    void errorOccurred(const QString &message);

private slots:
    void onControlConnected();
    void onControlReadyRead();
    void onControlDisconnected();

private:
    QString sendRpc(const QString &method, const QJsonObject &params);
    void processBuffer();
    bool finishControlHandshake(const QJsonObject &message);
    QString allocateRequestId();
    bool writeRequest(const QString &id, const QString &method, const QJsonObject &params);
    void failAttach(const QString &reason);
    void closeMalformedControl(const QString &reason);

    QLocalSocket m_control;
    QByteArray m_controlBuffer;
    QString m_profile;
    enum class State { Idle, Connecting, AwaitingHello, Ready };
    State m_state = State::Idle;
    QString m_helloId;
    QTimer m_attachTimeout;
    bool m_processingControl = false;
    quint64 m_nextId = 1;

    // Same idea as the media counters: coalesce the high-frequency input
    // stream into one line per second.
    quint64 m_inputEvents = 0;
    quint64 m_inputEventsWindow = 0;
    qint64 m_lastInputStatsUs = 0;
    qint64 m_connectStartedUs = 0;

    QThread m_mediaThread;
    MediaReaderWorker *m_mediaWorker = nullptr;
    std::unique_ptr<AudioOutput> m_audio;
};
