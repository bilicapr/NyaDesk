#include "netclient.h"
#include "audiooutput.h"
#include "ipcwire.h"
#include "localipc.h"
#include "nyadesk_core.h"

#include <QDebug>
#include <QJsonArray>
#include <QJsonDocument>
#include <QMetaObject>
#include <QScopedValueRollback>
#include <QtEndian>

NetClient::NetClient(QObject *parent) : QObject(parent) {
    connect(&m_control, &QLocalSocket::connected, this, &NetClient::onControlConnected);
    connect(&m_control, &QLocalSocket::readyRead, this, &NetClient::onControlReadyRead);
    connect(&m_control, &QLocalSocket::disconnected, this, &NetClient::onControlDisconnected);
    m_control.setReadBufferSize(4 * 1024 * 1024);
    m_attachTimeout.setSingleShot(true);
    connect(&m_attachTimeout, &QTimer::timeout, this, [this] {
        failAttach(QStringLiteral("IPC connection or hello timed out"));
    });
    connect(&m_control, &QLocalSocket::errorOccurred, this, [this] {
        if (m_state == State::Connecting || m_state == State::AwaitingHello) {
            failAttach(m_control.errorString());
        } else if (m_state == State::Ready) {
            emit errorOccurred(m_control.errorString());
        }
    });

    m_audio = std::make_unique<AudioOutput>();

    m_mediaWorker = new MediaReaderWorker();
    m_mediaWorker->setAudioOutput(m_audio.get());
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

void NetClient::setVideoPacketSink(quint64 sessionId, MediaReaderWorker::VideoSink sink) {
    if (!m_mediaWorker)
        return;
    if (sink) {
        // The single audio output follows the session that owns a registered
        // video sink (normally the one remote view window on screen).
        m_mediaWorker->setAudioSession(sessionId);
        if (m_audio)
            m_audio->setActiveSession(sessionId);
        m_mediaWorker->setVideoSink(sessionId, std::move(sink));
        return;
    }
    // Only detach audio when this session actually owns the output; another
    // window may still be streaming audio on a different session.
    if (m_audio && m_audio->activeSession() == sessionId) {
        m_audio->stop();
        m_mediaWorker->setAudioSession(0);
    }
    m_mediaWorker->setVideoSink(sessionId, nullptr);
}

void NetClient::setAudioMuted(bool muted) {
    if (m_audio)
        m_audio->setMuted(muted);
}

bool NetClient::audioMuted() const {
    return m_audio && m_audio->muted();
}

void NetClient::connectToDaemonAsync(const QString &profile) {
    if (m_state != State::Idle)
        return;
    m_profile = profile;
    m_controlBuffer.clear();
    m_state = State::Connecting;
    m_connectStartedUs = IpcWire::steadyNowUs();
    m_attachTimeout.start(5000);
    const QString path = LocalIpc::endpoint(profile, false);
    if (!LocalIpc::hasPrivateDirectory(path)) {
        failAttach(QStringLiteral("IPC socket directory is missing or not private"));
        return;
    }
    m_control.connectToServer(path);
}

void NetClient::onControlConnected() {
    if (m_state != State::Connecting)
        return;
    qInfo().noquote() << QStringLiteral("[net-ipc] control connected profile=%1 connect_ms=%2")
                             .arg(m_profile)
                             .arg((IpcWire::steadyNowUs() - m_connectStartedUs) / 1000);
    m_state = State::AwaitingHello;
    m_helloId = allocateRequestId();
    if (!writeRequest(m_helloId, QStringLiteral("hello"),
                      QJsonObject{{QStringLiteral("role"), QStringLiteral("ui")},
                                  {QStringLiteral("profile"), m_profile},
                                  {QStringLiteral("proto"), 1}})) {
        failAttach(QStringLiteral("could not send IPC hello"));
    }
}

bool NetClient::finishControlHandshake(const QJsonObject &message) {
    if (message.value(QStringLiteral("id")).toString() != m_helloId ||
        !message.value(QStringLiteral("ok")).isBool()) {
        failAttach(QStringLiteral("invalid IPC hello reply"));
        return false;
    }
    if (!message.value(QStringLiteral("ok")).toBool()) {
        const auto reason = message.value(QStringLiteral("error")).toObject()
                                .value(QStringLiteral("message")).toString();
        failAttach(reason.isEmpty() ? QStringLiteral("IPC hello rejected") : reason);
        return false;
    }
    m_attachTimeout.stop();
    m_helloId.clear();
    m_state = State::Ready;
    if (m_mediaWorker) {
        const QString mediaName = LocalIpc::endpoint(m_profile, true);
        QMetaObject::invokeMethod(m_mediaWorker,
            [w = m_mediaWorker, mediaName] { w->startConnection(mediaName); }, Qt::QueuedConnection);
    }
    emit daemonConnected();
    return m_state == State::Ready;
}

void NetClient::failAttach(const QString &reason) {
    if (m_state != State::Connecting && m_state != State::AwaitingHello)
        return;
    m_state = State::Idle;
    m_attachTimeout.stop();
    m_helloId.clear();
    m_control.abort();
    m_controlBuffer.clear();
    qWarning().noquote() << QStringLiteral("[net-ipc] attach failed: %1").arg(reason);
    emit connectFailed(reason);
}

void NetClient::closeMalformedControl(const QString &reason) {
    if (m_state == State::AwaitingHello) {
        failAttach(reason);
    } else {
        emit errorOccurred(reason);
        m_control.abort();
    }
}

void NetClient::shutdown() {
    m_state = State::Idle;
    m_attachTimeout.stop();
    m_helloId.clear();
    m_controlBuffer.clear();
    QObject::disconnect(&m_control, nullptr, this, nullptr);
    m_control.abort();
    if (m_mediaWorker) {
        m_mediaWorker->clearVideoSinks();
        m_mediaWorker->setAudioSession(0);
        if (m_mediaThread.isRunning()) {
            QMetaObject::invokeMethod(m_mediaWorker, &MediaReaderWorker::stopConnection,
                                      Qt::BlockingQueuedConnection);
        }
    }
    if (m_audio)
        m_audio->stop();
}

bool NetClient::isConnected() const {
    return m_state == State::Ready && m_control.state() == QLocalSocket::ConnectedState;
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
    QJsonArray codecs{QStringLiteral("h264")};
    if (nyadesk_decoder_supports_hevc())
        codecs.append(QStringLiteral("hevc"));
    QJsonObject params{{QStringLiteral("device_id"), deviceId},
                       {QStringLiteral("mode"), mode},
                       {QStringLiteral("video_codecs"), codecs}};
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

void NetClient::stopSharing(const QString &sessionId) {
    sendRpc(QStringLiteral("session.stop_sharing"),
            QJsonObject{{QStringLiteral("session_id"), sessionId}});
}

void NetClient::closeSession(const QString &sessionId) {
    sendRpc(QStringLiteral("session.close"),
            QJsonObject{{QStringLiteral("session_id"), sessionId}});
}

void NetClient::updateSettings(const QJsonObject &settings) {
    sendRpc(QStringLiteral("settings.update"), settings);
}

void NetClient::sendInput(const QString &sessionId, const QJsonObject &event) {
    if (!isConnected())
        return;
    QJsonObject payload{{QStringLiteral("session_id"), sessionId},
                        {QStringLiteral("event"), event}};
    // Never force synchronous pipe flush() on high-frequency input packets.
    IpcWire::send(&m_control, IpcWire::Input, QJsonDocument(payload).toJson(QJsonDocument::Compact));

    m_inputEvents++;
    m_inputEventsWindow++;
    const qint64 nowUs = IpcWire::steadyNowUs();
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

QString NetClient::allocateRequestId() {
    return QStringLiteral("ui-%1").arg(m_nextId++);
}

bool NetClient::writeRequest(const QString &id, const QString &method, const QJsonObject &params) {
    const QJsonObject obj{{QStringLiteral("id"), id},
                          {QStringLiteral("method"), method},
                          {QStringLiteral("params"), params}};
    const QByteArray payload = QJsonDocument(obj).toJson(QJsonDocument::Compact);
    // Do not log values: session.connect may contain a password.
    qInfo().noquote() << QStringLiteral("[net-ipc] -> rpc method=%1 id=%2 bytes=%3 params=[%4]")
                             .arg(method, id)
                             .arg(payload.size())
                             .arg(params.keys().join(QLatin1Char(',')));
    return IpcWire::send(&m_control, IpcWire::Control, payload);
}

QString NetClient::sendRpc(const QString &method, const QJsonObject &params) {
    const QString id = allocateRequestId();
    if (!isConnected() || !writeRequest(id, method, params)) {
        // Defer the failure so business code can register the returned request ID.
        QMetaObject::invokeMethod(this, [this, id] {
            emit response(id, false, {}, QJsonObject{
                {QStringLiteral("code"), QStringLiteral("IPC_WRITE_FAILED")},
                {QStringLiteral("message"), QStringLiteral("IPC request could not be sent")}});
        }, Qt::QueuedConnection);
    }
    return id;
}

void NetClient::processBuffer() {
    if (m_processingControl)
        return;
    QScopedValueRollback guard(m_processingControl, true);
    qsizetype offset = 0;
    while (m_controlBuffer.size() - offset >= IpcWire::headerSize) {
        const char *header = m_controlBuffer.constData() + offset;
        const auto length = qFromLittleEndian<quint32>(header);
        const auto kind = static_cast<quint8>(header[4]);
        if (!IpcWire::validFrame(kind, length)) {
            closeMalformedControl(QStringLiteral("invalid IPC frame length"));
            return;
        }
        const qsizetype size = 4 + qsizetype(length);
        if (m_controlBuffer.size() - offset < size)
            break;
        const char *payload = header + IpcWire::headerSize;
        const auto payloadLength = qsizetype(length) - 1;
        offset += size;

        if (kind == IpcWire::Video && m_state == State::Ready) {
            // Keep compatibility with daemons that sent video on the control pipe.
            m_mediaWorker->dispatchVideo(payload, payloadLength);
            continue;
        }
        if (kind != IpcWire::Control) {
            if (m_state == State::AwaitingHello) {
                failAttach(QStringLiteral("expected IPC hello reply"));
                return;
            }
            continue;
        }
        const auto doc = QJsonDocument::fromJson(QByteArray::fromRawData(payload, payloadLength));
        if (!doc.isObject()) {
            closeMalformedControl(QStringLiteral("invalid IPC control object"));
            return;
        }
        const auto obj = doc.object();
        if (m_state == State::AwaitingHello) {
            if (!finishControlHandshake(obj))
                return;
            continue;
        }
        if (m_state != State::Ready)
            return;
        const auto event = obj.value(QStringLiteral("event"));
        const auto id = obj.value(QStringLiteral("id"));
        if (event.isString() && !event.toString().isEmpty() && id.isUndefined()) {
            const auto data = obj.value(QStringLiteral("data"));
            if (data.isObject())
                emit eventReceived(event.toString(), data.toObject());
        } else if (event.isUndefined() && id.isString() && !id.toString().isEmpty() &&
                   obj.value(QStringLiteral("ok")).isBool()) {
            emit response(id.toString(), obj.value(QStringLiteral("ok")).toBool(),
                          obj.value(QStringLiteral("result")).toObject(),
                          obj.value(QStringLiteral("error")).toObject());
        } else {
            closeMalformedControl(QStringLiteral("invalid IPC control envelope"));
            return;
        }
        // A UI handler may initiate shutdown or spin a nested Qt event loop.
        if (m_state != State::Ready)
            return;
    }
    if (offset > 0)
        m_controlBuffer.remove(0, offset);
}

void NetClient::onControlReadyRead() {
    // A nested event loop can append more bytes during signal delivery. Never
    // recurse into the parser or hold raw frame data across an emitted signal.
    m_controlBuffer.append(m_control.readAll());
    processBuffer();
}

void NetClient::onControlDisconnected() {
    if (m_state == State::Connecting || m_state == State::AwaitingHello) {
        failAttach(QStringLiteral("IPC closed before hello completed"));
        return;
    }
    if (m_state != State::Ready)
        return;
    m_state = State::Idle;
    m_controlBuffer.clear();
    if (m_audio)
        m_audio->stop();
    if (m_mediaWorker) {
        m_mediaWorker->setAudioSession(0);
        QMetaObject::invokeMethod(m_mediaWorker, &MediaReaderWorker::stopConnection,
                                  Qt::QueuedConnection);
    }
    emit daemonDisconnected();
}
