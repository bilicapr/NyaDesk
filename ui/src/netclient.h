#pragma once

#include <atomic>
#include <functional>
#include <mutex>

#include <QByteArray>
#include <QJsonObject>
#include <QHash>
#include <QLocalSocket>
#include <QObject>
#include <QString>
#include <QThread>
#include <QTimer>

// Zero-extra-copy parsed video frame packet produced on the dedicated Media IO
// thread. `buffer` owns the raw IPC payload and the Annex-B/OBU bitstream
// begins at `buffer.constData() + nalOffset` (length `nalLength`).
struct VideoPacket {
    QByteArray buffer;
    int nalOffset = 0;
    int nalLength = 0;
    quint64 sessionId = 0;
    quint64 seq = 0;
    quint64 ptsUs = 0;
    quint16 width = 0;
    quint16 height = 0;
    quint8 flags = 0;
    quint8 screen = 0;
    qint64 rxSteadyUs = 0;

    bool keyframe() const { return (flags & 0x01u) != 0; }
    bool hasConfig() const { return (flags & 0x02u) != 0; }
    uint32_t codecId() const { return uint32_t((flags & 0x18u) >> 3u); }
    uint32_t colorFlags() const { return uint32_t(flags & 0x60u); }
    const uint8_t *nalData() const {
        return reinterpret_cast<const uint8_t *>(buffer.constData() + nalOffset);
    }
};

class MediaReaderWorker : public QObject {
    Q_OBJECT

public:
    using VideoSink = std::function<void(VideoPacket &&)>;

    explicit MediaReaderWorker(QObject *parent = nullptr);
    ~MediaReaderWorker() override;

    void setVideoSink(quint64 sessionId, VideoSink sink);
    void clearVideoSinks();
    void dispatchVideo(const char *payload, qsizetype size);

public slots:
    void startConnection(const QString &serverName);
    void stopConnection();

signals:
    void mediaError(const QString &message);

private slots:
    void onConnected();
    void onReadyRead();
    void onDisconnected();
    void onErrorOccurred(QLocalSocket::LocalSocketError error);
    void attemptReconnect();

private:
    void processMediaBuffer();
    void sendMediaHello();

    QLocalSocket *m_socket = nullptr;
    QTimer *m_reconnectTimer = nullptr;
    QString m_serverName;
    QByteArray m_buffer;
    int m_backoffMs = 200;
    bool m_active = false;

    // Aggregated traffic counters: one log line per second instead of one per
    // frame, so a long session stays readable.
    quint64 m_rxFrames = 0;
    quint64 m_rxBytes = 0;
    quint64 m_rxFramesWindow = 0;
    quint64 m_rxBytesWindow = 0;
    qint64 m_lastStatsUs = 0;
    qint64 m_connectStartedUs = 0;

    std::mutex m_sinkMutex;
    QHash<quint64, VideoSink> m_videoSinks;
};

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

    // Synchronous convenience helper for control attach (media stays async).
    bool connectToDaemon(const QString &profile = QStringLiteral("default"),
                         int timeoutMs = 3000);

    bool isConnected() const;
    // Detach the sockets so no signal reaches a half-destroyed receiver.
    void shutdown();
    QString profile() const { return m_profile; }

    // Registers a thread-safe direct sink called from the Media IO thread
    // (zero GUI-thread hops for incoming video frames).
    void setVideoPacketSink(quint64 sessionId, MediaReaderWorker::VideoSink sink);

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
    static void sendFrame(QLocalSocket *socket, quint8 type,
                          const QByteArray &payload, bool flushNow);
    void processBuffer(QLocalSocket *socket, QByteArray &buffer);
    void finishControlHandshake();

    static QString controlServerName(const QString &profile);
    static QString mediaServerName(const QString &profile);

    QLocalSocket m_control;
    QByteArray m_controlBuffer;
    QString m_profile;
    bool m_connecting = false;
    bool m_asyncConnecting = false;
    quint64 m_nextId = 1;

    // Same idea as the media counters: coalesce the high-frequency input
    // stream into one line per second.
    quint64 m_inputEvents = 0;
    quint64 m_inputEventsWindow = 0;
    qint64 m_lastInputStatsUs = 0;
    qint64 m_connectStartedUs = 0;

    QThread m_mediaThread;
    MediaReaderWorker *m_mediaWorker = nullptr;
};
