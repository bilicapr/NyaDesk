#include "controlcenter.h"

#include <QApplication>
#include <QColor>
#include <QHBoxLayout>
#include <QLabel>
#include <QMouseEvent>
#include <QPushButton>
#include <QScreen>
#include <QSlider>
#include <QVBoxLayout>
#include <QWidgetAction>

#include "icons.h"

namespace {

QString menuStyleSheet() {
    return QStringLiteral(R"(
QMenu {
    background: #ffffff;
    border: 1px solid #e4e7ed;
    border-radius: 10px;
    padding: 6px 4px;
    color: #1f2329;
    font-size: 13px;
}
QMenu::item {
    padding: 8px 24px 8px 12px;
    margin: 1px 4px;
    border-radius: 8px;
    min-width: 170px;
    color: #1f2329;
}
QMenu::icon {
    padding-left: 10px;
}
QMenu::item:selected {
    background: #eef2f7;
    color: #1f2329;
}
QMenu::item:disabled {
    color: #9aa0a8;
    background: transparent;
}
QMenu::separator {
    height: 1px;
    background: #eef0f4;
    margin: 5px 12px;
}
QMenu::right-arrow {
    width: 10px;
    height: 10px;
    right: 10px;
}
)");
}

// Custom clickable menu row supporting an SVG icon, title, subtitle, and shortcut.
class RichMenuRow : public QWidget {
public:
    RichMenuRow(const QString &iconName, const QString &title, const QString &subtitle,
                const QString &shortcut, bool active, bool danger, QWidget *parent = nullptr)
        : QWidget(parent) {
        setAttribute(Qt::WA_Hover);
        setCursor(Qt::PointingHandCursor);
        auto *root = new QHBoxLayout(this);
        root->setContentsMargins(10, subtitle.isEmpty() ? 7 : 8, 12, subtitle.isEmpty() ? 7 : 8);
        root->setSpacing(8);

        auto *iconLbl = new QLabel(this);
        iconLbl->setFixedSize(16, 16);
        iconLbl->setAlignment(Qt::AlignCenter);
        iconLbl->setStyleSheet(QStringLiteral("background:transparent;"));
        if (!iconName.isEmpty()) {
            const QColor col = danger ? QColor(0xe5, 0x39, 0x35)
                                      : (active ? QColor(0x2b, 0x6c, 0xf7)
                                                : QColor(0x4e, 0x59, 0x69));
            const int sz = (iconName == QLatin1String("dot")) ? 10 : 15;
            iconLbl->setPixmap(Icons::pixmap(iconName, col, sz));
        }
        root->addWidget(iconLbl, 0, subtitle.isEmpty() ? Qt::AlignVCenter : Qt::AlignTop);

        auto *textCol = new QVBoxLayout();
        textCol->setContentsMargins(0, 0, 0, 0);
        textCol->setSpacing(2);

        auto *titleRow = new QHBoxLayout();
        titleRow->setContentsMargins(0, 0, 0, 0);
        titleRow->setSpacing(12);
        auto *lblTitle = new QLabel(title, this);
        lblTitle->setStyleSheet(QStringLiteral("background:transparent;color:%1;font-size:13px;font-weight:%2;")
                                    .arg(danger ? QStringLiteral("#e53935")
                                                : QStringLiteral("#1f2329"),
                                         active ? QStringLiteral("600")
                                                : QStringLiteral("400")));
        titleRow->addWidget(lblTitle);
        titleRow->addStretch();
        if (!shortcut.isEmpty()) {
            auto *lblSc = new QLabel(shortcut, this);
            lblSc->setStyleSheet(QStringLiteral("background:transparent;color:#9aa0a8;font-size:11px;"));
            titleRow->addWidget(lblSc);
        }
        textCol->addLayout(titleRow);

        if (!subtitle.isEmpty()) {
            auto *lblSub = new QLabel(subtitle, this);
            lblSub->setWordWrap(true);
            lblSub->setMaximumWidth(215);
            lblSub->setStyleSheet(QStringLiteral("background:transparent;color:#8a919c;font-size:11px;"));
            textCol->addWidget(lblSub);
        }
        root->addLayout(textCol, 1);

        setMinimumWidth(subtitle.isEmpty() ? 204 : 256);
    }

protected:
    void enterEvent(QEnterEvent *) override {
        setStyleSheet(QStringLiteral("RichMenuRow { background:#eef2f7; border-radius:8px; }"));
    }
    void leaveEvent(QEvent *) override {
        setStyleSheet(QStringLiteral("RichMenuRow { background:transparent; }"));
    }
};

} // namespace

