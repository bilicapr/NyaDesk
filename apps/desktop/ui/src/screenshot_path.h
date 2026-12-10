#pragma once

#include <QDateTime>
#include <QDir>
#include <QUuid>

inline QString allocateScreenshotPath(
    const QString &directory,
    const QDateTime &timestamp = QDateTime::currentDateTime()) {
    const QString readableTimestamp =
        timestamp.toString(QStringLiteral("yyyyMMdd_HHmmss"));
    const QString uniqueSuffix = QUuid::createUuid().toString(QUuid::Id128);
    return QDir(directory).filePath(
        QStringLiteral("NyaDesk_%1_%2.png").arg(readableTimestamp, uniqueSuffix));
}
