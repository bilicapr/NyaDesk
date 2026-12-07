#include "netclient.h"

#include <QDir>
#include <QJsonDocument>
#include <QJsonValue>
#include <QtEndian>

namespace {
constexpr quint32 kMaxFrame = 16u * 1024u * 1024u;
}

NetClient::NetClient(QObject *parent) : QObject(parent) {
    connect(&m_control, &QLocalSocket::readyRead, this,
            &NetClient::onControlReadyRead);
    connect(&m_media, &QLocalSocket::readyRead, this,
            &NetClient::onMediaReadyRead);
    connect(&m_control, &QLocalSocket::disconnected, this,
            &NetClient::onControlDisconnected);
    connect(&m_control, &QLocalSocket::errorOccurred, this,
            [this](QLocalSocket::LocalSocketError error) {
                // "Server not found" while probing at startup is expected and
                // already reported by connectToDaemon when all retries fail.
                if (m_connecting && error == QLocalSocket::ServerNotFoundError)
                    return;
                emit errorOccurred(m_control.errorString());
            });
    connect(&m_media, &QLocalSocket::errorOccurred, this,
            [this](QLocalSocket::LocalSocketError) {
                // Media may be down while control still works; report only.
                emit errorOccurred(QStringLiteral("media: ") + m_media.errorString());
            });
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

bool NetClient::connectToDaemon(const QString &profile, int timeoutMs) {
    m_profile = profile;
    m_connecting = true;
    m_control.abort();
    m_media.abort();
    m_controlBuffer.clear();
    m_mediaBuffer.clear();
    m_control.connectToServer(controlServerName(profile));
    if (!m_control.waitForConnected(timeoutMs)) {
        m_connecting = false;
        // Callers decide whether this is fatal (the UI starts the daemon and
        // retries), so only the raw socket error is reported by the error slot.
        return false;
    }

    m_media.connectToServer(mediaServerName(profile));
    if (m_media.waitForConnected(3000)) {
        sendRpcOn(&m_media, QStringLiteral("media.hello"),
                  QJsonObject{{QStringLiteral("role"), QStringLiteral("ui")}});
    } else {
        emit errorOccurred(QStringLiteral("media connection failed: ") +
                           m_media.errorString());
    }

    sendRpc(QStringLiteral("hello"),
            QJsonObject{{QStringLiteral("role"), QStringLiteral("ui")},
                        {QStringLiteral("profile"), profile},
                        {QStringLiteral("proto"), 1}});
    m_connecting = false;
    emit daemonConnected();
    return true;
}

void NetClient::shutdown() {
    QObject::disconnect(&m_control, nullptr, this, nullptr);
    QObject::disconnect(&m_media, nullptr, this, nullptr);
    m_control.abort();
    m_media.abort();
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
    sendFrame(&m_control, 3, QJsonDocument(payload).toJson(QJsonDocument::Compact));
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
    return sendRpcOn(&m_control, method, params);
}

QString NetClient::sendRpcOn(QLocalSocket *socket, const QString &method,
                             const QJsonObject &params) {
    const QString id = QStringLiteral("ui-%1").arg(m_nextId++);
    QJsonObject obj{{QStringLiteral("id"), id},
                    {QStringLiteral("method"), method},
                    {QStringLiteral("params"), params}};
    sendFrame(socket, 1, QJsonDocument(obj).toJson(QJsonDocument::Compact));
    return id;
}

void NetClient::sendFrame(QLocalSocket *socket, quint8 type,
                          const QByteArray &payload) {
    if (socket->state() != QLocalSocket::ConnectedState)
        return;
    const quint32 length = static_cast<quint32>(payload.size() + 1);
    if (length > kMaxFrame)
        return;

    QByteArray frame;
    // [4B length LE][1B type][payload]; length counts the type byte.
    frame.resize(static_cast<int>(length) + 4);
    qToLittleEndian<quint32>(length, frame.data());
    frame[4] = static_cast<char>(type);
    if (!payload.isEmpty())
        memcpy(frame.data() + 5, payload.constData(),
               static_cast<size_t>(payload.size()));
    socket->write(frame);
    socket->flush();
}

void NetClient::processBuffer(QLocalSocket *socket, QByteArray &buffer) {
    int offset = 0;
    const int total = buffer.size();
    while (total - offset >= 4) {
        const quint32 length = qFromLittleEndian<quint32>(buffer.constData() + offset);
        if (length == 0 || length > kMaxFrame) {
            emit errorOccurred(QStringLiteral("invalid IPC frame length"));
            buffer.clear();
            socket->disconnectFromServer();
            return;
        }
        const int frameSize = 4 + static_cast<int>(length);
        if (total - offset < frameSize)
            break;

        const quint8 type = static_cast<quint8>(buffer[offset + 4]);
        const QByteArray payload(buffer.constData() + offset + 5,
                                 static_cast<int>(length) - 1);
        offset += frameSize;

        if (type == 2) {
            emit videoFrame(payload);
        } else if (type == 1) {
            const auto doc = QJsonDocument::fromJson(payload);
            if (!doc.isObject())
                continue;
            const auto obj = doc.object();
            if (obj.contains(QStringLiteral("event"))) {
                emit eventReceived(obj.value(QStringLiteral("event")).toString(),
                                   obj.value(QStringLiteral("data")).toObject());
            } else if (obj.contains(QStringLiteral("id"))) {
                emit response(obj.value(QStringLiteral("id")).toString(),
                              obj.value(QStringLiteral("ok")).toBool(),
                              obj.value(QStringLiteral("result")).toObject(),
                              obj.value(QStringLiteral("error")).toObject());
            }
        }
    }
    if (offset > 0) {
        if (offset >= total)
            buffer.clear();
        else
            buffer.remove(0, offset);
    }
}

void NetClient::onControlReadyRead() {
    m_controlBuffer.append(m_control.readAll());
    processBuffer(&m_control, m_controlBuffer);
}

void NetClient::onMediaReadyRead() {
    m_mediaBuffer.append(m_media.readAll());
    processBuffer(&m_media, m_mediaBuffer);
}

void NetClient::onControlDisconnected() {
    emit daemonDisconnected();
}
