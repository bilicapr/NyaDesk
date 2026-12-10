#pragma once

#include <cstdint>
#include <functional>
#include <mutex>

#include <QByteArray>
#include <QHash>
#include <QLocalSocket>
#include <QObject>
#include <QString>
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
    void failMediaHandshake(const QString &error);
    void scheduleReconnect();
    void connectSocket();

    QLocalSocket *m_socket = nullptr;
    QTimer *m_reconnectTimer = nullptr;
    QTimer *m_helloTimer = nullptr;
    QString m_serverName;
    QByteArray m_buffer;
    int m_backoffMs = 200;
    bool m_active = false;
    bool m_ready = false;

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
