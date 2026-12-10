#pragma once

#include <QString>

class QAction;
class QAbstractButton;
class QColor;
class QLabel;
class QVariant;
class QWidget;

namespace AppStyle {
void apply(bool dark);
bool dark();
void setState(QWidget *widget, const char *name, const QVariant &value);
void bindColorIcon(QAbstractButton *button, const QString &name, const QColor &color, int size);
void bindColorIcon(QAction *action, const QString &name, const QColor &color, int size);
void bindPixmap(QLabel *label, const QString &name, const QColor &color, int size);
}
