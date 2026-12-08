#pragma once

#include <QMainWindow>
#include <QPoint>
#include <QShowEvent>

class QHBoxLayout;
class QPushButton;
class QWidget;
class QAbstractNativeEventFilter;

// QMainWindow without the native title bar: a custom white title bar carries
// the app content on the left and minimize / maximize / close on the right.
// Window dragging is done by the title bar itself; edge resizing uses the
// native hit test on Windows so the borders behave like a normal window.
class FramelessWindow : public QMainWindow {
    Q_OBJECT

public:
    explicit FramelessWindow(QWidget *parent = nullptr);
    ~FramelessWindow() override;

protected:
    // Wraps the current central widget under a new custom title bar. The
    // left-hand content is placed at the start of the bar.
    void installTitleBar(QWidget *leftContent);
    QHBoxLayout *titleLayout() const { return m_titleLayout; }
    // Adds an action widget to the right side, before the window buttons.
    void addTitleAction(QWidget *action);
    void setTitleBarVisible(bool visible);

    bool nativeEvent(const QByteArray &eventType, void *message, qintptr *result) override;
    bool eventFilter(QObject *watched, QEvent *event) override;
    void changeEvent(QEvent *event) override;
    void showEvent(QShowEvent *event) override;

private:
    void toggleMaximize();

    QWidget *m_titleBar = nullptr;
    QHBoxLayout *m_titleLayout = nullptr;
    QPushButton *m_minimizeButton = nullptr;
    QPushButton *m_maximizeButton = nullptr;
    bool m_dragging = false;
    bool m_dwmRounded = false;
    QAbstractNativeEventFilter *m_nativeFilter = nullptr;
    QPoint m_dragOffset;
};
