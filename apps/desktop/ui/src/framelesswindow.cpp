#include "appstyle.h"
#include "framelesswindow.h"
#include "icons.h"
#include "preferences.h"

#include <QColor>
#include <QEvent>
#include <QHBoxLayout>
#include <QLabel>
#include <QMouseEvent>
#include <QPushButton>
#include <QSize>
#include <QTimer>
#include <QVBoxLayout>
#include <QWidget>
#include <QWindow>
#include <QtMath>

#ifdef Q_OS_WIN
#include <QApplication>
#include <QDebug>
#include <QHash>
#include <QList>
#include <QPalette>
#include <QStringList>
#include <QSysInfo>
#include <dwmapi.h>
#include <windows.h>
#include <windowsx.h>

#include <algorithm>

namespace {

// ---------------------------------------------------------------------------
// Frame diagnostics.
//
// Everything below only reads window state and writes to the debug log; no
// window behaviour depends on any of it. The goal is to find out who draws
// the 1px grey ring around the window: DWM, Qt, or a leftover non-client area.
// ---------------------------------------------------------------------------

QString hexValue(qulonglong value, int digits) {
    return QStringLiteral("0x%1").arg(value, digits, 16, QLatin1Char('0'));
}

QString messageLabel(UINT message) {
    switch (message) {
    case WM_NCCALCSIZE: return QStringLiteral("WM_NCCALCSIZE");
    case WM_GETMINMAXINFO: return QStringLiteral("WM_GETMINMAXINFO");
    case WM_NCHITTEST: return QStringLiteral("WM_NCHITTEST");
    case WM_DWMCOMPOSITIONCHANGED: return QStringLiteral("WM_DWMCOMPOSITIONCHANGED");
    case WM_DPICHANGED: return QStringLiteral("WM_DPICHANGED");
    case WM_SETTINGCHANGE: return QStringLiteral("WM_SETTINGCHANGE");
    default: return QStringLiteral("WM_%1").arg(message, 4, 16, QLatin1Char('0'));
    }
}

enum class MsgOrigin { Filter, Widget };

enum NativeMsgSlot {
    kSlotNcCalcSize = 0,
    kSlotGetMinMaxInfo,
    kSlotHitTest,
    kSlotDwmComposition,
    kSlotDpiChanged,
    kSlotSettingChange,
    kNativeMsgSlotCount,
};

int messageSlot(UINT message) {
    switch (message) {
    case WM_NCCALCSIZE: return kSlotNcCalcSize;
    case WM_GETMINMAXINFO: return kSlotGetMinMaxInfo;
    case WM_NCHITTEST: return kSlotHitTest;
    case WM_DWMCOMPOSITIONCHANGED: return kSlotDwmComposition;
    case WM_DPICHANGED: return kSlotDpiChanged;
    case WM_SETTINGCHANGE: return kSlotSettingChange;
    default: return -1;
    }
}

// Every message is recorded at most three times per call site so that
// dragging and resizing cannot flood the log.
void logNativeMessageOnce(MsgOrigin origin, UINT message, const QString &detail) {
    const int slot = messageSlot(message);
    if (slot < 0)
        return;
    static int counts[2][kNativeMsgSlotCount] = {};
    int &seen = counts[origin == MsgOrigin::Filter ? 0 : 1][slot];
    if (seen >= 3)
        return;
    ++seen;
    qInfo().nospace() << "[win] msg " << messageLabel(message) << " @"
                      << (origin == MsgOrigin::Filter ? "filter" : "widget") << " #" << seen
                      << (detail.isEmpty() ? QString() : QStringLiteral(" ") + detail);
}

void logDpiChanged(MsgOrigin origin, UINT message, WPARAM wParam, LPARAM lParam) {
    QString detail = QStringLiteral("dpi=%1").arg(
        static_cast<qulonglong>(HIWORD(static_cast<DWORD>(wParam))));
    const auto *suggested = reinterpret_cast<const RECT *>(lParam);
    if (suggested) {
        detail += QStringLiteral(" suggested=(%1,%2)-(%3,%4)")
                      .arg(suggested->left)
                      .arg(suggested->top)
                      .arg(suggested->right)
                      .arg(suggested->bottom);
    }
    logNativeMessageOnce(origin, message, detail);
}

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
        // Trace first, then handle exactly as before.
        switch (msg->message) {
        case WM_NCCALCSIZE:
            logNativeMessageOnce(
                MsgOrigin::Filter, msg->message,
                QStringLiteral("wParam=%1").arg(
                    msg->wParam == TRUE ? QStringLiteral("TRUE") : QStringLiteral("FALSE")));
            break;
        case WM_GETMINMAXINFO:
            logNativeMessageOnce(MsgOrigin::Filter, msg->message, QString());
            break;
        case WM_DWMCOMPOSITIONCHANGED:
            logNativeMessageOnce(MsgOrigin::Filter, msg->message, QString());
            break;
        case WM_DPICHANGED:
            logDpiChanged(MsgOrigin::Filter, msg->message, msg->wParam, msg->lParam);
            break;
        case WM_SETTINGCHANGE:
            logNativeMessageOnce(
                MsgOrigin::Filter, msg->message,
                QStringLiteral("wParam=%1").arg(static_cast<qulonglong>(msg->wParam)));
            break;
        default:
            break;
        }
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

// Windows 11 draws a 1px DWM outline around a WS_THICKFRAME window. Use the
// documented DWMWA_COLOR_NONE value to suppress it while preserving the
// rounded corners and drop shadow. DWM expects applications to apply their
// border policy again when the window activation state changes.
void applyDwmFrameAttributes(HWND hwnd, bool diagnostics = true) {
#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
#ifndef DWMWA_BORDER_COLOR
#define DWMWA_BORDER_COLOR 34
#endif
#ifndef DWMWA_COLOR_NONE
#define DWMWA_COLOR_NONE 0xFFFFFFFE
#endif
#ifndef DWMWA_NCRENDERING_POLICY
#define DWMWA_NCRENDERING_POLICY 2
#endif
#ifndef DWMNCRP_DISABLED
#define DWMNCRP_DISABLED 1
#endif
    static int applyCount = 0;
    if (diagnostics)
        ++applyCount;
    const DWORD preference = 2; // DWMWCP_ROUND
    const HRESULT cornerResult =
        DwmSetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &preference, sizeof(preference));
    if (diagnostics) {
        qInfo().nospace() << "[dwm] apply #" << applyCount
                          << " set DWMWA_WINDOW_CORNER_PREFERENCE(33)=" << preference
                          << " hr=" << hexValue(static_cast<quint32>(cornerResult), 8);
    }
    const DWORD borderColor = DWMWA_COLOR_NONE;
    const HRESULT borderResult =
        DwmSetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &borderColor, sizeof(borderColor));
    if (diagnostics) {
        qInfo().nospace() << "[dwm] apply #" << applyCount << " set DWMWA_BORDER_COLOR(34)="
                          << hexValue(borderColor, 6) << " hr="
                          << hexValue(static_cast<quint32>(borderResult), 8);
    }
    if (FAILED(borderResult)) {
        // Windows builds that predate the border colour attribute still draw
        // the frame; turning off non-client rendering removes it (the drop
        // shadow goes with it).
        const DWORD ncPolicy = DWMNCRP_DISABLED;
        const HRESULT ncResult =
            DwmSetWindowAttribute(hwnd, DWMWA_NCRENDERING_POLICY, &ncPolicy, sizeof(ncPolicy));
        if (diagnostics) {
            qWarning().nospace() << "[dwm] apply #" << applyCount
                                 << " DWMWA_BORDER_COLOR failed hr="
                                 << hexValue(static_cast<quint32>(borderResult), 8)
                                 << ", set DWMWA_NCRENDERING_POLICY=" << ncPolicy
                                 << " hr=" << hexValue(static_cast<quint32>(ncResult), 8);
        }
    }
}

