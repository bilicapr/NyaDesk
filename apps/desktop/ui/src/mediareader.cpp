#include "mediareader.h"
#include "audiooutput.h"
#include "ipcwire.h"
#include "localipc.h"

#include <cstring>

#include <QDebug>
#include <QJsonDocument>
#include <QJsonObject>
#include <QtEndian>

namespace {
constexpr int kVideoHeaderSize = 30;
// Media audio payload: u64 session prefix, then the QUIC audio frame header
// (u32 frame length + u64 seq + u32 sample rate + u16 channels + u8 format +
// u8 reserved) followed by s16le PCM.
constexpr qsizetype kAudioSessionPrefix = 8;
constexpr qsizetype kAudioHeaderSize = 16;
constexpr quint32 kAudioSampleRate = 16000;
constexpr qsizetype kMediaBufferReserve = 256 * 1024;
constexpr qsizetype kMediaBufferShrinkThreshold = 4 * 1024 * 1024;
constexpr auto kMediaHelloId = "ui-media-hello";
} // namespace

MediaReaderWorker::MediaReaderWorker(QObject *parent) : QObject(parent) {}

MediaReaderWorker::~MediaReaderWorker() {
    stopConnection();
}

void MediaReaderWorker::setVideoSink(quint64 sessionId, VideoSink sink) {
    if (sessionId == 0)
        return;
    std::lock_guard<std::mutex> lock(m_sinkMutex);
    if (sink)
        m_videoSinks.insert(sessionId, std::move(sink));
    else
        m_videoSinks.remove(sessionId);
}

void MediaReaderWorker::clearVideoSinks() {
    std::lock_guard<std::mutex> lock(m_sinkMutex);
    m_videoSinks.clear();
}

void MediaReaderWorker::setAudioOutput(AudioOutput *output) {
    m_audioOutput.store(output, std::memory_order_release);
}

void MediaReaderWorker::setAudioSession(quint64 sessionId) {
    m_audioSessionId.store(sessionId, std::memory_order_release);
}

void MediaReaderWorker::dispatchVideo(const char *payload, qsizetype size) {
    if (size <= kVideoHeaderSize)
        return;
    const quint64 sessionId = qFromLittleEndian<quint64>(payload);
    VideoSink sink;
    {
        std::lock_guard<std::mutex> lock(m_sinkMutex);
        sink = m_videoSinks.value(sessionId);
    }
    if (!sink)
        return;

    // One allocation for a packet with a live subscriber. Unknown sessions are dropped.
    VideoPacket pkt;
    pkt.buffer = QByteArray(payload, size);
    pkt.sessionId = sessionId;
    pkt.seq = qFromLittleEndian<quint64>(payload + 8);
    pkt.flags = static_cast<quint8>(payload[16]);
    pkt.screen = static_cast<quint8>(payload[17]);
    pkt.width = qFromLittleEndian<quint16>(payload + 18);
    pkt.height = qFromLittleEndian<quint16>(payload + 20);
    pkt.ptsUs = qFromLittleEndian<quint64>(payload + 22);
    pkt.nalOffset = kVideoHeaderSize;
    pkt.nalLength = int(size - kVideoHeaderSize);
    pkt.rxSteadyUs = IpcWire::steadyNowUs();
    sink(std::move(pkt));
}

