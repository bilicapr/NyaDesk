#include "preferences.h"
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
#include "nyadesk_core.h"

namespace {

// Custom clickable menu row supporting an SVG icon, title, subtitle, and shortcut.
class RichMenuRow : public QWidget {
public:
    RichMenuRow(const QString &iconName, const QString &title, const QString &subtitle,
                const QString &shortcut, bool active, bool danger, QWidget *parent = nullptr)
        : QWidget(parent) {
        setObjectName(QStringLiteral("controlMenuRow"));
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
        lblTitle->setObjectName(QStringLiteral("controlMenuTitle"));
        lblTitle->setProperty("active", active);
        lblTitle->setProperty("danger", danger);
        titleRow->addWidget(lblTitle);
        titleRow->addStretch();
        if (!shortcut.isEmpty()) {
            auto *lblSc = new QLabel(shortcut, this);
            lblSc->setObjectName(QStringLiteral("controlMenuHint"));
            titleRow->addWidget(lblSc);
        }
        textCol->addLayout(titleRow);

        if (!subtitle.isEmpty()) {
            auto *lblSub = new QLabel(subtitle, this);
            lblSub->setWordWrap(true);
            lblSub->setMaximumWidth(215);
            lblSub->setObjectName(QStringLiteral("controlMenuHint"));
            textCol->addWidget(lblSub);
        }
        root->addLayout(textCol, 1);

        setMinimumWidth(subtitle.isEmpty() ? 204 : 256);
    }

};

} // namespace

ControlCenterMenu::ControlCenterMenu(QWidget *parent) : QMenu(parent) {
    setWindowFlags(windowFlags() | Qt::FramelessWindowHint | Qt::NoDropShadowWindowHint);
    setAttribute(Qt::WA_TranslucentBackground, false);
    setObjectName(QStringLiteral("controlCenterMenu"));
    I18n::update(this, [this] {
        m_dirty = true;
        if (isVisible())
            rebuild();
    });
    connect(Preferences::instance(), &Preferences::themeChanged, this, [this] {
        m_dirty = true;
        if (isVisible())
            rebuild();
    });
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
    sub->setObjectName(QStringLiteral("controlCenterMenu"));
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
    lbl->setObjectName(QStringLiteral("controlMenuHeading"));
    wa->setDefaultWidget(lbl);
    wa->setEnabled(false);
    menu->addAction(wa);
}