int resizeHit(const QWidget *window, HWND hwnd, LPARAM position) {
    RECT rect{};
    if (!GetWindowRect(hwnd, &rect))
        return HTCLIENT;
    const int x = GET_X_LPARAM(position);
    const int y = GET_Y_LPARAM(position);
    if (x < rect.left || x >= rect.right || y < rect.top || y >= rect.bottom)
        return HTCLIENT;
    const int border = qMax(6, qRound(6.0 * window->devicePixelRatioF()));
    const bool left = x < rect.left + border;
    const bool right = x >= rect.right - border;
    const bool top = y < rect.top + border;
    const bool bottom = y >= rect.bottom - border;
    if (top && left) return HTTOPLEFT;
    if (top && right) return HTTOPRIGHT;
    if (bottom && left) return HTBOTTOMLEFT;
    if (bottom && right) return HTBOTTOMRIGHT;
    if (left) return HTLEFT;
    if (right) return HTRIGHT;
    if (top) return HTTOP;
    if (bottom) return HTBOTTOM;
    return HTCLIENT;
}

const char *resizeHitName(int hit) {
    switch (hit) {
    case HTTOPLEFT: return "HTTOPLEFT";
    case HTTOPRIGHT: return "HTTOPRIGHT";
    case HTBOTTOMLEFT: return "HTBOTTOMLEFT";
    case HTBOTTOMRIGHT: return "HTBOTTOMRIGHT";
    case HTLEFT: return "HTLEFT";
    case HTRIGHT: return "HTRIGHT";
    case HTTOP: return "HTTOP";
    case HTBOTTOM: return "HTBOTTOM";
    default: return "none";
    }
}

