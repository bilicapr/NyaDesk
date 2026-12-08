#include "netclient.h"

#include <chrono>
#include <cstring>

#include <QDebug>
#include <QDir>
#include <QJsonDocument>
#include <QJsonValue>
#include <QMetaObject>
#include <QtEndian>

namespace {

constexpr quint32 kMaxFrame = 16u * 1024u * 1024u;
constexpr int kVideoHeaderSize = 30;
constexpr qsizetype kMediaBufferReserve = 256 * 1024;
constexpr qsizetype kMediaBufferShrinkThreshold = 4 * 1024 * 1024;

quint64 readLeU64(const char *p) {
    return qFromLittleEndian<quint64>(reinterpret_cast<const uchar *>(p));
}

quint16 readLeU16(const char *p) {
    return qFromLittleEndian<quint16>(reinterpret_cast<const uchar *>(p));
}

qint64 steadyNowUs() {
    return std::chrono::duration_cast<std::chrono::microseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

} // namespace

// ============================================================================
// MediaReaderWorker (lives on m_mediaThread)
// ============================================================================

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

void MediaReaderWorker::dispatchVideo(const char *payload, qsizetype size) {
    if (size <= kVideoHeaderSize)
        return;
    const quint64 sessionId = readLeU64(payload);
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
    pkt.seq = readLeU64(payload + 8);
    pkt.flags = static_cast<quint8>(payload[16]);
    pkt.screen = static_cast<quint8>(payload[17]);
    pkt.width = readLeU16(payload + 18);
    pkt.height = readLeU16(payload + 20);
    pkt.ptsUs = readLeU64(payload + 22);
    pkt.nalOffset = kVideoHeaderSize;
    pkt.nalLength = int(size - kVideoHeaderSize);
    pkt.rxSteadyUs = steadyNowUs();
    sink(std::move(pkt));
}

void MediaReaderWorker::startConnection(const QString &serverName) {
    m_serverName = serverName;
    m_active = true;
    m_backoffMs = 200;
    m_connectStartedUs = steadyNowUs();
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
    m_buffer.reserve(kMediaBufferReserve);
    m_socket->connectToServer(m_serverName);
}

void MediaReaderWorker::stopConnection() {
    m_active = false;
    if (m_socket && m_socket->state() == QLocalSocket::ConnectedState) {
        qInfo().noquote() << QStringLiteral("[net-media] stop server=%1 rx_frames=%2 rx_bytes=%3")
                                 .arg(m_serverName)
                                 .arg(m_rxFrames)
                                 .arg(m_rxBytes);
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
    m_backoffMs = 200;
    if (m_reconnectTimer)
        m_reconnectTimer->stop();
    const qint64 elapsedMs = (steadyNowUs() - m_connectStartedUs) / 1000;
    qInfo().noquote() << QStringLiteral("[net-media] connected server=%1 connect_ms=%2")
                             .arg(m_serverName)
                             .arg(elapsedMs);
    sendMediaHello();
}

void MediaReaderWorker::sendMediaHello() {
    if (!m_socket || m_socket->state() != QLocalSocket::ConnectedState)
        return;
    QJsonObject obj{{QStringLiteral("id"), QStringLiteral("ui-media-hello")},
                    {QStringLiteral("method"), QStringLiteral("media.hello")},
                    {QStringLiteral("params"),
                     QJsonObject{{QStringLiteral("role"), QStringLiteral("ui")}}}};
    const QByteArray payload = QJsonDocument(obj).toJson(QJsonDocument::Compact);
    const quint32 length = static_cast<quint32>(payload.size() + 1);
    QByteArray frame(static_cast<qsizetype>(length) + 4, Qt::Uninitialized);
    qToLittleEndian<quint32>(length, frame.data());
    frame[4] = static_cast<char>(1);
    std::memcpy(frame.data() + 5, payload.constData(), static_cast<size_t>(payload.size()));
    m_socket->write(frame);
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
    while (total - offset >= 4) {
        const quint32 length = qFromLittleEndian<quint32>(
            reinterpret_cast<const uchar *>(m_buffer.constData() + offset));
        if (length == 0 || length > kMaxFrame) {
            emit mediaError(QStringLiteral("media: invalid IPC frame length"));
            m_buffer.clear();
            if (m_socket)
                m_socket->disconnectFromServer();
            return;
        }
        const qsizetype frameSize = 4 + static_cast<qsizetype>(length);
        if (total - offset < frameSize)
            break;

        const quint8 type = static_cast<quint8>(m_buffer[offset + 4]);
        const qsizetype payloadLen = static_cast<qsizetype>(length) - 1;
        const char *payloadPtr = m_buffer.constData() + offset + 5;
        offset += frameSize;

        if (type == 2) {
            m_rxFrames++;
            m_rxBytes += quint64(payloadLen);
            m_rxFramesWindow++;
            m_rxBytesWindow += quint64(payloadLen);
            dispatchVideo(payloadPtr, payloadLen);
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
    const qint64 nowUs = steadyNowUs();
    if (m_lastStatsUs == 0)
        m_lastStatsUs = nowUs;
    const qint64 windowUs = nowUs - m_lastStatsUs;
    if (windowUs >= 1'000'000) {
        const double secs = double(windowUs) / 1'000'000.0;
        qInfo().noquote() << QStringLiteral(
                                 "[net-media] rx fps=%1 kbps=%2 total_frames=%3 total_bytes=%4 "
                                 "pending=%5")
                                 .arg(double(m_rxFramesWindow) / secs, 0, 'f', 1)
                                 .arg(double(m_rxBytesWindow) * 8.0 / secs / 1000.0, 0, 'f', 1)
                                 .arg(m_rxFrames)
                                 .arg(m_rxBytes)
                                 .arg(m_buffer.size());
        m_rxFramesWindow = 0;
        m_rxBytesWindow = 0;
        m_lastStatsUs = nowUs;
    }
}

void MediaReaderWorker::onDisconnected() {
    m_buffer.resize(0);
    if (!m_active)
        return;
    qWarning().noquote() << QStringLiteral("[net-media] disconnected server=%1 backoff_ms=%2")
                                .arg(m_serverName)
                                .arg(m_backoffMs);
    emit mediaError(QStringLiteral("media pipe disconnected; scheduling reconnect"));
    if (m_reconnectTimer && !m_reconnectTimer->isActive()) {
        m_reconnectTimer->start(m_backoffMs);
        m_backoffMs = qMin(m_backoffMs * 2, 2000);
    }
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
    if (m_reconnectTimer && !m_reconnectTimer->isActive()) {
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
    m_connectStartedUs = steadyNowUs();
    m_socket->abort();
    m_socket->connectToServer(m_serverName);
}

// ============================================================================
// NetClient
// ============================================================================

NetClient::NetClient(QObject *parent) : QObject(parent) {
    connect(&m_control, &QLocalSocket::connected, this, &NetClient::onControlConnected);
    connect(&m_control, &QLocalSocket::readyRead, this, &NetClient::onControlReadyRead);
    connect(&m_control, &QLocalSocket::disconnected, this, &NetClient::onControlDisconnected);
    connect(&m_control, &QLocalSocket::errorOccurred, this,
            [this](QLocalSocket::LocalSocketError error) {
                if (m_connecting && error == QLocalSocket::ServerNotFoundError) {
                    if (m_asyncConnecting) {
                        m_connecting = false;
                        m_asyncConnecting = false;
                        emit connectFailed(m_control.errorString());
                    }
                    return;
                }
                if (m_asyncConnecting) {
                    m_connecting = false;
                    m_asyncConnecting = false;
                    emit connectFailed(m_control.errorString());
                    return;
                }
                qWarning().noquote() << QStringLiteral("[net-ipc] control socket error=%1 detail=%2")
                                            .arg(int(error))
                                            .arg(m_control.errorString());
                emit errorOccurred(m_control.errorString());
            });

    m_mediaWorker = new MediaReaderWorker();
    m_mediaWorker->moveToThread(&m_mediaThread);
    connect(&m_mediaThread, &QThread::finished, m_mediaWorker, &QObject::deleteLater);
    connect(m_mediaWorker, &MediaReaderWorker::mediaError, this, &NetClient::errorOccurred,
            Qt::QueuedConnection);
    m_mediaThread.setObjectName(QStringLiteral("NyaDeskMediaIO"));
    m_mediaThread.start(QThread::HighPriority);
}

NetClient::~NetClient() {
    shutdown();
    if (m_mediaThread.isRunning()) {
        m_mediaThread.quit();
        m_mediaThread.wait(2000);
    }
}

QString NetClient::controlServerName(const QString &profile) {
#ifdef Q_OS_WIN
    return QStringLiteral("nyadesk-net-") + profile;
#else
    QString dir = qEnvironmentVariable("XDG_RUNTIME_DIR");
    if (dir.isEmpty()) dir = QDir::tempPath();
    return dir + QStringLiteral("/nyadesk/") + profile + QStringLiteral("/net.sock");
#endif
}

QString NetClient::mediaServerName(const QString &profile) {
#ifdef Q_OS_WIN
    return QStringLiteral("nyadesk-net-") + profile + QStringLiteral("-media");
#else
    QString dir = qEnvironmentVariable("XDG_RUNTIME_DIR");
    if (dir.isEmpty()) dir = QDir::tempPath();
    return dir + QStringLiteral("/nyadesk/") + profile +
           QStringLiteral("/net-media.sock");
#endif
}

void NetClient::setVideoPacketSink(quint64 sessionId, MediaReaderWorker::VideoSink sink) {
    if (m_mediaWorker)
        m_mediaWorker->setVideoSink(sessionId, std::move(sink));
}

void NetClient::connectToDaemonAsync(const QString &profile) {
    m_profile = profile;
    m_connecting = true;
    m_asyncConnecting = true;
    m_connectStartedUs = steadyNowUs();
    qInfo().noquote() << QStringLiteral("[net-ipc] connect control=%1 profile=%2 async=1")
                             .arg(controlServerName(profile), profile);
    m_control.abort();
    m_controlBuffer.clear();
    if (m_mediaWorker) {
        QMetaObject::invokeMethod(m_mediaWorker, &MediaReaderWorker::stopConnection,
                                  Qt::QueuedConnection);
    }
    m_control.connectToServer(controlServerName(profile));
}

bool NetClient::connectToDaemon(const QString &profile, int timeoutMs) {
    m_profile = profile;
    m_connecting = true;
    m_asyncConnecting = false;
    m_connectStartedUs = steadyNowUs();
    qInfo().noquote() << QStringLiteral("[net-ipc] connect control=%1 profile=%2 timeout_ms=%3")
                             .arg(controlServerName(profile), profile)
                             .arg(timeoutMs);
    m_control.abort();
    m_controlBuffer.clear();
    if (m_mediaWorker) {
        QMetaObject::invokeMethod(m_mediaWorker, &MediaReaderWorker::stopConnection,
                                  Qt::QueuedConnection);
    }
    m_control.connectToServer(controlServerName(profile));
    if (!m_control.waitForConnected(timeoutMs)) {
        m_connecting = false;
        qWarning().noquote() << QStringLiteral("[net-ipc] control connect failed after %1ms: %2")
                                    .arg((steadyNowUs() - m_connectStartedUs) / 1000)
                                    .arg(m_control.errorString());
        return false;
    }
    // Control connected; onControlConnected() performs handshake + async media start.
    if (m_connecting)
        finishControlHandshake();
    return true;
}

void NetClient::onControlConnected() {
    if (m_connectStartedUs != 0) {
        qInfo().noquote() << QStringLiteral("[net-ipc] control connected profile=%1 connect_ms=%2")
                                 .arg(m_profile)
                                 .arg((steadyNowUs() - m_connectStartedUs) / 1000);
    }
    if (m_connecting || m_asyncConnecting)
        finishControlHandshake();
}

void NetClient::finishControlHandshake() {
    m_connecting = false;
    m_asyncConnecting = false;

    if (m_mediaWorker) {
        const QString mediaName = mediaServerName(m_profile);
        qInfo().noquote() << QStringLiteral("[net-ipc] start media pipe=%1").arg(mediaName);
        QMetaObject::invokeMethod(
            m_mediaWorker,
            [w = m_mediaWorker, mediaName] { w->startConnection(mediaName); },
            Qt::QueuedConnection);
    }

    sendRpc(QStringLiteral("hello"),
            QJsonObject{{QStringLiteral("role"), QStringLiteral("ui")},
                        {QStringLiteral("profile"), m_profile},
                        {QStringLiteral("proto"), 1}});
    emit daemonConnected();
}

void NetClient::shutdown() {
    QObject::disconnect(&m_control, nullptr, this, nullptr);
    m_control.abort();
    if (m_mediaWorker) {
        m_mediaWorker->clearVideoSinks();
        if (m_mediaThread.isRunning()) {
            QMetaObject::invokeMethod(m_mediaWorker, &MediaReaderWorker::stopConnection,
                                      Qt::BlockingQueuedConnection);
        }
    }
}

bool NetClient::isConnected() const {
    return m_control.state() == QLocalSocket::ConnectedState;
}

void NetClient::requestDeviceInfo() {
    sendRpc(QStringLiteral("device.info"), {});
}

void NetClient::createPairing() {
    sendRpc(QStringLiteral("pairing.create"), {});
}

void NetClient::joinPairing(const QString &code, const QString &password) {
    QJsonObject params{{QStringLiteral("code"), code}};
    if (!password.isEmpty())
        params.insert(QStringLiteral("password"), password);
    sendRpc(QStringLiteral("pairing.join"), params);
}

QString NetClient::connectSession(const QString &deviceId, const QString &password,
                                  const QString &mode, const QString &pairingCode) {
    QJsonObject params{{QStringLiteral("device_id"), deviceId},
                       {QStringLiteral("mode"), mode}};
    if (!password.isEmpty())
        params.insert(QStringLiteral("password"), password);
    if (!pairingCode.isEmpty())
        params.insert(QStringLiteral("pairing_code"), pairingCode);
    return sendRpc(QStringLiteral("session.connect"), params);
}

void NetClient::acceptSession(const QString &sessionId, bool view, bool control) {
    sendRpc(QStringLiteral("session.accept"),
            QJsonObject{{QStringLiteral("session_id"), sessionId},
                        {QStringLiteral("allow"),
                         QJsonObject{{QStringLiteral("view"), view},
                                     {QStringLiteral("control"), control}}}});
}

void NetClient::rejectSession(const QString &sessionId, const QString &reason) {
    sendRpc(QStringLiteral("session.reject"),
            QJsonObject{{QStringLiteral("session_id"), sessionId},
                        {QStringLiteral("reason"), reason}});
}

void NetClient::closeSession(const QString &sessionId) {
    sendRpc(QStringLiteral("session.close"),
            QJsonObject{{QStringLiteral("session_id"), sessionId}});
}

void NetClient::updateSettings(const QJsonObject &settings) {
    sendRpc(QStringLiteral("settings.update"), settings);
}

void NetClient::sendInput(const QString &sessionId, const QJsonObject &event) {
    QJsonObject payload{{QStringLiteral("session_id"), sessionId},
                        {QStringLiteral("event"), event}};
    // Never force synchronous pipe flush() on high-frequency input packets.
    sendFrame(&m_control, 3, QJsonDocument(payload).toJson(QJsonDocument::Compact), false);

    m_inputEvents++;
    m_inputEventsWindow++;
    const qint64 nowUs = steadyNowUs();
    if (m_lastInputStatsUs == 0)
        m_lastInputStatsUs = nowUs;
    const qint64 windowUs = nowUs - m_lastInputStatsUs;
    if (windowUs >= 1'000'000) {
        qInfo().noquote() << QStringLiteral("[net-ipc] input rate=%1/s total=%2 session=%3")
                                 .arg(double(m_inputEventsWindow) * 1'000'000.0 / double(windowUs),
                                      0, 'f', 1)
                                 .arg(m_inputEvents)
                                 .arg(sessionId);
        m_inputEventsWindow = 0;
        m_lastInputStatsUs = nowUs;
    }
}

void NetClient::sendSessionControl(const QString &sessionId, const QJsonObject &params) {
    QJsonObject full = params;
    full.insert(QStringLiteral("session_id"), sessionId);
    sendRpc(QStringLiteral("session.control"), full);
}

QString NetClient::sendRequest(const QString &method, const QJsonObject &params) {
    return sendRpc(method, params);
}

QString NetClient::sendRpc(const QString &method, const QJsonObject &params) {
    const QString id = QStringLiteral("ui-%1").arg(m_nextId++);
    QJsonObject obj{{QStringLiteral("id"), id},
                    {QStringLiteral("method"), method},
                    {QStringLiteral("params"), params}};
    const QByteArray payload = QJsonDocument(obj).toJson(QJsonDocument::Compact);
    // Only the parameter names are logged: session.connect carries a password.
    qInfo().noquote() << QStringLiteral("[net-ipc] -> rpc method=%1 id=%2 bytes=%3 params=[%4]")
                             .arg(method, id)
                             .arg(payload.size())
                             .arg(params.keys().join(QLatin1Char(',')));
    sendFrame(&m_control, 1, payload, false);
    return id;
}

void NetClient::sendFrame(QLocalSocket *socket, quint8 type,
                          const QByteArray &payload, bool flushNow) {
    if (!socket || socket->state() != QLocalSocket::ConnectedState)
        return;
    const quint32 length = static_cast<quint32>(payload.size() + 1);
    if (length > kMaxFrame)
        return;

    QByteArray frame(static_cast<qsizetype>(length) + 4, Qt::Uninitialized);
    // [4B length LE][1B type][payload]; length counts the type byte.
    qToLittleEndian<quint32>(length, frame.data());
    frame[4] = static_cast<char>(type);
    if (!payload.isEmpty())
        std::memcpy(frame.data() + 5, payload.constData(),
                    static_cast<size_t>(payload.size()));
    socket->write(frame);
    if (flushNow)
        socket->flush();
}

void NetClient::processBuffer(QLocalSocket *socket, QByteArray &buffer) {
    qsizetype offset = 0;
    const qsizetype total = buffer.size();
    while (total - offset >= 4) {
        const quint32 length = qFromLittleEndian<quint32>(
            reinterpret_cast<const uchar *>(buffer.constData() + offset));
        if (length == 0 || length > kMaxFrame) {
            qWarning().noquote() << QStringLiteral("[net-ipc] invalid frame length=%1 buffered=%2")
                                        .arg(length)
                                        .arg(buffer.size());
            emit errorOccurred(QStringLiteral("invalid IPC frame length"));
            buffer.clear();
            socket->disconnectFromServer();
            return;
        }
        const qsizetype frameSize = 4 + static_cast<qsizetype>(length);
        if (total - offset < frameSize)
            break;

        const quint8 type = static_cast<quint8>(buffer[offset + 4]);
        const QByteArray payload(buffer.constData() + offset + 5,
                                 static_cast<qsizetype>(length) - 1);
        offset += frameSize;

        if (type == 2) {
            // Older daemons may send media over the control pipe. Apply the same routing.
            m_mediaWorker->dispatchVideo(payload.constData(), payload.size());
        } else if (type == 1) {
            const auto doc = QJsonDocument::fromJson(payload);
            if (!doc.isObject())
                continue;
            const auto obj = doc.object();
            if (obj.contains(QStringLiteral("event"))) {
                const QString name = obj.value(QStringLiteral("event")).toString();
                qInfo().noquote() << QStringLiteral("[net-ipc] <- event name=%1 bytes=%2")
                                         .arg(name)
                                         .arg(payload.size());
                emit eventReceived(name,
                                   obj.value(QStringLiteral("data")).toObject());
            } else if (obj.contains(QStringLiteral("id"))) {
                const QString id = obj.value(QStringLiteral("id")).toString();
                const bool ok = obj.value(QStringLiteral("ok")).toBool();
                const QJsonObject error = obj.value(QStringLiteral("error")).toObject();
                qInfo().noquote() << QStringLiteral("[net-ipc] <- response id=%1 ok=%2 bytes=%3 "
                                                    "error_code=%4 error_message=%5")
                                         .arg(id)
                                         .arg(ok)
                                         .arg(payload.size())
                                         .arg(error.value(QStringLiteral("code")).toString())
                                         .arg(error.value(QStringLiteral("message")).toString());
                emit response(id, ok, obj.value(QStringLiteral("result")).toObject(), error);
            }
        }
    }
    if (offset > 0) {
        if (offset >= total) {
            buffer.resize(0);
        } else {
            const qsizetype remaining = total - offset;
            std::memmove(buffer.data(), buffer.constData() + offset,
                         static_cast<size_t>(remaining));
            buffer.resize(remaining);
        }
    }
}

void NetClient::onControlReadyRead() {
    m_controlBuffer.append(m_control.readAll());
    processBuffer(&m_control, m_controlBuffer);
}

void NetClient::onControlDisconnected() {
    qWarning().noquote() << QStringLiteral("[net-ipc] control disconnected profile=%1 "
                                           "input_total=%2 rpc_total=%3")
                                .arg(m_profile)
                                .arg(m_inputEvents)
                                .arg(m_nextId > 0 ? m_nextId - 1 : 0);
    if (m_mediaWorker) {
        QMetaObject::invokeMethod(m_mediaWorker, &MediaReaderWorker::stopConnection,
                                  Qt::QueuedConnection);
    }
    emit daemonDisconnected();
}