ControlCenterMenu::ControlCenterMenu(QWidget *parent) : QMenu(parent) {
    setWindowFlags(windowFlags() | Qt::FramelessWindowHint | Qt::NoDropShadowWindowHint);
    setAttribute(Qt::WA_TranslucentBackground, false);
    setStyleSheet(menuStyleSheet());
    rebuild();
}

void ControlCenterMenu::setState(const ControlCenterState &state) {
    m_state = state;
    m_dirty = true;
    if (isVisible())
        rebuild();
}

void ControlCenterMenu::popupBelow(QWidget *anchor) {
    if (!anchor)
        return;
    if (m_dirty)
        rebuild();
    adjustSize();
    const QPoint bottomRight = anchor->mapToGlobal(QPoint(anchor->width(), anchor->height() + 4));
    int x = bottomRight.x() - width();
    int y = bottomRight.y();
    if (QScreen *scr = anchor->screen()) {
        const QRect avail = scr->availableGeometry();
        x = qBound(avail.left() + 6, x, avail.right() - width() - 6);
        if (y + height() > avail.bottom() - 6)
            y = anchor->mapToGlobal(QPoint(0, 0)).y() - height() - 4;
    }
    popup(QPoint(x, y));
}

QMenu *ControlCenterMenu::createStyledSubmenu(const QString &iconName, const QString &title,
                                              QMenu *parentMenu) {
    auto *sub = new QMenu(title, parentMenu);
    sub->setStyleSheet(menuStyleSheet());
    if (!iconName.isEmpty())
        sub->setIcon(Icons::icon(iconName, QColor(0x4e, 0x59, 0x69), 15));
    parentMenu->addMenu(sub);
    return sub;
}

QAction *ControlCenterMenu::addRichItem(QMenu *menu, const QString &iconName, const QString &title,
                                        const QString &subtitle, const QString &shortcut,
                                        bool active, bool danger) {
    auto *wa = new QWidgetAction(menu);
    auto *row = new RichMenuRow(iconName, title, subtitle, shortcut, active, danger, menu);
    wa->setDefaultWidget(row);
    menu->addAction(wa);
    return wa;
}

void ControlCenterMenu::addSectionHeader(QMenu *menu, const QString &text) {
    auto *wa = new QWidgetAction(menu);
    auto *lbl = new QLabel(text, menu);
    lbl->setContentsMargins(14, 6, 12, 2);
    lbl->setStyleSheet(QStringLiteral("background:transparent;color:#8a919c;font-size:12px;font-weight:600;"));
    wa->setDefaultWidget(lbl);
    wa->setEnabled(false);
    menu->addAction(wa);
}