QString cornerPreferenceLabel(DWORD value) {
    switch (value) {
    case 0: return QStringLiteral("DWMWCP_DEFAULT");
    case 1: return QStringLiteral("DWMWCP_DONOTROUND");
    case 2: return QStringLiteral("DWMWCP_ROUND");
    case 3: return QStringLiteral("DWMWCP_ROUNDSMALL");
    default: return QStringLiteral("unknown");
    }
}

QString borderColorLabel(DWORD value) {
    constexpr DWORD kColorDefault = 0xFFFFFFFFu; // DWMWA_COLOR_DEFAULT
    constexpr DWORD kColorNone = 0xFFFFFFFEu;    // DWMWA_COLOR_NONE
    if (value == kColorDefault)
        return QStringLiteral("DWMWA_COLOR_DEFAULT");
    if (value == kColorNone)
        return QStringLiteral("DWMWA_COLOR_NONE");
    return QStringLiteral("#%1").arg(static_cast<quint32>(value & 0x00ffffffu), 6, 16,
                                     QLatin1Char('0'));
}

int windowDpi(HWND hwnd) {
    // Resolved at runtime so old SDK headers are not a build dependency.
    using GetDpiForWindowFn = UINT(WINAPI *)(HWND);
    HMODULE user32 = GetModuleHandleW(L"user32.dll");
    if (!user32)
        return 0;
    auto fn = reinterpret_cast<GetDpiForWindowFn>(
        reinterpret_cast<void *>(GetProcAddress(user32, "GetDpiForWindow")));
    return fn ? static_cast<int>(fn(hwnd)) : 0;
}

// Task 1: geometry, style bits and Qt-side paint attributes. Read-only.
void logWindowGeometry(HWND hwnd, const QWidget *widget) {
    if (!hwnd || !widget)
        return;
    const LONG_PTR style = GetWindowLongPtr(hwnd, GWL_STYLE);
    const LONG_PTR exStyle = GetWindowLongPtr(hwnd, GWL_EXSTYLE);
    const auto has = [](LONG_PTR value, LONG_PTR flag) -> int {
        return (value & flag) == flag ? 1 : 0;
    };
    qInfo().nospace() << "[win] style=" << hexValue(static_cast<quint32>(style), 8)
                      << " THICKFRAME=" << has(style, WS_THICKFRAME)
                      << " POPUP=" << has(style, WS_POPUP)
                      << " CAPTION=" << has(style, WS_CAPTION)
                      << " BORDER=" << has(style, WS_BORDER)
                      << " MINIMIZEBOX=" << has(style, WS_MINIMIZEBOX)
                      << " MAXIMIZEBOX=" << has(style, WS_MAXIMIZEBOX)
                      << " | exstyle=" << hexValue(static_cast<quint32>(exStyle), 8)
                      << " LAYERED=" << has(exStyle, WS_EX_LAYERED)
                      << " COMPOSITED=" << has(exStyle, WS_EX_COMPOSITED)
                      << " TOPMOST=" << has(exStyle, WS_EX_TOPMOST);

    RECT windowRect{};
    RECT clientRect{};
    if (!GetWindowRect(hwnd, &windowRect) || !GetClientRect(hwnd, &clientRect)) {
        qWarning() << "[win] geometry: GetWindowRect/GetClientRect failed";
        return;
    }
    POINT clientOrigin{0, 0};
    ClientToScreen(hwnd, &clientOrigin);
    const int clientWidth = clientRect.right - clientRect.left;
    const int clientHeight = clientRect.bottom - clientRect.top;
    qInfo().nospace() << "[win] window=(" << windowRect.left << "," << windowRect.top << ")-("
                      << windowRect.right << "," << windowRect.bottom << ") "
                      << (windowRect.right - windowRect.left) << "x"
                      << (windowRect.bottom - windowRect.top)
                      << " client=" << clientWidth << "x" << clientHeight
                      << " clientOrigin=(" << clientOrigin.x << "," << clientOrigin.y << ")"
                      << " ncDelta=(l=" << (clientOrigin.x - windowRect.left)
                      << ",t=" << (clientOrigin.y - windowRect.top)
                      << ",r=" << (windowRect.right - clientOrigin.x - clientWidth)
                      << ",b=" << (windowRect.bottom - clientOrigin.y - clientHeight) << ")";

    BOOL composition = FALSE;
    const HRESULT compositionResult = DwmIsCompositionEnabled(&composition);
    qInfo().nospace() << "[win] dpr=" << widget->devicePixelRatioF()
                      << " dpi=" << windowDpi(hwnd)
                      << " composition=" << static_cast<int>(composition)
                      << " (hr=" << hexValue(static_cast<quint32>(compositionResult), 8) << ")"
                      << " os=\"" << QSysInfo::prettyProductName()
                      << "\" kernel=" << QSysInfo::kernelVersion();
    qInfo().nospace() << "[win] qt palette.window="
                      << widget->palette().color(QPalette::Window).name()
                      << " autoFillBackground=" << widget->autoFillBackground()
                      << " WA_TranslucentBackground="
                      << widget->testAttribute(Qt::WA_TranslucentBackground)
                      << " WA_OpaquePaintEvent="
                      << widget->testAttribute(Qt::WA_OpaquePaintEvent);
}