void ControlCenterMenu::rebuild() {
    m_dirty = false;
    clear();

    // 1. 当前屏幕 submenu
    QString currentScreenLabel = I18n::tr("显示器 %1").arg(m_state.currentScreen + 1);
    for (const auto &m : m_state.monitors) {
        if (m.index == m_state.currentScreen) {
            currentScreenLabel = m.primary
                                     ? I18n::tr("主屏幕 %1").arg(m.index + 1)
                                     : I18n::tr("显示器 %1").arg(m.index + 1);
            break;
        }
    }
    QMenu *screenMenu = createStyledSubmenu(QStringLiteral("monitor"), currentScreenLabel, this);
    if (m_state.monitors.isEmpty()) {
        auto *a = addRichItem(screenMenu, QStringLiteral("dot"), I18n::tr("主屏幕 1"),
                              QString(), QString(), true);
        connect(a, &QAction::triggered, this, [this] { emit screenSelected(0); });
    } else {
        for (const auto &m : m_state.monitors) {
            const bool sel = (m.index == m_state.currentScreen);
            const QString label = m.primary
                                      ? I18n::tr("主屏幕 %1 (%2x%3)").arg(m.index + 1).arg(m.width).arg(m.height)
                                      : I18n::tr("显示器 %1 (%2x%3)").arg(m.index + 1).arg(m.width).arg(m.height);
            auto *a = addRichItem(screenMenu, sel ? QStringLiteral("dot") : QString(), label,
                                  QString(), QString(), sel);
            const int idx = m.index;
            connect(a, &QAction::triggered, this, [this, idx] { emit screenSelected(idx); });
        }
    }

    // 2. 切换下一个屏幕
    auto *nextScr = addRichItem(this, QStringLiteral("refresh"), I18n::tr("切换下一个屏幕"),
                                QString(), QStringLiteral("Ctrl+Alt+Right"));
    connect(nextScr, &QAction::triggered, this, &ControlCenterMenu::nextScreenRequested);

    // 3. 画质 submenu
    QMenu *qualityMenu = createStyledSubmenu(QStringLiteral("sparkles"), I18n::tr("画质"), this);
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
            emit qualityChanged(id, res, m_state.fps, kbps);
        });
    }

    // 自定义分辨率 submenu
    QMenu *customResMenu =
        createStyledSubmenu(QStringLiteral("layout"), I18n::tr("自定义分辨率"), qualityMenu);
    const QPair<QString, QString> resList[] = {
        {QStringLiteral("auto"), I18n::tr("智能 1080P (自动)")},
        {QStringLiteral("native"), I18n::tr("原生分辨率 (2K/4K)")},
        {QStringLiteral("1080p"), QStringLiteral("1080P (1920x1080)")},
        {QStringLiteral("720p"), I18n::tr("720P (1280x720 · 高帧率)")},
        {QStringLiteral("540p"), I18n::tr("540P (960x540 · 极速)")},
    };
    for (const auto &r : resList) {
        const bool sel = (m_state.resolution == r.first);
        auto *a = addRichItem(customResMenu, sel ? QStringLiteral("dot") : QString(),
                              r.second, QString(), QString(), sel);
        const QString resVal = r.first;
        connect(a, &QAction::triggered, this, [this, resVal] {
            emit qualityChanged(QStringLiteral("custom"), resVal, m_state.fps,
                                m_state.bitrateKbps);
        });
    }

    qualityMenu->addSeparator();
    for (const int fps : {144, 90, 60, 30}) {
        const bool sel = (m_state.fps == fps);
        auto *a = addRichItem(qualityMenu, sel ? QStringLiteral("dot") : QString(),
                              I18n::tr("%1 帧").arg(fps), QString(), QString(), sel);
        connect(a, &QAction::triggered, this, [this, fps] {
            emit qualityChanged(m_state.qualityPreset, m_state.resolution, fps,
                                m_state.bitrateKbps);
        });
    }

    qualityMenu->addSeparator();
    const QPair<int, QString> codecs[] = {
        {NYADESK_CODEC_HEVC, I18n::tr("H.265 (HEVC · 高画质省带宽)")},
        {NYADESK_CODEC_H264, I18n::tr("H.264 (低延迟通用)")},
    };
    for (const auto &[codecId, label] : codecs) {
        if (codecId == NYADESK_CODEC_HEVC && !m_state.hevcAvailable)
            continue;
        const bool sel = m_state.videoCodec == codecId;
        auto *a = addRichItem(qualityMenu, sel ? QStringLiteral("dot") : QString(),
                              label, QString(), QString(), sel);
        connect(a, &QAction::triggered, this, [this, codecId] {
            emit videoCodecRequested(codecId);
        });
    }

    // 4. 窗口 submenu
    QMenu *winMenu = createStyledSubmenu(QStringLiteral("layout"), I18n::tr("窗口"), this);
    {
        const bool fit = (m_state.scaleMode == RemoteView::ScaleMode::Fit);
        auto *aFit = addRichItem(winMenu, fit ? QStringLiteral("dot") : QString(),
                                 I18n::tr("自适应"), QString(), QString(), fit);
        connect(aFit, &QAction::triggered, this, [this] {
            emit scaleModeChanged(RemoteView::ScaleMode::Fit);
        });
        auto *a11 = addRichItem(winMenu, !fit ? QStringLiteral("dot") : QString(),
                                I18n::tr("实际大小 1:1"), QString(), QString(), !fit);
        connect(a11, &QAction::triggered, this, [this] {
            emit scaleModeChanged(RemoteView::ScaleMode::ActualSize);
        });
        auto *aVsync = addRichItem(winMenu, m_state.vsync ? QStringLiteral("check") : QString(),
                                   I18n::tr("垂直同步 (VSync)"),
                                   I18n::tr("关闭可解锁 90/144fps 并降低显示延迟"),
                                   QString(), m_state.vsync);
        connect(aVsync, &QAction::triggered, this, [this] {
            emit vsyncToggled(!m_state.vsync);
        });
        auto *aMini = addRichItem(winMenu, m_state.miniWindow ? QStringLiteral("check") : QString(),
                                  I18n::tr("小窗模式"), QString(), QStringLiteral("Ctrl+Alt+U"),
                                  m_state.miniWindow);
        connect(aMini, &QAction::triggered, this, [this] {
            emit miniWindowToggled(!m_state.miniWindow);
        });

        QMenu *opacityMenu =
            createStyledSubmenu(QStringLiteral("sliders"), I18n::tr("小窗不透明度"), winMenu);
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
        I18n::tr("声音"), this);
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
        muteBtn->setObjectName(QStringLiteral("controlMuteButton"));
        row->addWidget(muteBtn);

        auto *lbl = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "音量"), panel);
        lbl->setObjectName(QStringLiteral("controlMenuTitle"));
        row->addWidget(lbl);

        auto *slider = new QSlider(Qt::Horizontal, panel);
        slider->setRange(0, 100);
        slider->setValue(m_state.muted ? 0 : m_state.volume);
        slider->setFixedWidth(148);
        slider->setObjectName(QStringLiteral("controlVolumeSlider"));
        row->addWidget(slider);

        auto *pctLabel = new QLabel(QStringLiteral("%1%").arg(slider->value()), panel);
        pctLabel->setFixedWidth(34);
        pctLabel->setAlignment(Qt::AlignRight | Qt::AlignVCenter);
        pctLabel->setObjectName(QStringLiteral("controlMenuHint"));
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
    QMenu *secMenu = createStyledSubmenu(QStringLiteral("shield"), I18n::tr("安全"), this);
    {
        auto *aRevoke = addRichItem(
            secMenu, QStringLiteral("keyboard"), I18n::tr("撤销键鼠控制"),
            I18n::tr("保持画面观看，停止向被控端发送键盘与鼠标输入"));
        connect(aRevoke, &QAction::triggered, this, &ControlCenterMenu::revokeControlRequested);
        aRevoke->setEnabled(m_state.hostControlGranted);

        secMenu->addSeparator();

        auto *aLockAfter = addRichItem(
            secMenu, m_state.lockOnDisconnect ? QStringLiteral("check") : QString(),
            I18n::tr("远程结束后，被控端自动锁屏"), QString(), QString(),
            m_state.lockOnDisconnect);
        connect(aLockAfter, &QAction::triggered, this, [this] {
            emit lockOnDisconnectToggled(!m_state.lockOnDisconnect);
        });
        aLockAfter->setEnabled(m_state.hostControlAllowed);

        auto *aLockNow = addRichItem(secMenu, QStringLiteral("lock"),
                                     I18n::tr("立即锁定被控端屏幕"), QString());
        connect(aLockNow, &QAction::triggered, this, &ControlCenterMenu::lockScreenNowRequested);
        aLockNow->setEnabled(m_state.hostControlAllowed);

        auto *aMuteHost = addRichItem(
            secMenu, m_state.muteHost ? QStringLiteral("check") : QString(),
            I18n::tr("被控端静音运行"),
            I18n::tr("开启后会将被控端设置为静音，控制端仍能播放声音。"),
            QString(), m_state.muteHost);
        connect(aMuteHost, &QAction::triggered, this, [this] {
            emit muteHostToggled(!m_state.muteHost);
        });

        QMenu *privacyMenu =
            createStyledSubmenu(QStringLiteral("eye-off"), I18n::tr("被控端防窥模式"), secMenu);
        privacyMenu->menuAction()->setEnabled(m_state.hostControlAllowed);
        const bool pOff = (m_state.privacyMode == QLatin1String("off"));
        auto *aPOff = addRichItem(privacyMenu, pOff ? QStringLiteral("dot") : QString(),
                                  I18n::tr("不启用"), QString(), QString(), pOff);
        connect(aPOff, &QAction::triggered, this, [this] {
            emit privacyModeChanged(QStringLiteral("off"));
        });
        aPOff->setEnabled(m_state.hostControlAllowed);
        auto *aPMon = addRichItem(privacyMenu, !pOff ? QStringLiteral("dot") : QString(),
                                  I18n::tr("关闭显示屏"),
                                  I18n::tr("向被控端发送关闭物理显示器指令以防止旁观。"),
                                  QString(), !pOff);
        connect(aPMon, &QAction::triggered, this, [this] {
            emit privacyModeChanged(QStringLiteral("monitor_off"));
        });
        aPMon->setEnabled(m_state.hostControlAllowed);
    }

    // 7. 外设 submenu
    QMenu *periMenu = createStyledSubmenu(QStringLiteral("keyboard"), I18n::tr("外设"), this);
    {
        addSectionHeader(periMenu, I18n::tr("键盘"));
        auto *aSysKeys = addRichItem(
            periMenu, m_state.sendSystemKeys ? QStringLiteral("check") : QString(),
            I18n::tr("发送系统快捷键到被控端"),
            I18n::tr("开启时，系统快捷键（如 Alt+Tab、Win 键）将传给被控端。"),
            QString(), m_state.sendSystemKeys);
        connect(aSysKeys, &QAction::triggered, this, [this] {
            emit sendSystemKeysToggled(!m_state.sendSystemKeys);
        });

        if (m_state.peerAndroid) {
            addSectionHeader(periMenu, I18n::tr("安卓导航"));
            auto addNav = [this, periMenu](const char *label, const QList<quint16> &codes) {
                const QString text = I18n::tr(label);
                auto *a = addRichItem(periMenu, QStringLiteral("chevron-right"), text, QString());
                a->setEnabled(m_state.hostControlAllowed && m_state.videoReady);
                connect(a, &QAction::triggered, this, [this, text, codes] {
                    emit keyComboRequested(text, codes);
                });
            };
            addNav(QT_TRANSLATE_NOOP("NyaDesk", "返回"), {0x29});
            addNav(QT_TRANSLATE_NOOP("NyaDesk", "主页"), {0x4A});
            addNav(QT_TRANSLATE_NOOP("NyaDesk", "最近任务"), {0xE2, 0x2B});
            periMenu->addSeparator();
        }

        QMenu *comboMenu =
            createStyledSubmenu(QStringLiteral("keyboard"), I18n::tr("发送快捷组合键"), periMenu);
        auto addCombo = [this, comboMenu](const QString &label, const QList<quint16> &codes) {
            auto *a = addRichItem(comboMenu, QStringLiteral("chevron-right"), label, QString());
            connect(a, &QAction::triggered, this, [this, label, codes] {
                emit keyComboRequested(label, codes);
            });
        };
        addCombo(I18n::tr("Ctrl + Shift + Esc (任务管理器)"), {0xE0, 0xE1, 0x29});
        addCombo(I18n::tr("Win + D (显示桌面)"), {0xE3, 0x07});
        addCombo(I18n::tr("Win + L (锁屏)"), {0xE3, 0x0F});
        addCombo(I18n::tr("Alt + Tab (切换窗口)"), {0xE2, 0x2B});
        addCombo(I18n::tr("Win + R (运行)"), {0xE3, 0x15});

        periMenu->addSeparator();
        addSectionHeader(periMenu, I18n::tr("剪贴板"));
        auto *aClip = addRichItem(
            periMenu, m_state.clipboardSync ? QStringLiteral("check") : QStringLiteral("clipboard"),
            I18n::tr("双向剪贴板同步"),
            I18n::tr("自动在主控端与被控端之间同步文本剪贴板。"),
            QString(), m_state.clipboardSync);
        connect(aClip, &QAction::triggered, this, [this] {
            emit clipboardSyncToggled(!m_state.clipboardSync);
        });

        periMenu->addSeparator();
        addSectionHeader(periMenu, I18n::tr("鼠标"));
        QMenu *mouseMenu =
            createStyledSubmenu(QStringLiteral("mouse"), I18n::tr("鼠标模式"), periMenu);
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
    QMenu *toolsMenu = createStyledSubmenu(QStringLiteral("wrench"), I18n::tr("工具"), this);
    {
        auto *aShot = addRichItem(toolsMenu, QStringLiteral("camera"),
                                  I18n::tr("截屏保存"), I18n::tr("保存当前远控画面为 PNG"));
        connect(aShot, &QAction::triggered, this, &ControlCenterMenu::screenshotRequested);

        auto *aViewOnly = addRichItem(
            toolsMenu, m_state.viewOnly ? QStringLiteral("check") : QStringLiteral("eye"),
            I18n::tr("启用观看模式"), QString(), QStringLiteral("Alt+Shift+V"),
            m_state.viewOnly);
        connect(aViewOnly, &QAction::triggered, this, [this] {
            emit viewOnlyToggled(!m_state.viewOnly);
        });

        auto *aIdr = addRichItem(toolsMenu, QStringLiteral("refresh"),
                                 I18n::tr("刷新画面 (请求关键帧)"), QString());
        connect(aIdr, &QAction::triggered, this, &ControlCenterMenu::refreshFrameRequested);
    }

    // 9. 更多 submenu
    QMenu *moreMenu = createStyledSubmenu(QStringLiteral("more"), I18n::tr("更多"), this);
    {
        auto *aStats = addRichItem(moreMenu, m_state.showStats ? QStringLiteral("check") : QString(),
                                   I18n::tr("显示网络状态"), QString(), QString(),
                                   m_state.showStats);
        connect(aStats, &QAction::triggered, this, [this] {
            emit showStatsToggled(!m_state.showStats);
        });

        auto *aHideBall = addRichItem(
            moreMenu, m_state.hideFloatBallInFullscreen ? QStringLiteral("check") : QString(),
            I18n::tr("全屏状态隐藏悬浮球"), QString(), QStringLiteral("Ctrl+Alt+G"),
            m_state.hideFloatBallInFullscreen);
        connect(aHideBall, &QAction::triggered, this, [this] {
            emit hideFloatBallToggled(!m_state.hideFloatBallInFullscreen);
        });

        moreMenu->addSeparator();
        auto *aDebug = addRichItem(moreMenu, QStringLiteral("bug"),
                                   I18n::tr("打开调试日志与性能诊断"),
                                   I18n::tr("实时查看帧率、丢帧、编码/解码与网络日志"));
        connect(aDebug, &QAction::triggered, this, &ControlCenterMenu::openDebugLogRequested);
    }

    addSeparator();

    // 10. 全屏 / 退出全屏
    auto *aFs = addRichItem(
        this,
        m_state.fullscreen ? QStringLiteral("exit-fullscreen") : QStringLiteral("fullscreen"),
        m_state.fullscreen ? I18n::tr("退出全屏") : I18n::tr("全屏显示"),
        QString(), QStringLiteral("Ctrl+Alt+F"));
    connect(aFs, &QAction::triggered, this, &ControlCenterMenu::toggleFullscreenRequested);

    // 11. 退出远控 (red)
    auto *aExit = addRichItem(this, QStringLiteral("log-out"), I18n::tr("退出远控"),
                              QString(), QString(), false, true);
    connect(aExit, &QAction::triggered, this, &ControlCenterMenu::disconnectRequested);
}