void MediaReaderWorker::dispatchAudio(const char *payload, qsizetype size) {
    // u64 session + u32 frame length + 16-byte header + at least one sample.
    if (size < kAudioSessionPrefix + 4 + kAudioHeaderSize + 2)
        return;
    const quint64 sessionId = qFromLittleEndian<quint64>(payload);
    if (sessionId == 0)
        return;
    if (m_audioSessionId.load(std::memory_order_acquire) != sessionId)
        return;
    AudioOutput *output = m_audioOutput.load(std::memory_order_acquire);
    if (!output)
        return;

    const qsizetype frameLen = qsizetype(qFromLittleEndian<quint32>(payload + kAudioSessionPrefix));
    // frameLen covers the 16-byte audio header plus PCM and must fit exactly
    // in the payload after the 8-byte session prefix and the length field.
    if (frameLen < kAudioHeaderSize + 2 || frameLen > size - kAudioSessionPrefix - 4)
        return;
    const char *header = payload + kAudioSessionPrefix + 4;
    const quint32 sampleRate = qFromLittleEndian<quint32>(header + 8);
    const quint16 channels = qFromLittleEndian<quint16>(header + 12);
    const quint8 format = static_cast<quint8>(header[14]);
    // Fixed first-release format; mismatches are dropped instead of resampled.
    if (sampleRate != kAudioSampleRate || channels != 1 || format != 0)
        return;

    AudioFrame frame;
    frame.pcm = header + kAudioHeaderSize;
    frame.pcmBytes = int(frameLen - kAudioHeaderSize);
    frame.sampleRate = int(sampleRate);
    frame.channels = int(channels);
    frame.format = int(format);
    output->enqueue(sessionId, frame);
}

void MediaReaderWorker::startConnection(const QString &serverName) {
    m_serverName = serverName;
    m_active = true;
    m_ready = false;
    m_backoffMs = 200;
    m_connectStartedUs = IpcWire::steadyNowUs();
    m_lastStatsUs = m_connectStartedUs;
    qInfo().noquote() << QStringLiteral("[net-media] connect server=%1").arg(serverName);

    if (!m_socket) {
        m_socket = new QLocalSocket(this);
        m_socket->setReadBufferSize(4 * 1024 * 1024);
        connect(m_socket, &QLocalSocket::connected, this, &MediaReaderWorker::onConnected);
        connect(m_socket, &QLocalSocket::readyRead, this, &MediaReaderWorker::onReadyRead);
        connect(m_socket, &QLocalSocket::disconnected, this, &MediaReaderWorker::onDisconnected);
        connect(m_socket, &QLocalSocket::errorOccurred, this, &MediaReaderWorker::onErrorOccurred);
    }
    if (!m_reconnectTimer) {
        m_reconnectTimer = new QTimer(this);
        m_reconnectTimer->setSingleShot(true);
        connect(m_reconnectTimer, &QTimer::timeout, this, &MediaReaderWorker::attemptReconnect);
    }

    m_reconnectTimer->stop();
    m_socket->abort();
    m_buffer.clear();
    if (!m_helloTimer) {
        m_helloTimer = new QTimer(this);
        m_helloTimer->setSingleShot(true);
        connect(m_helloTimer, &QTimer::timeout, this, [this] {
            failMediaHandshake(QStringLiteral("media: hello timed out"));
        });
    }
    m_buffer.reserve(kMediaBufferReserve);
    connectSocket();
}

void MediaReaderWorker::stopConnection() {
    m_active = false;
    m_ready = false;
    if (m_helloTimer)
        m_helloTimer->stop();
    if (m_socket && m_socket->state() == QLocalSocket::ConnectedState) {
        qInfo().noquote() << QStringLiteral(
                                 "[net-media] stop server=%1 rx_frames=%2 rx_bytes=%3 "
                                 "audio_frames=%4 audio_bytes=%5")
                                 .arg(m_serverName)
                                 .arg(m_rxFrames)
                                 .arg(m_rxBytes)
                                 .arg(m_audioFrames)
                                 .arg(m_audioBytes);
    }
    if (m_reconnectTimer)
        m_reconnectTimer->stop();
    if (m_socket) {
        m_socket->disconnect(this);
        m_socket->abort();
        delete m_socket;
        m_socket = nullptr;
    }
    m_buffer.clear();
    m_buffer.squeeze();
}

void MediaReaderWorker::onConnected() {
    m_ready = false;
    if (m_reconnectTimer)
        m_reconnectTimer->stop();
    const qint64 elapsedMs = (IpcWire::steadyNowUs() - m_connectStartedUs) / 1000;
    qInfo().noquote() << QStringLiteral("[net-media] connected server=%1 connect_ms=%2")
                             .arg(m_serverName)
                             .arg(elapsedMs);
    m_helloTimer->start(5000);
    sendMediaHello();
}

