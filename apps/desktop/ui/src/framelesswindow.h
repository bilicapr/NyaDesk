#pragma once

#include <QAbstractNativeEventFilter>
#include <QMainWindow>
#include <QPoint>

class QHBoxLayout;
class QPushButton;

// Shared caption widget. Main/remote windows keep their window controls;
// dialogs get a translated caption and just the close button.
class FramelessTitleBar : public QWidget, private QAbstractNativeEventFilter {
public:
    enum class Mode { Window, CompactDialog, ResizableDialog };

    FramelessTitleBar(QWidget *window, Mode mode, QWidget *leftContent = nullptr);
    QHBoxLayout *titleLayout() const { return m_layout; }
    void addAction(QWidget *action);

protected:
    bool eventFilter(QObject *watched, QEvent *event) override;
    void mousePressEvent(QMouseEvent *event) override;
    void mouseMoveEvent(QMouseEvent *event) override;
    void mouseReleaseEvent(QMouseEvent *event) override;
    void mouseDoubleClickEvent(QMouseEvent *event) override;

private:
    bool nativeEventFilter(const QByteArray &eventType, void *message, qintptr *result) override;
    void toggleMaximize();
    void updateMaximizeIcon();
    void updateCloseIcon(bool hovered);

    QWidget *m_window;
    Mode m_mode;
    QHBoxLayout *m_layout = nullptr;
    QPushButton *m_minimizeButton = nullptr;
    QPushButton *m_maximizeButton = nullptr;
    QPushButton *m_closeButton = nullptr;
    bool m_dragging = false;
    QPoint m_dragOffset;
};

// QMainWindow with a custom caption. Edge resizing uses the native hit test
// on Windows so its borders behave like a normal window.
class FramelessWindow : public QMainWindow {
    Q_OBJECT

public:
    explicit FramelessWindow(QWidget *parent = nullptr);
    ~FramelessWindow() override;

protected:
    // Wraps the current central widget under a new custom title bar. The
    // left-hand content is placed at the start of the bar.
    void installTitleBar(QWidget *leftContent);
    QHBoxLayout *titleLayout() const { return m_titleBar ? m_titleBar->titleLayout() : nullptr; }
    // Adds an action widget to the right side, before the window buttons.
    void addTitleAction(QWidget *action);
    void setTitleBarVisible(bool visible);

    bool nativeEvent(const QByteArray &eventType, void *message, qintptr *result) override;
    void changeEvent(QEvent *event) override;
    void showEvent(QShowEvent *event) override;

private:
    FramelessTitleBar *m_titleBar = nullptr;
    bool m_dwmRounded = false;
    QAbstractNativeEventFilter *m_nativeFilter = nullptr;
};