// Task 2: read the DWM attributes back after the frame has settled, to see
// whether the writes were honoured or silently ignored.
void logDwmAttributeState(HWND hwnd) {
    if (!hwnd)
        return;
    DWORD corner = 0;
    const HRESULT cornerResult =
        DwmGetWindowAttribute(hwnd, DWMWA_WINDOW_CORNER_PREFERENCE, &corner, sizeof(corner));
    DWORD border = 0;
    const HRESULT borderResult =
        DwmGetWindowAttribute(hwnd, DWMWA_BORDER_COLOR, &border, sizeof(border));
    DWORD ncPolicy = 0;
    const HRESULT ncResult =
        DwmGetWindowAttribute(hwnd, DWMWA_NCRENDERING_POLICY, &ncPolicy, sizeof(ncPolicy));
    qInfo().nospace() << "[dwm] readback corner=" << corner << " ("
                      << cornerPreferenceLabel(corner)
                      << ") hr=" << hexValue(static_cast<quint32>(cornerResult), 8)
                      << " | border=" << borderColorLabel(border)
                      << " hr=" << hexValue(static_cast<quint32>(borderResult), 8)
                      << " | ncrendering=" << ncPolicy
                      << " hr=" << hexValue(static_cast<quint32>(ncResult), 8);
}

QString sampleScreenPixel(HDC dc, int x, int y, const RECT &bounds, int *skipped) {
    if (x < bounds.left || x >= bounds.right || y < bounds.top || y >= bounds.bottom) {
        ++*skipped;
        return QStringLiteral("skip");
    }
    const COLORREF color = GetPixel(dc, x, y);
    if (color == CLR_INVALID) {
        ++*skipped;
        return QStringLiteral("invalid");
    }
    return QStringLiteral("#%1").arg(static_cast<quint32>(color & 0x00ffffffu), 6, 16,
                                     QLatin1Char('0'));
}