void MediaReaderWorker::sendMediaHello() {
    if (!m_socket || m_socket->state() != QLocalSocket::ConnectedState)
        return;
    QJsonObject obj{{QStringLiteral("id"), QLatin1String(kMediaHelloId)},
                    {QStringLiteral("method"), QStringLiteral("media.hello")},
                    {QStringLiteral("params"),
                     QJsonObject{{QStringLiteral("role"), QStringLiteral("ui")}}}};
    const QByteArray payload = QJsonDocument(obj).toJson(QJsonDocument::Compact);
    if (!IpcWire::send(m_socket, IpcWire::Control, payload))
        failMediaHandshake(QStringLiteral("media: could not send hello"));
}

void MediaReaderWorker::onReadyRead() {
    if (!m_socket)
        return;
    const qint64 avail = m_socket->bytesAvailable();
    if (avail <= 0)
        return;
    const qsizetype oldSize = m_buffer.size();
    m_buffer.resize(oldSize + static_cast<qsizetype>(avail));
    const qint64 n = m_socket->read(m_buffer.data() + oldSize, avail);
    if (n <= 0) {
        m_buffer.resize(oldSize);
        return;
    }
    if (n < avail)
        m_buffer.resize(oldSize + static_cast<qsizetype>(n));
    processMediaBuffer();
}

void MediaReaderWorker::processMediaBuffer() {
    qsizetype offset = 0;
    const qsizetype total = m_buffer.size();
    while (total - offset >= IpcWire::headerSize) {
        const quint32 length = qFromLittleEndian<quint32>(
            reinterpret_cast<const uchar *>(m_buffer.constData() + offset));
        const quint8 type = static_cast<quint8>(m_buffer[offset + 4]);
        if (!IpcWire::validFrame(type, length)) {
            failMediaHandshake(QStringLiteral("media: invalid IPC frame length"));
            return;
        }
        const qsizetype frameSize = 4 + static_cast<qsizetype>(length);
        if (total - offset < frameSize)
            break;

        const qsizetype payloadLen = static_cast<qsizetype>(length) - 1;
        const char *payloadPtr = m_buffer.constData() + offset + 5;
        offset += frameSize;

        if (!m_ready) {
            if (type != IpcWire::Control) {
                failMediaHandshake(QStringLiteral("media: expected hello reply"));
                return;
            }
            const auto hello = QJsonDocument::fromJson(QByteArray::fromRawData(payloadPtr, payloadLen)).object();
            if (hello.value(QStringLiteral("id")).toString() != QLatin1String(kMediaHelloId) ||
                !hello.value(QStringLiteral("ok")).toBool()) {
                failMediaHandshake(QStringLiteral("media: hello rejected"));
                return;
            }
            m_helloTimer->stop();
            m_ready = true;
            m_backoffMs = 200;
        } else if (type == IpcWire::Video) {
            m_rxFrames++;
            m_rxBytes += quint64(payloadLen);
            m_rxFramesWindow++;
            m_rxBytesWindow += quint64(payloadLen);
            dispatchVideo(payloadPtr, payloadLen);
        } else if (type == IpcWire::Audio) {
            m_audioFrames++;
            m_audioBytes += quint64(payloadLen);
            m_audioFramesWindow++;
            m_audioBytesWindow += quint64(payloadLen);
            dispatchAudio(payloadPtr, payloadLen);
        }
    }

    if (offset > 0) {
        if (offset >= total) {
            m_buffer.resize(0);
            if (m_buffer.capacity() > kMediaBufferShrinkThreshold) {
                m_buffer.squeeze();
                m_buffer.reserve(kMediaBufferReserve);
            }
        } else {
            const qsizetype remaining = total - offset;
            std::memmove(m_buffer.data(), m_buffer.constData() + offset,
                         static_cast<size_t>(remaining));
            m_buffer.resize(remaining);
        }
    }

    // One line per second keeps a long session readable while still showing
    // whether media is flowing at all.
    const qint64 nowUs = IpcWire::steadyNowUs();
    if (m_lastStatsUs == 0)
        m_lastStatsUs = nowUs;
    const qint64 windowUs = nowUs - m_lastStatsUs;
    if (windowUs >= 1'000'000) {
        const double secs = double(windowUs) / 1'000'000.0;
        qInfo().noquote() << QStringLiteral(
                                 "[net-media] rx fps=%1 kbps=%2 total_frames=%3 total_bytes=%4 "
                                 "pending=%5 audio_fps=%6 audio_kbps=%7 audio_frames=%8")
                                 .arg(double(m_rxFramesWindow) / secs, 0, 'f', 1)
                                 .arg(double(m_rxBytesWindow) * 8.0 / secs / 1000.0, 0, 'f', 1)
                                 .arg(m_rxFrames)
                                 .arg(m_rxBytes)
                                 .arg(m_buffer.size())
                                 .arg(double(m_audioFramesWindow) / secs, 0, 'f', 1)
                                 .arg(double(m_audioBytesWindow) * 8.0 / secs / 1000.0, 0, 'f', 1)
                                 .arg(m_audioFrames);
        m_rxFramesWindow = 0;
        m_rxBytesWindow = 0;
        m_audioFramesWindow = 0;
        m_audioBytesWindow = 0;
        m_lastStatsUs = nowUs;
    }
}

