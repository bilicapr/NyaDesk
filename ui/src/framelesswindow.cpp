#include "framelesswindow.h"
#include "icons.h"

#include <QColor>
#include <QEvent>
#include <QHBoxLayout>
#include <QMouseEvent>
#include <QPushButton>
#include <QSize>
#include <QTimer>
#include <QVBoxLayout>
#include <QWidget>

#ifdef Q_OS_WIN
#include <QAbstractNativeEventFilter>
#include <QApplication>
#include <dwmapi.h>
#include <windows.h>
#include <windowsx.h>

namespace {
// The thick frame that enables DWM corner rounding normally eats 8px on
// every side. This filter runs before Qt's own message handling (a plain
// nativeEvent() override arrives too late for WM_NCCALCSIZE) and restores
// the whole window rectangle as client area.
class FramelessNativeFilter : public QAbstractNativeEventFilter {
public:
    explicit FramelessNativeFilter(HWND hwnd) : m_hwnd(hwnd) {}

    bool nativeEventFilter(const QByteArray &, void *message, qintptr *result) override {
        auto *msg = static_cast<MSG *>(message);
        if (msg->hwnd != m_hwnd)
            return false;
        if (msg->message == WM_NCCALCSIZE && msg->wParam == TRUE) {
            *result = 0;
            return true;
        }
        if (msg->message == WM_GETMINMAXINFO) {
            auto *info = reinterpret_cast<MINMAXINFO *>(msg->lParam);
            HMONITOR monitor = MonitorFromWindow(m_hwnd, MONITOR_DEFAULTTONEAREST);
            MONITORINFO monitorInfo{};
            monitorInfo.cbSize = sizeof(monitorInfo);
            if (GetMonitorInfoW(monitor, &monitorInfo)) {
                info->ptMaxPosition.x = monitorInfo.rcWork.left - monitorInfo.rcMonitor.left;
                info->ptMaxPosition.y = monitorInfo.rcWork.top - monitorInfo.rcMonitor.top;
                info->ptMaxSize.x = monitorInfo.rcWork.right - monitorInfo.rcWork.left;
                info->ptMaxSize.y = monitorInfo.rcWork.bottom - monitorInfo.rcWork.top;
                *result = 0;
                return true;
            }
        }
        return false;
    }

private:
    HWND m_hwnd;
};

// Windows 11 draws a 1px DWM outline around a WS_THICKFRAME window. The
// documented DWMWA_COLOR_NONE value is supposed to hide it, but builds that
// also let WM_NCCALCSIZE swallow the whole non-client area ignore that value
// and keep the grey ring around the light UI. Painting the outline in the
// window background colour hides it just as well on those builds, and the
// rounded corners and the drop shadow survive either way.
void applyDwmFrameAttributes(HWND hwnd) {
#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif
#ifndef DWMWA_NCRENDERING_POLICY
#define DWMWA_NCRENDERING_POLICY 2
#endif
#ifndef DWMNCRP_DISABLED
#define DWMNCRP_DISABLED 1
#endif
    const DWORD preference = 2; // DWMWCP_ROUND
    DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &preference, sizeof(preference));
    const DWORD borderColor = RGB(0xff, 0xff, 0xff);
    const HRESULT borderResult =
        DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &borderColor, sizeof(borderColor));
    if (FAILED(borderResult)) {
        // Windows builds that predate the border colour attribute still draw
        // the frame; turning off non-client rendering removes it (the drop
        // shadow goes with it).
        const DWORD ncPolicy = DWMNCRP_DISABLED;
        DwmSetWindowAttribute(hwnd, DWMWA_NCRENDERING_POLICY, &ncPolicy, sizeof(ncPolicy));
        qWarning() << "DWMWA_BORDER_COLOR failed," << Qt::hex << borderResult
                   << "- disabled non-client rendering instead";
    }
}
} // namespace
#endif

FramelessWindow::FramelessWindow(QWidget *parent) : QMainWindow(parent) {
    setWindowFlag(Qt::FramelessWindowHint, true);
}

FramelessWindow::~FramelessWindow() {
#ifdef Q_OS_WIN
    if (m_nativeFilter) {
        qApp->removeNativeEventFilter(m_nativeFilter);
        delete m_nativeFilter;
        m_nativeFilter = nullptr;
    }
#endif
}

