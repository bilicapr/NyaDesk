#pragma once
#include <QColor>
#include <QIcon>
#include <QPixmap>
#include <QString>

namespace Icons {
QIcon icon(const QString &name, const QColor &color = QColor(0x1f, 0x23, 0x29), int sizePx = 16);
QPixmap pixmap(const QString &name, const QColor &color = QColor(0x1f, 0x23, 0x29), int sizePx = 16);
QPixmap signalPixmap(int level, const QColor &color, int sizePx = 16);
}