void MediaReaderWorker::failMediaHandshake(const QString &error) {
    emit mediaError(error);
    m_ready = false;
    m_helloTimer->stop();
    m_buffer.clear();
    if (m_socket)
        m_socket->abort();
    scheduleReconnect();
}

void MediaReaderWorker::onDisconnected() {
    m_ready = false;
    if (m_helloTimer)
        m_helloTimer->stop();
    m_buffer.resize(0);
    if (!m_active)
        return;
    qWarning().noquote() << QStringLiteral("[net-media] disconnected server=%1 backoff_ms=%2")
                                .arg(m_serverName)
                                .arg(m_backoffMs);
    emit mediaError(QStringLiteral("media pipe disconnected; scheduling reconnect"));
    scheduleReconnect();
}

void MediaReaderWorker::onErrorOccurred(QLocalSocket::LocalSocketError error) {
    if (!m_active)
        return;
    qWarning().noquote() << QStringLiteral("[net-media] socket error=%1 code=%2 detail=%3")
                                .arg(m_serverName)
                                .arg(int(error))
                                .arg(m_socket ? m_socket->errorString()
                                              : QStringLiteral("no socket"));
    if (error != QLocalSocket::ServerNotFoundError && error != QLocalSocket::PeerClosedError) {
        emit mediaError(QStringLiteral("media: ") +
                        (m_socket ? m_socket->errorString() : QStringLiteral("socket error")));
    }
    scheduleReconnect();
}

void MediaReaderWorker::scheduleReconnect() {
    if (m_active && m_reconnectTimer && !m_reconnectTimer->isActive()) {
        m_reconnectTimer->start(m_backoffMs);
        m_backoffMs = qMin(m_backoffMs * 2, 2000);
    }
}

void MediaReaderWorker::attemptReconnect() {
    if (!m_active || !m_socket || m_serverName.isEmpty())
        return;
    if (m_socket->state() == QLocalSocket::ConnectedState ||
        m_socket->state() == QLocalSocket::ConnectingState) {
        return;
    }
    qInfo().noquote() << QStringLiteral("[net-media] reconnect server=%1 backoff_ms=%2")
                             .arg(m_serverName)
                             .arg(m_backoffMs);
    m_connectStartedUs = IpcWire::steadyNowUs();
    m_socket->abort();
    connectSocket();
}

void MediaReaderWorker::connectSocket() {
    if (!LocalIpc::hasPrivateDirectory(m_serverName)) {
        scheduleReconnect();
        return;
    }
    m_socket->connectToServer(m_serverName);
}