// Task 3: sample the screen pixels just outside, on and just inside each
// window edge. GetPixel on the screen DC is the cheapest possible probe.
void logEdgeProbe(HWND hwnd, const QWidget *widget) {
    if (!hwnd || !widget)
        return;
    RECT windowRect{};
    if (!GetWindowRect(hwnd, &windowRect)) {
        qWarning() << "[win] edge probe: GetWindowRect failed";
        return;
    }
    RECT screenBounds{};
    screenBounds.left = GetSystemMetrics(SM_XVIRTUALSCREEN);
    screenBounds.top = GetSystemMetrics(SM_YVIRTUALSCREEN);
    screenBounds.right = screenBounds.left + GetSystemMetrics(SM_CXVIRTUALSCREEN);
    screenBounds.bottom = screenBounds.top + GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (screenBounds.right <= screenBounds.left || screenBounds.bottom <= screenBounds.top) {
        screenBounds.left = 0;
        screenBounds.top = 0;
        screenBounds.right = GetSystemMetrics(SM_CXSCREEN);
        screenBounds.bottom = GetSystemMetrics(SM_CYSCREEN);
    }
    const int width = windowRect.right - windowRect.left;
    const int height = windowRect.bottom - windowRect.top;
    if (width < 8 || height < 8) {
        qWarning().nospace() << "[win] edge probe: window too small " << width << "x" << height;
        return;
    }
    HDC screenDc = GetDC(nullptr);
    if (!screenDc) {
        qWarning() << "[win] edge probe: GetDC(NULL) failed";
        return;
    }
    int skipped = 0;
    const auto sample = [screenDc, &screenBounds, &skipped](int x, int y) {
        return sampleScreenPixel(screenDc, x, y, screenBounds, &skipped);
    };
    QHash<QString, int> histogram;
    const auto note = [&histogram](const QString &color) {
        if (color.startsWith(QLatin1Char('#')))
            histogram[color] += 1;
    };

    // Sample each edge at quarter, middle and three-quarter positions.
    const int xs[3] = {windowRect.left + width / 4, windowRect.left + (width - 1) / 2,
                       windowRect.right - 1 - width / 4};
    const int ys[3] = {windowRect.top + height / 4, windowRect.top + (height - 1) / 2,
                       windowRect.bottom - 1 - height / 4};

    qInfo().nospace() << "[win] edge probe background="
                      << widget->palette().color(QPalette::Window).name()
                      << " screen=(" << screenBounds.left << "," << screenBounds.top << ")-("
                      << screenBounds.right << "," << screenBounds.bottom << ")";

    QString top = QStringLiteral("[win] edge probe top: yOut=%1 yOn=%2 yIn=%3")
                      .arg(windowRect.top - 1)
                      .arg(windowRect.top)
                      .arg(windowRect.top + 1);
    QString bottom = QStringLiteral("[win] edge probe bottom: yIn=%1 yOn=%2 yOut=%3")
                         .arg(windowRect.bottom - 2)
                         .arg(windowRect.bottom - 1)
                         .arg(windowRect.bottom);
    QString left = QStringLiteral("[win] edge probe left: xOut=%1 xOn=%2 xIn=%3")
                       .arg(windowRect.left - 1)
                       .arg(windowRect.left)
                       .arg(windowRect.left + 1);
    QString right = QStringLiteral("[win] edge probe right: xIn=%1 xOn=%2 xOut=%3")
                        .arg(windowRect.right - 2)
                        .arg(windowRect.right - 1)
                        .arg(windowRect.right);

    for (int i = 0; i < 3; ++i) {
        const int x = xs[i];
        const QString topOut = sample(x, windowRect.top - 1);
        const QString topOn = sample(x, windowRect.top);
        const QString topIn = sample(x, windowRect.top + 1);
        note(topOut);
        note(topOn);
        note(topIn);
        top += QStringLiteral(" | x=%1 out=%2 on=%3 in=%4").arg(x).arg(topOut, topOn, topIn);

        const QString bottomIn = sample(x, windowRect.bottom - 2);
        const QString bottomOn = sample(x, windowRect.bottom - 1);
        const QString bottomOut = sample(x, windowRect.bottom);
        note(bottomIn);
        note(bottomOn);
        note(bottomOut);
        bottom += QStringLiteral(" | x=%1 in=%2 on=%3 out=%4")
                      .arg(x)
                      .arg(bottomIn, bottomOn, bottomOut);

        const int y = ys[i];
        const QString leftOut = sample(windowRect.left - 1, y);
        const QString leftOn = sample(windowRect.left, y);
        const QString leftIn = sample(windowRect.left + 1, y);
        note(leftOut);
        note(leftOn);
        note(leftIn);
        left += QStringLiteral(" | y=%1 out=%2 on=%3 in=%4")
                    .arg(y)
                    .arg(leftOut, leftOn, leftIn);

        const QString rightIn = sample(windowRect.right - 2, y);
        const QString rightOn = sample(windowRect.right - 1, y);
        const QString rightOut = sample(windowRect.right, y);
        note(rightIn);
        note(rightOn);
        note(rightOut);
        right += QStringLiteral(" | y=%1 in=%2 on=%3 out=%4")
                     .arg(y)
                     .arg(rightIn, rightOn, rightOut);
    }

    qInfo().nospace() << top;
    qInfo().nospace() << bottom;
    qInfo().nospace() << left;
    qInfo().nospace() << right;

    QList<QPair<int, QString>> ranked;
    for (auto it = histogram.cbegin(); it != histogram.cend(); ++it)
        ranked.append({it.value(), it.key()});
    std::sort(ranked.begin(), ranked.end(),
              [](const QPair<int, QString> &a, const QPair<int, QString> &b) {
                  return a.first != b.first ? a.first > b.first : a.second < b.second;
              });
    QStringList parts;
    for (const auto &entry : ranked)
        parts << QStringLiteral("%1 x%2").arg(entry.second).arg(entry.first);
    qInfo().nospace() << "[win] edge probe histogram: " << parts.join(QStringLiteral(", "))
                      << " (skipped=" << skipped << ")";

    ReleaseDC(nullptr, screenDc);
}
} // namespace
#endif

