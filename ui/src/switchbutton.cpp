#include "switchbutton.h"

#include <QPainter>

SwitchButton::SwitchButton(QWidget *parent) : QAbstractButton(parent) {
    setCheckable(true);
    setCursor(Qt::PointingHandCursor);
    setFixedSize(42, 22);
    setFocusPolicy(Qt::NoFocus);
}

QSize SwitchButton::sizeHint() const { return {42, 22}; }

void SwitchButton::paintEvent(QPaintEvent *) {
    QPainter painter(this);
    painter.setRenderHint(QPainter::Antialiasing);
    painter.setPen(Qt::NoPen);

    const qreal radius = height() / 2.0;
    painter.setBrush(isChecked() ? QColor(0x33, 0x70, 0xff) : QColor(0xd5, 0xd9, 0xdf));
    painter.drawRoundedRect(QRectF(0, 0, width(), height()), radius, radius);

    const qreal knob = height() - 6;
    const qreal x = isChecked() ? width() - knob - 3 : 3;
    painter.setBrush(Qt::white);
    painter.drawEllipse(QRectF(x, 3, knob, knob));
}
