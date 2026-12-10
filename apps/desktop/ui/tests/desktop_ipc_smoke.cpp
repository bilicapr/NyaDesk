#include "ipcwire.h"
#include "localipc.h"

#include <QCoreApplication>
#include <QDeadlineTimer>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLocalSocket>
#include <QProcess>
#include <QTemporaryDir>

namespace {
constexpr int timeoutMs = 4000;

QJsonObject rpc(QLocalSocket &socket, QString method, QJsonObject params) {
    const auto request = QJsonDocument(QJsonObject{
        {QStringLiteral("id"), QStringLiteral("smoke-1")}, {QStringLiteral("method"), method},
        {QStringLiteral("params"), params},
    }).toJson(QJsonDocument::Compact);
    if (!IpcWire::send(&socket, IpcWire::Control, request) ||
        (socket.bytesToWrite() && !socket.waitForBytesWritten(timeoutMs)))
        return {};

    QDeadlineTimer deadline(timeoutMs);
    auto readExact = [&](qsizetype size) -> QByteArray {
        while (socket.bytesAvailable() < size) {
            if (deadline.hasExpired() || !socket.waitForReadyRead(int(deadline.remainingTime())))
                return {};
        }
        return socket.read(size);
    };
    const auto header = readExact(IpcWire::headerSize);
    if (header.size() != IpcWire::headerSize || quint8(header[4]) != IpcWire::Control)
        return {};
    const auto length = qFromLittleEndian<quint32>(header.constData());
    if (!IpcWire::validFrame(IpcWire::Control, length))
        return {};
    const auto response = QJsonDocument::fromJson(readExact(length - 1)).object();
    if (response.value(QStringLiteral("id")).toString() != QStringLiteral("smoke-1"))
        return {};
    return response;
}

bool checkChannels(const QString &profile, const QString &version) {
    const auto controlPath = LocalIpc::endpoint(profile, false);
    const auto mediaPath = LocalIpc::endpoint(profile, true);
    if (!LocalIpc::hasPrivateDirectory(controlPath) || !LocalIpc::hasPrivateDirectory(mediaPath))
        return false;

    QLocalSocket control, media;
    control.connectToServer(controlPath);
    if (!control.waitForConnected(timeoutMs))
        return false;
    const auto hello = rpc(control, QStringLiteral("hello"), {
        {QStringLiteral("role"), QStringLiteral("ui")}, {QStringLiteral("profile"), profile},
        {QStringLiteral("proto"), 1},
    });
    if (!hello.value(QStringLiteral("ok")).toBool() ||
        hello.value(QStringLiteral("result")).toObject().value(QStringLiteral("version")).toString() != version)
        return false;
    media.connectToServer(mediaPath);
    if (!media.waitForConnected(timeoutMs))
        return false;
    return rpc(media, QStringLiteral("media.hello"), {{QStringLiteral("role"), QStringLiteral("ui")}})
        .value(QStringLiteral("ok")).toBool();
}
} // namespace

int main(int argc, char **argv) {
    QCoreApplication app(argc, argv);
    const auto args = app.arguments();
    if (args.size() != 3)
        return 2;
    QTemporaryDir runtime(QStringLiteral("/tmp/nd-qt-ipc-XXXXXX"));
    if (!runtime.isValid())
        return 2;
    const auto profile = QStringLiteral("qt-smoke");

    // Overlong and relative XDG paths must choose the same fallback for both
    // sockets, regardless of the login shell's (possibly very long) TMPDIR.
    if (!qputenv("XDG_RUNTIME_DIR", "/" + QByteArray(100, 'x')))
        return 3;
    const auto fallbackControl = LocalIpc::endpoint(profile, false);
    const auto fallbackMedia = LocalIpc::endpoint(profile, true);
    if (!fallbackControl.startsWith(QStringLiteral("/tmp/nyadesk-")) ||
        QFileInfo(fallbackControl).path() != QFileInfo(fallbackMedia).path() ||
        QFile::encodeName(fallbackMedia).size() > 103)
        return 3;
    for (const QByteArray &invalid : {QByteArray("relative"), QByteArray("/runtime/../run"),
                                      QByteArray("/tmp/\xe7\x8c\xab")}) {
        if (!qputenv("XDG_RUNTIME_DIR", invalid) || LocalIpc::endpoint(profile, false) != fallbackControl)
            return 3;
    }
    if (!qputenv("XDG_RUNTIME_DIR", QFile::encodeName(runtime.path())))
        return 3;

    // This harness is not the packaged UI, so the daemon must be told that the
    // smoke client is allowed to attach. The flag is read from the daemon's
    // own environment; a production daemon launched by the UI never sees it.
    qputenv("NYADESK_IPC_ALLOW_UNVERIFIED_PEERS", "1");

    const auto dataDir = runtime.filePath(QStringLiteral("state"));
    if (!QDir().mkpath(dataDir))
        return 4;
    QFile settings(QDir(dataDir).filePath(QStringLiteral("settings.json")));
    const QByteArray json = R"({"stun":[]})";
    if (!settings.open(QIODevice::WriteOnly) || settings.write(json) != json.size())
        return 4;
    settings.close();

    QProcess daemon;
    daemon.setProcessChannelMode(QProcess::MergedChannels);
    daemon.start(args[1], {QStringLiteral("--profile"), profile, QStringLiteral("--data-dir"),
                          dataDir, QStringLiteral("--no-signal")});
    if (!daemon.waitForStarted(timeoutMs)) {
        qCritical() << "nyadesk-net did not start:" << daemon.errorString();
        return 5;
    }
    QDeadlineTimer deadline(timeoutMs);
    QByteArray output;
    while (!deadline.hasExpired() && !output.contains("ipc ready")) {
        daemon.waitForReadyRead(int(deadline.remainingTime()));
        output += daemon.readAll();
        if (daemon.state() == QProcess::NotRunning)
            break;
    }
    const bool ok = output.contains("ipc ready") && checkChannels(profile, args[2]);
    daemon.terminate();
    if (!daemon.waitForFinished(2000) && daemon.state() != QProcess::NotRunning) {
        daemon.kill();
        daemon.waitForFinished(2000);
    }
    if (!ok) {
        qCritical() << "Qt could not complete the Go daemon's control/media handshakes";
        qCritical().noquote() << output;
        return 6;
    }
    qInfo() << "Qt and Go completed both Unix IPC handshakes";
    return 0;
}