FramelessTitleBar::FramelessTitleBar(QWidget *window, Mode mode, QWidget *leftContent)
    : QWidget(window), m_window(window), m_mode(mode) {
    setObjectName(QStringLiteral("titleBar"));
    setFixedHeight(40);
    m_layout = new QHBoxLayout(this);
    m_layout->setContentsMargins(10, 0, 0, 0);
    m_layout->setSpacing(8);
    if (mode != Mode::Window) {
        auto *caption = new QLabel(window->windowTitle(), this);
        caption->setObjectName(QStringLiteral("titleText"));
        caption->setTextFormat(Qt::PlainText);
        caption->setAttribute(Qt::WA_TransparentForMouseEvents);
        connect(window, &QWidget::windowTitleChanged, caption, &QLabel::setText);
        leftContent = caption;
    }
    if (leftContent)
        m_layout->addWidget(leftContent);
    m_layout->addStretch();

    const auto makeButton = [this](const QString &name) {
        auto *button = new QPushButton(this);
        button->setObjectName(name);
        button->setIconSize(QSize(13, 13));
        button->setCursor(Qt::ArrowCursor);
        button->setFixedSize(46, 32);
        button->setFocusPolicy(Qt::NoFocus);
        button->setAutoDefault(false);
        m_layout->addWidget(button);
        return button;
    };
    if (mode == Mode::Window) {
        m_minimizeButton = makeButton(QStringLiteral("titleButton"));
        AppStyle::bindColorIcon(m_minimizeButton, QStringLiteral("minimize"), QColor(0x3c, 0x40, 0x48), 13);
        connect(m_minimizeButton, &QPushButton::clicked, window, &QWidget::showMinimized);
        m_maximizeButton = makeButton(QStringLiteral("titleButton"));
        connect(m_maximizeButton, &QPushButton::clicked, this, &FramelessTitleBar::toggleMaximize);
        updateMaximizeIcon();
    }
    m_closeButton = makeButton(QStringLiteral("titleButtonClose"));
    if (mode != Mode::Window) {
        I18n::bind(m_closeButton, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "关闭窗口"));
        I18n::bind(m_closeButton, &QWidget::setAccessibleName, QT_TRANSLATE_NOOP("NyaDesk", "关闭窗口"));
    }
    connect(m_closeButton, &QPushButton::clicked, window, &QWidget::close);
    m_closeButton->installEventFilter(this);
    updateCloseIcon(false);
    connect(Preferences::instance(), &Preferences::themeChanged, this, [this] {
        updateCloseIcon(m_closeButton->underMouse());
        updateMaximizeIcon();
    });
    window->installEventFilter(this);
#ifdef Q_OS_WIN
    // Scope native handling to this dialog's HWND. This also works on Qt's
    // own QMessageBox instances, which cannot forward a nativeEvent override.
    if (mode != Mode::Window)
        qApp->installNativeEventFilter(this);
#endif
}

void FramelessTitleBar::addAction(QWidget *action) {
    const int index = m_layout->indexOf(m_minimizeButton ? m_minimizeButton : m_closeButton);
    m_layout->insertWidget(index, action);
}

void FramelessTitleBar::toggleMaximize() {
    if (m_window->isMaximized())
        m_window->showNormal();
    else
        m_window->showMaximized();
}

void FramelessTitleBar::updateMaximizeIcon() {
    if (m_maximizeButton) {
        m_maximizeButton->setIcon(Icons::icon(
            m_window->isMaximized() ? QStringLiteral("restore") : QStringLiteral("maximize"),
            QColor(0x3c, 0x40, 0x48), 13));
    }
}

void FramelessTitleBar::updateCloseIcon(bool hovered) {
    m_closeButton->setIcon(Icons::icon(QStringLiteral("close"),
                                      hovered ? QColor(Qt::white) : QColor(0x3c, 0x40, 0x48), 13));
}