void FramelessWindow::installTitleBar(QWidget *leftContent) {
    QWidget *content = centralWidget();
    auto *root = new QWidget(this);
    auto *layout = new QVBoxLayout(root);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(0);

    m_titleBar = new QWidget(root);
    m_titleBar->setObjectName(QStringLiteral("titleBar"));
    m_titleBar->setFixedHeight(40);
    m_titleLayout = new QHBoxLayout(m_titleBar);
    m_titleLayout->setContentsMargins(10, 0, 0, 0);
    m_titleLayout->setSpacing(8);
    if (leftContent) {
        leftContent->setParent(m_titleBar);
        m_titleLayout->addWidget(leftContent);
    }
    m_titleLayout->addStretch();

    const QColor iconColor(0x3c, 0x40, 0x48);
    auto makeButton = [this, iconColor](const QString &iconName, const QString &name) {
        auto *button = new QPushButton(QString(), m_titleBar);
        button->setObjectName(name);
        button->setIcon(Icons::icon(iconName, iconColor, 13));
        button->setIconSize(QSize(13, 13));
        button->setCursor(Qt::ArrowCursor);
        button->setFixedSize(46, 32);
        button->setFocusPolicy(Qt::NoFocus);
        return button;
    };
    auto *minimize = makeButton(QStringLiteral("minimize"), QStringLiteral("titleButton"));
    m_minimizeButton = minimize;
    m_maximizeButton = makeButton(QStringLiteral("maximize"), QStringLiteral("titleButton"));
    auto *close = makeButton(QStringLiteral("close"), QStringLiteral("titleButtonClose"));
    close->installEventFilter(this);
    m_titleLayout->addWidget(minimize);
    m_titleLayout->addWidget(m_maximizeButton);
    m_titleLayout->addWidget(close);
    connect(minimize, &QPushButton::clicked, this, &FramelessWindow::showMinimized);
    connect(m_maximizeButton, &QPushButton::clicked, this, &FramelessWindow::toggleMaximize);
    connect(close, &QPushButton::clicked, this, &FramelessWindow::close);
    m_titleBar->installEventFilter(this);

    layout->addWidget(m_titleBar);
    if (content) {
        content->setParent(root);
        layout->addWidget(content, 1);
    }
    setCentralWidget(root);
}

void FramelessWindow::addTitleAction(QWidget *action) {
    if (!m_titleLayout)
        return;
    const int index = m_titleLayout->indexOf(m_minimizeButton);
    m_titleLayout->insertWidget(index >= 0 ? index : m_titleLayout->count(), action);
}

void FramelessWindow::setTitleBarVisible(bool visible) {
    if (m_titleBar)
        m_titleBar->setVisible(visible);
}

void FramelessWindow::toggleMaximize() {
    if (isMaximized())
        showNormal();
    else
        showMaximized();
}

void FramelessWindow::changeEvent(QEvent *event) {
    if (event->type() == QEvent::WindowStateChange && m_maximizeButton) {
        m_maximizeButton->setIcon(Icons::icon(
            isMaximized() ? QStringLiteral("restore") : QStringLiteral("maximize"),
            QColor(0x3c, 0x40, 0x48), 13));
    }
#ifdef Q_OS_WIN
    // Maximising and restoring rebuilds the DWM frame, which drops the
    // attributes set in showEvent.
    if (event->type() == QEvent::WindowStateChange && m_dwmRounded)
        applyDwmFrameAttributes(reinterpret_cast<HWND>(winId()));
#endif
    QMainWindow::changeEvent(event);
}

void FramelessWindow::showEvent(QShowEvent *event) {
    QMainWindow::showEvent(event);
#ifdef Q_OS_WIN
    if (!m_dwmRounded) {
        m_dwmRounded = true;
        const HWND hwnd = reinterpret_cast<HWND>(winId());
        // DWM only rounds resizable top-level windows, so give this
        // popup-style frameless window the thick-frame bit; WM_NCCALCSIZE
        // below removes the non-client area again, and WM_GETMINMAXINFO keeps
        // a maximised window inside the work area.
        LONG_PTR style = GetWindowLongPtr(hwnd, GWL_STYLE);
        style &= ~WS_POPUP;
        style |= WS_THICKFRAME | WS_MINIMIZEBOX | WS_MAXIMIZEBOX;
        SetWindowLongPtr(hwnd, GWL_STYLE, style);
        SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_FRAMECHANGED);
        // Ask DWM for the standard Windows 11 corner rounding and keep the
        // frame outline invisible.
        applyDwmFrameAttributes(hwnd);
        // Qt re-applies its own geometry right after the first show, which
        // rebuilds the DWM frame and drops the attributes just set. Re-apply
        // once the event loop is running so the frame that is actually on
        // screen carries them.
        QTimer::singleShot(0, this, [this] {
            applyDwmFrameAttributes(reinterpret_cast<HWND>(winId()));
        });
        if (!m_nativeFilter) {
            m_nativeFilter = new FramelessNativeFilter(hwnd);
            qApp->installNativeEventFilter(m_nativeFilter);
        }
    }
