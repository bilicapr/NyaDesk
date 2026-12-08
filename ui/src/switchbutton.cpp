#include "switchbutton.h"

#include <QPainter>
#include <QPalette>

SwitchButton::SwitchButton(QWidget *parent) : QAbstractButton(parent) {
    setCheckable(true);
    setCursor(Qt::PointingHandCursor);
    setFixedSize(42, 22);
    setFocusPolicy(Qt::StrongFocus);
}

QSize SwitchButton::sizeHint() const { return {42, 22}; }

void SwitchButton::paintEvent(QPaintEvent *) {
    QPainter painter(this);
    painter.setRenderHint(QPainter::Antialiasing);

    painter.setOpacity(isEnabled() ? 1.0 : 0.52);
    if (isChecked()) {
        painter.setPen(Qt::NoPen);
        const qreal radius = height() / 2.0;
        painter.setBrush(palette().highlight());
        painter.drawRoundedRect(QRectF(0, 0, width(), height()), radius, radius);

        const qreal knob = height() - 6;
        const qreal x = width() - knob - 3;
        painter.setBrush(Qt::white);
        painter.drawEllipse(QRectF(x, 3, knob, knob));
    } else {
        const QRectF track(0.75, 0.75, width() - 1.5, height() - 1.5);
        const qreal radius = track.height() / 2.0;
        painter.setPen(QPen(palette().mid(), 1.5));
        painter.setBrush(palette().base());
        painter.drawRoundedRect(track, radius, radius);

        const qreal knob = height() - 8;
        painter.setPen(Qt::NoPen);
        painter.setBrush(QColor(0x9a, 0xa0, 0xa8));
        painter.drawEllipse(QRectF(4, 4, knob, knob));
    }
    if (hasFocus() && isEnabled()) {
        painter.setBrush(Qt::NoBrush);
        painter.setPen(QPen(palette().windowText(), 1, Qt::DashLine));
        painter.drawRoundedRect(QRectF(1.5, 1.5, width() - 3, height() - 3), 9, 9);
    }
}
