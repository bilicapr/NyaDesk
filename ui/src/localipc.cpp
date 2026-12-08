#include "localipc.h"

#ifndef Q_OS_WIN
#include <algorithm>

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <sys/stat.h>
#include <unistd.h>
#endif

QString LocalIpc::endpoint(const QString &profile, bool media) {
#ifdef Q_OS_WIN
    return QStringLiteral("nyadesk-net-") + profile + (media ? QStringLiteral("-media") : QString());
#else
    // Mirror net/internal/ipc/endpoint_unix.go and host/src/ipc.rs. Check the
    // longer media socket even when selecting the control socket.
    constexpr qsizetype maxSocketPathBytes = 103;
    const auto runtime = qgetenv("XDG_RUNTIME_DIR");
    const bool printableAscii = std::all_of(runtime.cbegin(), runtime.cend(), [](char c) {
        return c >= ' ' && c <= '~';
    });
    QString dir;
    if (runtime.startsWith('/') && printableAscii && !runtime.split('/').contains("..")) {
        const QString candidate = QDir::cleanPath(QString::fromLatin1(runtime) + QStringLiteral("/nyadesk/") + profile);
        if (QFile::encodeName(candidate + QStringLiteral("/net-media.sock")).size() <= maxSocketPathBytes)
            dir = candidate;
    }
    if (dir.isEmpty())
        dir = QStringLiteral("/tmp/nyadesk-%1/").arg(::geteuid()) + profile;
    return dir + (media ? QStringLiteral("/net-media.sock") : QStringLiteral("/net.sock"));
#endif
}

bool LocalIpc::hasPrivateDirectory(const QString &endpoint) {
#ifdef Q_OS_WIN
    Q_UNUSED(endpoint);
    return true;
#else
    const QString profileDir = QFileInfo(endpoint).path();
    const QString rootDir = QFileInfo(profileDir).path();
    for (const QString &dir : {rootDir, profileDir}) {
        struct stat info {};
        if (::lstat(QFile::encodeName(dir).constData(), &info) != 0 || !S_ISDIR(info.st_mode) ||
            (info.st_mode & 0077) != 0 || info.st_uid != ::geteuid())
            return false;
    }
    return true;
#endif
}