bool FramelessTitleBar::eventFilter(QObject *watched, QEvent *event) {
    if (watched == m_closeButton) {
        if (event->type() == QEvent::Enter)
            updateCloseIcon(true);
        else if (event->type() == QEvent::Leave)
            updateCloseIcon(false);
    } else if (watched == m_window) {
        if (event->type() == QEvent::WindowStateChange)
            updateMaximizeIcon();
#ifdef Q_OS_WIN
        if (m_mode != Mode::Window) {
            const auto hwnd = reinterpret_cast<HWND>(m_window->internalWinId());
            if (hwnd && event->type() == QEvent::Show) {
                const LONG_PTR style = GetWindowLongPtrW(hwnd, GWL_STYLE);
                const LONG_PTR frameStyle = (style & ~WS_POPUP) | WS_THICKFRAME;
                if (style != frameStyle) {
                    // Keep DWM's shadow/rounding, but let the native hit test
                    // below choose which dialogs may actually be resized.
                    SetWindowLongPtrW(hwnd, GWL_STYLE, frameStyle);
                    SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                                     SWP_NOACTIVATE | SWP_FRAMECHANGED);
                    if (m_mode == Mode::CompactDialog) {
                        if (HMENU menu = GetSystemMenu(hwnd, FALSE))
                            EnableMenuItem(menu, SC_SIZE, MF_BYCOMMAND | MF_GRAYED);
                    }
                }
                applyDwmFrameAttributes(hwnd, false);
                // Reapply after Qt finishes showing the window and setting its geometry.
                QTimer::singleShot(0, this, [this] {
                    if (const auto handle = reinterpret_cast<HWND>(m_window->internalWinId()))
                        applyDwmFrameAttributes(handle, false);
                });
            } else if (hwnd && m_window->isVisible() &&
                       (event->type() == QEvent::ActivationChange ||
                        event->type() == QEvent::WindowStateChange)) {
                applyDwmFrameAttributes(hwnd, false);
            }
        }
#endif
    }
    return QWidget::eventFilter(watched, event);
}

void FramelessTitleBar::mousePressEvent(QMouseEvent *event) {
    if (event->button() != Qt::LeftButton) {
        QWidget::mousePressEvent(event);
        return;
    }
    if (m_mode != Mode::Window) {
        // On Windows the caption will normally be handled by WM_NCHITTEST.
        if (auto *handle = m_window->windowHandle(); handle && handle->startSystemMove())
            return;
    }
    m_dragging = true;
    m_dragOffset = event->globalPosition().toPoint() - m_window->pos();
}

void FramelessTitleBar::mouseMoveEvent(QMouseEvent *event) {
    if (m_dragging && (event->buttons() & Qt::LeftButton)) {
        if (m_mode == Mode::Window && m_window->isMaximized())
            m_window->showNormal();
        m_window->move(event->globalPosition().toPoint() - m_dragOffset);
    }
}

void FramelessTitleBar::mouseReleaseEvent(QMouseEvent *event) {
    m_dragging = false;
    QWidget::mouseReleaseEvent(event);
}

void FramelessTitleBar::mouseDoubleClickEvent(QMouseEvent *event) {
    if (m_mode == Mode::Window && event->button() == Qt::LeftButton)
        toggleMaximize();
    else
        QWidget::mouseDoubleClickEvent(event);
}

bool FramelessTitleBar::nativeEventFilter(const QByteArray &eventType, void *message,
                                         qintptr *result) {
#ifdef Q_OS_WIN
    if (eventType == "windows_generic_MSG") {
        const auto *msg = static_cast<const MSG *>(message);
        if (!msg->hwnd || msg->hwnd != reinterpret_cast<HWND>(m_window->internalWinId()))
            return false;
        switch (msg->message) {
        case WM_NCCALCSIZE:
            *result = 0;
            return true;
        case WM_NCACTIVATE:
            if (!IsIconic(msg->hwnd)) {
                *result = DefWindowProcW(msg->hwnd, WM_NCACTIVATE, msg->wParam, -1);
                return true;
            }
            break;
        case WM_SYSCOMMAND:
            if (m_mode == Mode::CompactDialog && (msg->wParam & 0xfff0) == SC_SIZE) {
                *result = 0;
                return true;
            }
            break;
        case WM_NCHITTEST: {
            const int hit = m_mode == Mode::ResizableDialog && !m_window->isMaximized()
                                ? resizeHit(m_window, msg->hwnd, msg->lParam) : HTCLIENT;
            // Convert native pixels in this HWND to Qt widget coordinates;
            // this also handles secondary monitors with different scaling.
            POINT point{GET_X_LPARAM(msg->lParam), GET_Y_LPARAM(msg->lParam)};
            if (hit == HTCLIENT && isVisible() && ScreenToClient(msg->hwnd, &point)) {
                const qreal dpr = m_window->devicePixelRatioF();
                const QPoint local = mapFrom(m_window, QPoint(qFloor(point.x / dpr), qFloor(point.y / dpr)));
                if (rect().contains(local) && !childAt(local)) {
                    *result = HTCAPTION;
                    return true;
                }
            }
            *result = hit;
            return true;
        }
        default:
            break;
        }
    }
#else
    Q_UNUSED(eventType);
    Q_UNUSED(message);
    Q_UNUSED(result);
#endif
    return false;
}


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

    m_titleBar = new FramelessTitleBar(this, FramelessTitleBar::Mode::Window, leftContent);
    layout->addWidget(m_titleBar);
    if (content) {
        content->setParent(root);
        layout->addWidget(content, 1);
    }
    setCentralWidget(root);
}

