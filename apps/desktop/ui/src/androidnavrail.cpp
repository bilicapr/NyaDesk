#include "androidnavrail.h"

#include "icons.h"
#include "preferences.h"

#include <QColor>
#include <QToolButton>
#include <QVBoxLayout>

namespace {

constexpr int kButtonSize = 38;
constexpr int kRailMargin = 6;
constexpr int kRailInset = 10;
constexpr int kRailSpacing = 6;

QColor iconColor() { return QColor(0xe6, 0xed, 0xf3); }

} // namespace

AndroidNavRail::AndroidNavRail(QWidget *parent) : QWidget(parent) {
    setObjectName(QStringLiteral("androidNavRail"));
    setAttribute(Qt::WA_StyledBackground, true);
    setStyleSheet(QStringLiteral(
        "QWidget#androidNavRail{background:rgba(16,20,28,190);border:1px solid rgba(255,255,255,0.10);"
        "border-radius:22px;}"
        "QToolButton{background:rgba(255,255,255,0.08);border:none;border-radius:19px;padding:0;}"
        "QToolButton:hover{background:rgba(255,255,255,0.20);}"
        "QToolButton:pressed{background:rgba(255,255,255,0.32);}"
        "QToolButton:disabled{background:rgba(255,255,255,0.02);}"));

    m_layout = new QVBoxLayout(this);
    m_layout->setContentsMargins(kRailMargin, kRailMargin, kRailMargin, kRailMargin);
    m_layout->setSpacing(kRailSpacing);

    m_collapseButton = new QToolButton(this);
    m_collapseButton->setFixedSize(kButtonSize, kButtonSize);
    m_collapseButton->setIconSize(QSize(18, 18));
    m_collapseButton->setCursor(Qt::PointingHandCursor);
    m_collapseButton->setFocusPolicy(Qt::NoFocus);
    connect(m_collapseButton, &QToolButton::clicked, this, [this] {
        setExpanded(!m_expanded);
    });
    m_layout->addWidget(m_collapseButton);

    m_navButtons.append(addButton(QStringLiteral("arrow-left"),
                                  QT_TRANSLATE_NOOP("NyaDesk", "返回"),
                                  {0x29}));
    m_navButtons.append(addButton(QStringLiteral("home"),
                                  QT_TRANSLATE_NOOP("NyaDesk", "主页"),
                                  {0x4A}));
    m_navButtons.append(addButton(QStringLiteral("recents"),
                                  QT_TRANSLATE_NOOP("NyaDesk", "最近任务"),
                                  {0xE2, 0x2B}));
    // Android host maps LOCK_SCREEN to Meta+L (HidKeyMap::HID_LEFT_META + HID_L).
    m_navButtons.append(addButton(QStringLiteral("lock"),
                                  QT_TRANSLATE_NOOP("NyaDesk", "锁屏"),
                                  {0xE3, 0x0F}));

    m_fullscreenButton = new QToolButton(this);
    m_fullscreenButton->setFixedSize(kButtonSize, kButtonSize);
    m_fullscreenButton->setIconSize(QSize(18, 18));
    m_fullscreenButton->setCursor(Qt::PointingHandCursor);
    m_fullscreenButton->setFocusPolicy(Qt::NoFocus);
    connect(m_fullscreenButton, &QToolButton::clicked, this,
            &AndroidNavRail::fullscreenRequested);
    m_layout->addWidget(m_fullscreenButton);

    I18n::update(this, [this] {
        updateCollapseButton();
        updateFullscreenButton();
    });
    applyExpandedState();
}

QToolButton *AndroidNavRail::addButton(const QString &iconName, const char *tooltip,
                                       const QList<quint16> &codes) {
    auto *button = new QToolButton(this);
    button->setFixedSize(kButtonSize, kButtonSize);
    button->setIcon(Icons::icon(iconName, iconColor(), 18));
    button->setIconSize(QSize(18, 18));
    button->setCursor(Qt::PointingHandCursor);
    button->setFocusPolicy(Qt::NoFocus);
    I18n::bind(button, &QWidget::setToolTip, tooltip);
    connect(button, &QToolButton::clicked, this, [this, codes] {
        emit navKeysRequested(codes);
    });
    m_layout->addWidget(button);
    return button;
}

void AndroidNavRail::setControlEnabled(bool enabled) {
    if (m_controlEnabled == enabled)
        return;
    m_controlEnabled = enabled;
    for (QToolButton *button : m_navButtons)
        button->setEnabled(enabled);
}

void AndroidNavRail::setFullscreen(bool fullscreen) {
    if (m_fullscreen == fullscreen)
        return;
    m_fullscreen = fullscreen;
    updateFullscreenButton();
}

void AndroidNavRail::setExpanded(bool expanded) {
    if (m_expanded == expanded)
        return;
    m_expanded = expanded;
    applyExpandedState();
}

void AndroidNavRail::updateCollapseButton() {
    if (!m_collapseButton)
        return;
    m_collapseButton->setIcon(Icons::icon(
        m_expanded ? QStringLiteral("chevron-right") : QStringLiteral("chevron-left"),
        iconColor(), 18));
    m_collapseButton->setToolTip(
        m_expanded ? I18n::tr("收起安卓导航") : I18n::tr("展开安卓导航"));
}

void AndroidNavRail::updateFullscreenButton() {
    if (!m_fullscreenButton)
        return;
    m_fullscreenButton->setIcon(Icons::icon(
        m_fullscreen ? QStringLiteral("exit-fullscreen") : QStringLiteral("fullscreen"),
        iconColor(), 18));
    m_fullscreenButton->setToolTip(m_fullscreen ? I18n::tr("退出全屏")
                                                : I18n::tr("进入全屏"));
}

void AndroidNavRail::applyExpandedState() {
    for (QToolButton *button : m_navButtons)
        button->setVisible(m_expanded);
    if (m_fullscreenButton)
        m_fullscreenButton->setVisible(m_expanded);
    updateCollapseButton();
    adjustSize();
    placeInHost();
}

void AndroidNavRail::placeInHost() {
    QWidget *host = parentWidget();
    if (!host)
        return;
    adjustSize();
    // Anchor to the host client area, not the video rectangle: depending on the
    // scale mode the picture can leave black bars, but the rail must always sit
    // inside the window, flush with its right edge.
    const QRect area = host->rect();
    const int x = area.width() - width() - kRailInset;
    const int y = (area.height() - height()) / 2;
    const int maxX = qMax(0, area.width() - width());
    const int maxY = qMax(0, area.height() - height());
    move(qBound(0, x, maxX), qBound(0, y, maxY));
}