void ControlCenterMenu::rebuild() {
    m_dirty = false;
    clear();

    // 1. 当前屏幕 submenu
    QString currentScreenLabel = QStringLiteral("显示器 %1").arg(m_state.currentScreen + 1);
    for (const auto &m : m_state.monitors) {
        if (m.index == m_state.currentScreen) {
            currentScreenLabel = m.primary
                                     ? QStringLiteral("主屏幕 %1").arg(m.index + 1)
                                     : QStringLiteral("显示器 %1").arg(m.index + 1);
            break;
        }
    }
    QMenu *screenMenu = createStyledSubmenu(QStringLiteral("monitor"), currentScreenLabel, this);
    if (m_state.monitors.isEmpty()) {
        auto *a = addRichItem(screenMenu, QStringLiteral("dot"), QStringLiteral("主屏幕 1"),
                              QString(), QString(), true);
        connect(a, &QAction::triggered, this, [this] { emit screenSelected(0); });
    } else {
        for (const auto &m : m_state.monitors) {
            const bool sel = (m.index == m_state.currentScreen);
            const QString label = m.primary
                                      ? QStringLiteral("主屏幕 %1 (%2x%3)").arg(m.index + 1).arg(m.width).arg(m.height)
                                      : QStringLiteral("显示器 %1 (%2x%3)").arg(m.index + 1).arg(m.width).arg(m.height);
            auto *a = addRichItem(screenMenu, sel ? QStringLiteral("dot") : QString(), label,
                                  QString(), QString(), sel);
            const int idx = m.index;
            connect(a, &QAction::triggered, this, [this, idx] { emit screenSelected(idx); });
        }
    }

    // 2. 切换下一个屏幕
    auto *nextScr = addRichItem(this, QStringLiteral("refresh"), QStringLiteral("切换下一个屏幕"),
                                QString(), QStringLiteral("Ctrl+Alt+Right"));
    connect(nextScr, &QAction::triggered, this, &ControlCenterMenu::nextScreenRequested);

    // 3. 画质 submenu
    QMenu *qualityMenu = createStyledSubmenu(QStringLiteral("sparkles"), QStringLiteral("画质"), this);
    struct PresetDef {
        const char *id;
        const char *label;
        const char *res;
        int kbps;
    };
    const PresetDef presets[] = {
        {"auto", "自动 (高清)", "auto", 8000},
        {"30m", "原画 30M", "native", 30000},
        {"14m", "超清 14M", "1080p", 14000},
        {"8m", "高清 8M", "1080p", 8000},
        {"4m", "流畅 4M", "720p", 4000},
    };
    for (const auto &p : presets) {
        const QString id = QString::fromLatin1(p.id);
        const bool sel = (m_state.qualityPreset == id);
        auto *a = addRichItem(qualityMenu, sel ? QStringLiteral("dot") : QString(),
                              QString::fromUtf8(p.label), QString(), QString(), sel);
        const QString res = QString::fromLatin1(p.res);
        const int kbps = p.kbps;
        connect(a, &QAction::triggered, this, [this, id, res, kbps] {
            emit qualityChanged(id, res, m_state.fps, kbps, m_state.codec);
        });
    }

    // 自定义分辨率 submenu
    QMenu *customResMenu =
        createStyledSubmenu(QStringLiteral("layout"), QStringLiteral("自定义分辨率"), qualityMenu);
    const QPair<QString, QString> resList[] = {
        {QStringLiteral("auto"), QStringLiteral("智能 1080P (自动)")},
        {QStringLiteral("native"), QStringLiteral("原生分辨率 (2K/4K)")},
        {QStringLiteral("1080p"), QStringLiteral("1080P (1920x1080)")},
        {QStringLiteral("720p"), QStringLiteral("720P (1280x720 · 高帧率)")},
        {QStringLiteral("540p"), QStringLiteral("540P (960x540 · 极速)")},
    };
    for (const auto &r : resList) {
        const bool sel = (m_state.resolution == r.first);
        auto *a = addRichItem(customResMenu, sel ? QStringLiteral("dot") : QString(),
                              r.second, QString(), QString(), sel);
        const QString resVal = r.first;
        connect(a, &QAction::triggered, this, [this, resVal] {
            emit qualityChanged(QStringLiteral("custom"), resVal, m_state.fps,
                                m_state.bitrateKbps, m_state.codec);
        });
    }

    qualityMenu->addSeparator();
    for (const int fps : {144, 90, 60, 30}) {
        const bool sel = (m_state.fps == fps);
        auto *a = addRichItem(qualityMenu, sel ? QStringLiteral("dot") : QString(),
                              QStringLiteral("%1 帧").arg(fps), QString(), QString(), sel);
        connect(a, &QAction::triggered, this, [this, fps] {
            emit qualityChanged(m_state.qualityPreset, m_state.resolution, fps,
                                m_state.bitrateKbps, m_state.codec);
        });
    }

    qualityMenu->addSeparator();
    const QPair<QString, QString> codecs[] = {
        {QStringLiteral("hevc"), QStringLiteral("H.265 (HEVC · 高画质省带宽)")},
        {QStringLiteral("h264"), QStringLiteral("H.264 (低延迟通用)")},
    };
    for (const auto &c : codecs) {
        const bool sel = (m_state.codec == c.first);
        auto *a = addRichItem(qualityMenu, sel ? QStringLiteral("dot") : QString(),
                              c.second, QString(), QString(), sel);
        const QString codecVal = c.first;
        connect(a, &QAction::triggered, this, [this, codecVal] {
            emit qualityChanged(m_state.qualityPreset, m_state.resolution, m_state.fps,
                                m_state.bitrateKbps, codecVal);
        });
    }

    // 4. 窗口 submenu
    QMenu *winMenu = createStyledSubmenu(QStringLiteral("layout"), QStringLiteral("窗口"), this);
    {
        const bool fit = (m_state.scaleMode == RemoteView::ScaleMode::Fit);
        auto *aFit = addRichItem(winMenu, fit ? QStringLiteral("dot") : QString(),
                                 QStringLiteral("自适应"), QString(), QString(), fit);
        connect(aFit, &QAction::triggered, this, [this] {
            emit scaleModeChanged(RemoteView::ScaleMode::Fit);
        });
        auto *a11 = addRichItem(winMenu, !fit ? QStringLiteral("dot") : QString(),
                                QStringLiteral("实际大小 1:1"), QString(), QString(), !fit);
        connect(a11, &QAction::triggered, this, [this] {
            emit scaleModeChanged(RemoteView::ScaleMode::ActualSize);
        });
        auto *aVsync = addRichItem(winMenu, m_state.vsync ? QStringLiteral("check") : QString(),
                                   QStringLiteral("垂直同步 (VSync)"),
                                   QStringLiteral("关闭可解锁 90/144fps 并降低显示延迟"),
                                   QString(), m_state.vsync);
        connect(aVsync, &QAction::triggered, this, [this] {
            emit vsyncToggled(!m_state.vsync);
        });
        auto *aMini = addRichItem(winMenu, m_state.miniWindow ? QStringLiteral("check") : QString(),
                                  QStringLiteral("小窗模式"), QString(), QStringLiteral("Ctrl+Alt+U"),
                                  m_state.miniWindow);
        connect(aMini, &QAction::triggered, this, [this] {
            emit miniWindowToggled(!m_state.miniWindow);
        });

        QMenu *opacityMenu =
            createStyledSubmenu(QStringLiteral("sliders"), QStringLiteral("小窗不透明度"), winMenu);
        for (const int pct : {100, 90, 80, 70, 50}) {
            const bool sel = (m_state.miniOpacity == pct);
            auto *a = addRichItem(opacityMenu, sel ? QStringLiteral("dot") : QString(),
                                  QStringLiteral("%1%").arg(pct), QString(), QString(), sel);
            connect(a, &QAction::triggered, this, [this, pct] { emit miniOpacityChanged(pct); });
        }
    }

    // 5. 声音 submenu
    QMenu *audioMenu = createStyledSubmenu(
        m_state.muted ? QStringLiteral("volume-off") : QStringLiteral("volume-on"),
        QStringLiteral("声音"), this);
    {
        auto *wa = new QWidgetAction(audioMenu);
        auto *panel = new QWidget(audioMenu);
        auto *row = new QHBoxLayout(panel);
        row->setContentsMargins(14, 10, 14, 10);
        row->setSpacing(10);

        auto *muteBtn = new QPushButton(panel);
        muteBtn->setFixedSize(26, 26);
        muteBtn->setIconSize(QSize(15, 15));
        muteBtn->setIcon(Icons::icon(
            m_state.muted ? QStringLiteral("volume-off") : QStringLiteral("volume-on"),
            QColor(0x4e, 0x59, 0x69), 15));
        muteBtn->setCursor(Qt::PointingHandCursor);
        muteBtn->setStyleSheet(QStringLiteral("QPushButton{background:transparent;border:none;}"
                                              "QPushButton:hover{background:#eef2f7;border-radius:8px;}"));
        row->addWidget(muteBtn);

        auto *lbl = new QLabel(QStringLiteral("音量"), panel);
        lbl->setStyleSheet(QStringLiteral("background:transparent;color:#1f2329;font-size:13px;"));
        row->addWidget(lbl);

        auto *slider = new QSlider(Qt::Horizontal, panel);
        slider->setRange(0, 100);
        slider->setValue(m_state.muted ? 0 : m_state.volume);
        slider->setFixedWidth(148);
        slider->setStyleSheet(QStringLiteral(
            "QSlider::groove:horizontal{height:4px;background:#dfe4ec;border-radius:2px;}"
            "QSlider::sub-page:horizontal{background:#2b6cf7;border-radius:2px;}"
            "QSlider::handle:horizontal{width:14px;height:14px;margin:-5px 0;border-radius:7px;"
            "background:#ffffff;border:2px solid #2b6cf7;}"));
        row->addWidget(slider);

        auto *pctLabel = new QLabel(QStringLiteral("%1%").arg(slider->value()), panel);
        pctLabel->setFixedWidth(34);
        pctLabel->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
        pctLabel->setStyleSheet(QStringLiteral("background:transparent;color:#6e7781;font-size:12px;"));
        row->addWidget(pctLabel);

        connect(slider, &QSlider::valueChanged, this, [this, pctLabel, muteBtn](int v) {
            pctLabel->setText(QStringLiteral("%1%").arg(v));
            const bool muted = (v == 0);
            muteBtn->setIcon(Icons::icon(
                muted ? QStringLiteral("volume-off") : QStringLiteral("volume-on"),
                QColor(0x4e, 0x59, 0x69), 15));
            emit volumeChanged(v, muted);
        });
        connect(muteBtn, &QPushButton::clicked, this, [this, slider, muteBtn, pctLabel] {
            const bool nowMuted = (slider->value() > 0);
            const int target = nowMuted ? 0 : (m_state.volume > 0 ? m_state.volume : 80);
            slider->setValue(target);
            pctLabel->setText(QStringLiteral("%1%").arg(target));
            muteBtn->setIcon(Icons::icon(
                nowMuted ? QStringLiteral("volume-off") : QStringLiteral("volume-on"),
                QColor(0x4e, 0x59, 0x69), 15));
            emit volumeChanged(target, nowMuted);
        });
        wa->setDefaultWidget(panel);
        audioMenu->addAction(wa);
    }

    // 6. 安全 submenu
    QMenu *secMenu = createStyledSubmenu(QStringLiteral("shield"), QStringLiteral("安全"), this);
    {
        auto *aLockAfter = addRichItem(
            secMenu, m_state.lockOnDisconnect ? QStringLiteral("check") : QString(),
            QStringLiteral("远程结束后，被控端自动锁屏"), QString(), QString(),
            m_state.lockOnDisconnect);
        connect(aLockAfter, &QAction::triggered, this, [this] {
            emit lockOnDisconnectToggled(!m_state.lockOnDisconnect);
        });

        auto *aLockNow = addRichItem(secMenu, QStringLiteral("lock"),
                                     QStringLiteral("立即锁定被控端屏幕"), QString());
        connect(aLockNow, &QAction::triggered, this, &ControlCenterMenu::lockScreenNowRequested);

        auto *aMuteHost = addRichItem(
            secMenu, m_state.muteHost ? QStringLiteral("check") : QString(),
            QStringLiteral("被控端静音运行"),
            QStringLiteral("开启后会将被控端设置为静音，控制端仍能播放声音。"),
            QString(), m_state.muteHost);
        connect(aMuteHost, &QAction::triggered, this, [this] {
            emit muteHostToggled(!m_state.muteHost);
        });

        QMenu *privacyMenu =
            createStyledSubmenu(QStringLiteral("eye-off"), QStringLiteral("被控端防窥模式"), secMenu);
        const bool pOff = (m_state.privacyMode == QLatin1String("off"));
        auto *aPOff = addRichItem(privacyMenu, pOff ? QStringLiteral("dot") : QString(),
                                  QStringLiteral("不启用"), QString(), QString(), pOff);
        connect(aPOff, &QAction::triggered, this, [this] {
            emit privacyModeChanged(QStringLiteral("off"));
        });
        auto *aPMon = addRichItem(privacyMenu, !pOff ? QStringLiteral("dot") : QString(),
                                  QStringLiteral("关闭显示屏"),
                                  QStringLiteral("向被控端发送关闭物理显示器指令以防止旁观。"),
                                  QString(), !pOff);
        connect(aPMon, &QAction::triggered, this, [this] {
            emit privacyModeChanged(QStringLiteral("monitor_off"));
        });
    }

    // 7. 外设 submenu
    QMenu *periMenu = createStyledSubmenu(QStringLiteral("keyboard"), QStringLiteral("外设"), this);
    {
        addSectionHeader(periMenu, QStringLiteral("键盘"));
        auto *aSysKeys = addRichItem(
            periMenu, m_state.sendSystemKeys ? QStringLiteral("check") : QString(),
            QStringLiteral("发送系统快捷键到被控端"),
            QStringLiteral("开启时，系统快捷键（如 Alt+Tab、Win 键）将传给被控端。"),
            QString(), m_state.sendSystemKeys);
        connect(aSysKeys, &QAction::triggered, this, [this] {
            emit sendSystemKeysToggled(!m_state.sendSystemKeys);
        });

        QMenu *comboMenu =
            createStyledSubmenu(QStringLiteral("keyboard"), QStringLiteral("发送快捷组合键"), periMenu);
        auto addCombo = [this, comboMenu](const QString &label, const QList<quint16> &codes) {
            auto *a = addRichItem(comboMenu, QStringLiteral("chevron-right"), label, QString());
            connect(a, &QAction::triggered, this, [this, label, codes] {
                emit keyComboRequested(label, codes);
            });
        };
        addCombo(QStringLiteral("Ctrl + Shift + Esc (任务管理器)"), {0xE0, 0xE1, 0x29});
        addCombo(QStringLiteral("Win + D (显示桌面)"), {0xE3, 0x07});
        addCombo(QStringLiteral("Win + L (锁屏)"), {0xE3, 0x0F});
        addCombo(QStringLiteral("Alt + Tab (切换窗口)"), {0xE2, 0x2B});
        addCombo(QStringLiteral("Win + R (运行)"), {0xE3, 0x15});

        periMenu->addSeparator();
        addSectionHeader(periMenu, QStringLiteral("剪贴板"));
        auto *aClip = addRichItem(
            periMenu, m_state.clipboardSync ? QStringLiteral("check") : QStringLiteral("clipboard"),
            QStringLiteral("双向剪贴板同步"),
            QStringLiteral("自动在主控端与被控端之间同步文本剪贴板。"),
            QString(), m_state.clipboardSync);
        connect(aClip, &QAction::triggered, this, [this] {
            emit clipboardSyncToggled(!m_state.clipboardSync);
        });

        periMenu->addSeparator();
        addSectionHeader(periMenu, QStringLiteral("鼠标"));
        QMenu *mouseMenu =
            createStyledSubmenu(QStringLiteral("mouse"), QStringLiteral("鼠标模式"), periMenu);
        struct MouseOpt {
            RemoteView::MouseMode mode;
            const char *title;
            const char *sub;
        };
        const MouseOpt mopts[] = {
            {RemoteView::MouseMode::Smart, "智能鼠标",
             "自适应软件使用场景，兼顾兼容性与跟手性。"},
            {RemoteView::MouseMode::Remote, "使用被控端鼠标",
             "隐藏本地光标，有更好的兼容性，但受网络延迟影响。"},
            {RemoteView::MouseMode::Local, "使用主控端鼠标",
             "使用本地光标获得极低延迟跟手体验。"},
        };
        for (const auto &opt : mopts) {
            const bool sel = (m_state.mouseMode == opt.mode);
            auto *a = addRichItem(mouseMenu, sel ? QStringLiteral("dot") : QString(),
                                  QString::fromUtf8(opt.title), QString::fromUtf8(opt.sub),
                                  QString(), sel);
            const auto mode = opt.mode;
            connect(a, &QAction::triggered, this, [this, mode] { emit mouseModeChanged(mode); });
        }
    }

    // 8. 工具 submenu
    QMenu *toolsMenu = createStyledSubmenu(QStringLiteral("wrench"), QStringLiteral("工具"), this);
    {
        auto *aShot = addRichItem(toolsMenu, QStringLiteral("camera"),
                                  QStringLiteral("截屏保存"), QStringLiteral("保存当前远控画面为 PNG"));
        connect(aShot, &QAction::triggered, this, &ControlCenterMenu::screenshotRequested);

        auto *aViewOnly = addRichItem(
            toolsMenu, m_state.viewOnly ? QStringLiteral("check") : QStringLiteral("eye"),
            QStringLiteral("启用观看模式"), QString(), QStringLiteral("Alt+Shift+V"),
            m_state.viewOnly);
        connect(aViewOnly, &QAction::triggered, this, [this] {
            emit viewOnlyToggled(!m_state.viewOnly);
        });

        auto *aIdr = addRichItem(toolsMenu, QStringLiteral("refresh"),
                                 QStringLiteral("刷新画面 (请求关键帧)"), QString());
        connect(aIdr, &QAction::triggered, this, &ControlCenterMenu::refreshFrameRequested);
    }

    // 9. 更多 submenu
    QMenu *moreMenu = createStyledSubmenu(QStringLiteral("more"), QStringLiteral("更多"), this);
    {
        auto *aStats = addRichItem(moreMenu, m_state.showStats ? QStringLiteral("check") : QString(),
                                   QStringLiteral("显示网络状态"), QString(), QString(),
                                   m_state.showStats);
        connect(aStats, &QAction::triggered, this, [this] {
            emit showStatsToggled(!m_state.showStats);
        });

        auto *aHideBall = addRichItem(
            moreMenu, m_state.hideFloatBallInFullscreen ? QStringLiteral("check") : QString(),
            QStringLiteral("全屏状态隐藏悬浮球"), QString(), QStringLiteral("Ctrl+Alt+G"),
            m_state.hideFloatBallInFullscreen);
        connect(aHideBall, &QAction::triggered, this, [this] {
            emit hideFloatBallToggled(!m_state.hideFloatBallInFullscreen);
        });

        moreMenu->addSeparator();
        auto *aDebug = addRichItem(moreMenu, QStringLiteral("bug"),
                                   QStringLiteral("打开调试日志与性能诊断"),
                                   QStringLiteral("实时查看帧率、丢帧、编码/解码与网络日志"));
        connect(aDebug, &QAction::triggered, this, &ControlCenterMenu::openDebugLogRequested);
    }

    addSeparator();

    // 10. 全屏 / 退出全屏
    auto *aFs = addRichItem(
        this,
        m_state.fullscreen ? QStringLiteral("exit-fullscreen") : QStringLiteral("fullscreen"),
        m_state.fullscreen ? QStringLiteral("退出全屏") : QStringLiteral("全屏显示"),
        QString(), QStringLiteral("Ctrl+Alt+F"));
    connect(aFs, &QAction::triggered, this, &ControlCenterMenu::toggleFullscreenRequested);

    // 11. 退出远控 (red)
    auto *aExit = addRichItem(this, QStringLiteral("log-out"), QStringLiteral("退出远控"),
                              QString(), QString(), false, true);
    connect(aExit, &QAction::triggered, this, &ControlCenterMenu::disconnectRequested);
}