void FramelessWindow::addTitleAction(QWidget *action) {
    if (m_titleBar)
        m_titleBar->addAction(action);
}

void FramelessWindow::setTitleBarVisible(bool visible) {
    if (m_titleBar)
        m_titleBar->setVisible(visible);
}

void FramelessWindow::changeEvent(QEvent *event) {
#ifdef Q_OS_WIN
    // Maximising/restoring rebuilds the DWM frame. Activation changes also
    // make DWM choose its active/inactive border, so reapply COLOR_NONE for
    // both transitions to keep the frame invisible after the window loses focus.
    if (m_dwmRounded && (event->type() == QEvent::WindowStateChange ||
                         event->type() == QEvent::ActivationChange)) {
        applyDwmFrameAttributes(reinterpret_cast<HWND>(winId()));
    }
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
        // Diagnostics only: read the frame state back once DWM has rebuilt
        // it, then sample the screen pixels along the window edges.
        QTimer::singleShot(300, this, [this] {
            const HWND handle = reinterpret_cast<HWND>(winId());
            logWindowGeometry(handle, this);
            logDwmAttributeState(handle);
        });
        QTimer::singleShot(500, this, [this] {
            logEdgeProbe(reinterpret_cast<HWND>(winId()), this);
        });
        if (!m_nativeFilter) {
            m_nativeFilter = new FramelessNativeFilter(hwnd);
            qApp->installNativeEventFilter(m_nativeFilter);
        }
    }
#endif
}

bool FramelessWindow::nativeEvent(const QByteArray &eventType, void *message,
                                  qintptr *result) {
#ifdef Q_OS_WIN
    if (eventType == "windows_generic_MSG") {
        auto *msg = static_cast<MSG *>(message);
        if (msg->message == WM_NCACTIVATE && !IsIconic(msg->hwnd)) {
            // Win32 can draw a classic WS_THICKFRAME on activation even when
            // DWM's outline is hidden. Update the active state without painting
            // over our custom frame. Leave minimized windows on the default path.
            *result = DefWindowProcW(msg->hwnd, WM_NCACTIVATE, msg->wParam, -1);
            return true;
        }
        // Trace first, then handle exactly as before.
        switch (msg->message) {
        case WM_NCCALCSIZE:
            logNativeMessageOnce(
                MsgOrigin::Widget, msg->message,
                QStringLiteral("wParam=%1").arg(
                    msg->wParam == TRUE ? QStringLiteral("TRUE") : QStringLiteral("FALSE")));
            break;
        case WM_GETMINMAXINFO:
            logNativeMessageOnce(MsgOrigin::Widget, msg->message, QString());
            break;
        case WM_DWMCOMPOSITIONCHANGED:
            logNativeMessageOnce(MsgOrigin::Widget, msg->message, QString());
            break;
        case WM_DPICHANGED:
            logDpiChanged(MsgOrigin::Widget, msg->message, msg->wParam, msg->lParam);
            break;
        case WM_SETTINGCHANGE:
            logNativeMessageOnce(
                MsgOrigin::Widget, msg->message,
                QStringLiteral("wParam=%1").arg(static_cast<qulonglong>(msg->wParam)));
            break;
        default:
            // WM_NCHITTEST is logged inside its handler, with the hit result.
            break;
        }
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
            const int hit = resizeHit(this, msg->hwnd, msg->lParam);
            logNativeMessageOnce(MsgOrigin::Widget, WM_NCHITTEST,
                                 QStringLiteral("hit=%1").arg(QString::fromLatin1(resizeHitName(hit))));
            if (hit != HTCLIENT) {
                *result = hit;
                return true;
            }
        }
    }
#endif
    return QMainWindow::nativeEvent(eventType, message, result);
}
