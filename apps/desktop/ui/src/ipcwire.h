#pragma once

#include <chrono>
#include <cstring>

#include <QByteArray>
#include <QLocalSocket>
#include <QtEndian>

// Language-independent local IPC framing shared by the control and media links.
namespace IpcWire {
constexpr quint8 Control = 1;
constexpr quint8 Video = 2;
constexpr quint8 Input = 3;
constexpr quint8 Audio = 5;
constexpr qsizetype headerSize = 5;
constexpr quint32 maxFrame = 16u * 1024u * 1024u;
constexpr quint32 maxControlPayload = 64u * 1024u;
// Media audio payload: u64 session + u32 frame length + 16-byte audio header
// + PCM. The 24 KiB PCM cap matches the Go MaxAudioFrame constant.
constexpr quint32 maxAudioPcm = 24u * 1024u;
constexpr quint32 maxAudioPayload = 8u + 4u + 16u + maxAudioPcm;

inline bool validFrame(quint8 type, quint32 length) {
    return length > 0 && length <= maxFrame &&
           ((type != Control && type != Input) || length - 1 <= maxControlPayload) &&
           (type != Audio || length - 1 <= maxAudioPayload);
}

inline bool send(QLocalSocket *socket, quint8 type, const QByteArray &payload) {
    if (!socket || socket->state() != QLocalSocket::ConnectedState || payload.size() >= maxFrame)
        return false;
    const auto length = quint32(payload.size()) + 1;
    if (!validFrame(type, length))
        return false;
    QByteArray frame(4 + qsizetype(length), Qt::Uninitialized);
    qToLittleEndian(length, frame.data());
    frame[4] = char(type);
    if (!payload.isEmpty())
        std::memcpy(frame.data() + headerSize, payload.constData(), size_t(payload.size()));
    return socket->write(frame) == frame.size();
}

inline qint64 steadyNowUs() {
    using namespace std::chrono;
    return duration_cast<microseconds>(steady_clock::now().time_since_epoch()).count();
}
} // namespace IpcWire