#endif
}

bool FramelessWindow::eventFilter(QObject *watched, QEvent *event) {
    if (auto *btn = qobject_cast<QPushButton *>(watched);
        btn && btn->objectName() == QStringLiteral("titleButtonClose")) {
        if (event->type() == QEvent::Enter) {
            btn->setIcon(Icons::icon(QStringLiteral("close"), QColor(0xff, 0xff, 0xff), 13));
        } else if (event->type() == QEvent::Leave) {
            btn->setIcon(Icons::icon(QStringLiteral("close"), QColor(0x3c, 0x40, 0x48), 13));
        }
        return false;
    }
    if (watched == m_titleBar) {
        switch (event->type()) {
        case QEvent::MouseButtonPress: {
            auto *mouse = static_cast<QMouseEvent *>(event);
            if (mouse->button() == Qt::LeftButton) {
                m_dragging = true;
                m_dragOffset = mouse->globalPosition().toPoint() - pos();
            }
            return false;
        }
        case QEvent::MouseMove: {
            auto *mouse = static_cast<QMouseEvent *>(event);
            if (m_dragging && (mouse->buttons() & Qt::LeftButton)) {
                if (isMaximized())
                    showNormal();
                move(mouse->globalPosition().toPoint() - m_dragOffset);
            }
            return false;
        }
        case QEvent::MouseButtonRelease:
            m_dragging = false;
            return false;
        case QEvent::MouseButtonDblClick:
            toggleMaximize();
            return true;
        default:
            break;
        }
    }
    return QMainWindow::eventFilter(watched, event);
}

bool FramelessWindow::nativeEvent(const QByteArray &eventType, void *message,
                                  qintptr *result) {
#ifdef Q_OS_WIN
    if (eventType == "windows_generic_MSG") {
        auto *msg = static_cast<MSG *>(message);
        if (msg->message == WM_NCCALCSIZE && msg->wParam == TRUE) {
            // The thick frame added above must not eat into the client area;
            // the whole window rectangle is content.
            *result = 0;
            return true;
        }
        if (msg->message == WM_GETMINMAXINFO) {
            // Maximised, a thick-framed window would otherwise hang past the
            // screen edge by the frame thickness.
            auto *info = reinterpret_cast<MINMAXINFO *>(msg->lParam);
            HMONITOR monitor = MonitorFromWindow(HWND(winId()), MONITOR_DEFAULTTONEAREST);
            MONITORINFO monitorInfo{};
            monitorInfo.cbSize = sizeof(monitorInfo);
            if (GetMonitorInfoW(monitor, &monitorInfo)) {
                info->ptMaxPosition.x = monitorInfo.rcWork.left - monitorInfo.rcMonitor.left;
                info->ptMaxPosition.y = monitorInfo.rcWork.top - monitorInfo.rcMonitor.top;
                info->ptMaxSize.x = monitorInfo.rcWork.right - monitorInfo.rcWork.left;
                info->ptMaxSize.y = monitorInfo.rcWork.bottom - monitorInfo.rcWork.top;
                *result = 0;
                return true;
            }
        }
        if (msg->message == WM_NCHITTEST && !isMaximized()) {
            const int border = qMax(6, qRound(6.0 * devicePixelRatioF()));
            RECT rect{};
            GetWindowRect(HWND(winId()), &rect);
            const int x = GET_X_LPARAM(msg->lParam);
            const int y = GET_Y_LPARAM(msg->lParam);
            const bool left = x >= rect.left && x < rect.left + border;
            const bool right = x <= rect.right && x > rect.right - border;
            const bool top = y >= rect.top && y < rect.top + border;
            const bool bottom = y <= rect.bottom && y > rect.bottom - border;
            if (top && left) { *result = HTTOPLEFT; return true; }
            if (top && right) { *result = HTTOPRIGHT; return true; }
            if (bottom && left) { *result = HTBOTTOMLEFT; return true; }
            if (bottom && right) { *result = HTBOTTOMRIGHT; return true; }
            if (left) { *result = HTLEFT; return true; }
            if (right) { *result = HTRIGHT; return true; }
            if (top) { *result = HTTOP; return true; }
            if (bottom) { *result = HTBOTTOM; return true; }
        }
    }
#endif
    return QMainWindow::nativeEvent(eventType, message, result);
}
