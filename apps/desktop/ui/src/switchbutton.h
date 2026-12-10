#pragma once

#include <QAbstractButton>

// Minimal iOS-style switch. Checkable QAbstractButton with a painted track.
class SwitchButton : public QAbstractButton {
    Q_OBJECT

public:
    explicit SwitchButton(QWidget *parent = nullptr);
    QSize sizeHint() const override;

protected:
    void paintEvent(QPaintEvent *event) override;
};
