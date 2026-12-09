#include "assistpage.h"

#include "pagewidgets.h"
#include "pages.h"
#include "preferences.h"
#include "appstyle.h"
#include "devicestore.h"
#include "icons.h"
#include "switchbutton.h"

#include <QAction>
#include <QActionGroup>
#include <QColor>
#include <QClipboard>
#include <QDateTime>
#include <QFont>
#include <QFrame>
#include <QGuiApplication>
#include <QGridLayout>
#include <QHBoxLayout>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QPainter>
#include <QPushButton>
#include <QSettings>
#include <QSignalBlocker>
#include <QStyle>
#include <QTimer>
#include <QVBoxLayout>

#include <limits>

using namespace PageWidgets;

using namespace DeviceStore;

namespace {
const QString kPairingExpiryTimerName = QStringLiteral("pairingExpiryTimer");

class PairingExpiryTimer final : public QTimer {
public:
    explicit PairingExpiryTimer(AssistPage *page) : QTimer(page) {
        setObjectName(kPairingExpiryTimerName);
        setSingleShot(true);
        setTimerType(Qt::PreciseTimer);
    }

    qint64 remainingMs() const {
        return expiresAtMs > 0 ? expiresAtMs - QDateTime::currentMSecsSinceEpoch() : 0;
    }

    void schedule(qint64 remaining) {
        start(static_cast<int>(qMin<qint64>(remaining, std::numeric_limits<int>::max())));
    }

    qint64 expiresAtMs = 0;
};

PairingExpiryTimer &pairingExpiryTimer(AssistPage &page) {
    return *static_cast<PairingExpiryTimer *>(
        page.findChild<QTimer *>(kPairingExpiryTimerName, Qt::FindDirectChildrenOnly));
}
} // namespace

QString AssistPairing::setCode(AssistPage &page, const QString &code, qint64 expiresAtMs) {
    auto &expiry = pairingExpiryTimer(page);
    expiry.expiresAtMs = expiresAtMs;
    page.setPairingCode(code);
    return expiry.expiresAtMs > 0 ? code.trimmed() : QString();
}

bool AssistPairing::clearIfExpired(AssistPage &page) {
    const auto &expiry = pairingExpiryTimer(page);
    if (expiry.remainingMs() > 0)
        return false;
    if (expiry.expiresAtMs != 0)
        page.setPairingCode({});
    return true;
}

class AssistPage::PairCodeLabel final : public QLabel {
public:
    using QLabel::QLabel;

    void setMasked(bool masked) {
        if (m_masked == masked)
            return;
        m_masked = masked;
        setTextInteractionFlags(masked ? Qt::NoTextInteraction : Qt::TextSelectableByMouse);
        if (masked)
            setText(QString(kDotCount, QChar(0x2022))); // Masked text for accessibility.
        updateGeometry();
        update();
    }

    QSize sizeHint() const override {
        if (!m_masked)
            return QLabel::sizeHint();
        return {kDotCount * kDotDiameter + (kDotCount - 1) * kDotGap, minimumHeight()};
    }

    QSize minimumSizeHint() const override {
        return m_masked ? sizeHint() : QLabel::minimumSizeHint();
    }

protected:
    void paintEvent(QPaintEvent *event) override {
        if (!m_masked) {
            QLabel::paintEvent(event);
            return;
        }

        QPainter painter(this);
        painter.setRenderHint(QPainter::Antialiasing);
        painter.setPen(Qt::NoPen);
        painter.setBrush(palette().windowText());
        const QRect area = contentsRect();
        const qreal y = area.y() + (area.height() - kDotDiameter) / 2.0;
        for (int i = 0; i < kDotCount; ++i) {
            const qreal x = area.x() + i * (kDotDiameter + kDotGap);
            painter.drawEllipse(QRectF(x, y, kDotDiameter, kDotDiameter));
        }
    }

private:
    static constexpr int kDotCount = 8;
    static constexpr int kDotDiameter = 6;
    static constexpr int kDotGap = 5;
    bool m_masked = false;
};

QString AssistPage::deviceDisplayName(const QString &id) {
    const auto favorites = loadFavorites();
    const int index = findFavoriteIndex(favorites, id);
    if (index >= 0 && !favorites.at(index).alias.isEmpty())
        return favorites.at(index).alias;
    return formatDeviceId(id);
}

AssistPage::AssistPage(QWidget *parent) : QWidget(parent) {
    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(32, 22, 32, 24);
    root->setSpacing(16);

    root->addWidget(makePageTitle(QT_TRANSLATE_NOOP("NyaDesk", "远程协助"), this));

    // --- 本设备卡片 ---
    auto *selfCard = makeCard(this);
    auto *selfLayout = new QVBoxLayout(selfCard);
    selfLayout->setContentsMargins(0, 0, 0, 0);
    selfLayout->setSpacing(0);

    auto *selfHeadBox = new QWidget(selfCard);
    auto *selfHead = new QHBoxLayout(selfHeadBox);
    selfHead->setContentsMargins(22, 16, 22, 16);
    selfHead->setSpacing(12);
    selfHead->addWidget(makeCardTitle(QT_TRANSLATE_NOOP("NyaDesk", "本设备"), selfHeadBox));
    selfHead->addStretch();
    auto *allowLabel = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "允许他人远程协助"), selfHeadBox);
    selfHead->addWidget(allowLabel);
    m_autoAccept = new SwitchButton(selfHeadBox);
    selfHead->addWidget(m_autoAccept);
    selfLayout->addWidget(selfHeadBox);

    selfLayout->addWidget(makeSeparator(selfCard));

    // 三列：本设备ID · 验证方式与验证码 · 复制并分享
    auto *selfBody = new QWidget(selfCard);
    auto *infoRow = new QHBoxLayout(selfBody);
    infoRow->setContentsMargins(22, 20, 22, 20);
    infoRow->setSpacing(0);

    auto *idCol = new QVBoxLayout();
    idCol->setContentsMargins(0, 0, 0, 0);
    idCol->setSpacing(10);
    auto *idCaption = makeHint(QT_TRANSLATE_NOOP("NyaDesk", "本设备ID"), selfBody);
    idCaption->setMinimumHeight(20);
    idCol->addWidget(idCaption);
    m_deviceId = new QLabel(QStringLiteral("— — —"), selfBody);
    m_deviceId->setStyleSheet(
        QStringLiteral("font-size:23px;font-weight:700;letter-spacing:0.5px;"));
    m_deviceId->setMinimumHeight(34);
    m_deviceId->setAlignment(Qt::AlignLeft | Qt::AlignVCenter);
    m_deviceId->setTextInteractionFlags(Qt::TextSelectableByMouse);
    idCol->addWidget(m_deviceId);
    idCol->addStretch();
    auto *idColWrap = new QWidget(selfBody);
    idColWrap->setLayout(idCol);
    idColWrap->setMinimumWidth(215);
    infoRow->addWidget(idColWrap);

    auto *codeCol = new QVBoxLayout();
    codeCol->setContentsMargins(0, 0, 0, 0);
    codeCol->setSpacing(10);

    auto *modeRow = new QHBoxLayout();
    modeRow->setContentsMargins(0, 0, 0, 0);
    modeRow->setSpacing(0);
    auto *modeCaption = makeHint(QT_TRANSLATE_NOOP("NyaDesk", "验证方式："), selfBody);
    modeCaption->setWordWrap(false);
    modeCaption->setSizePolicy(QSizePolicy::Fixed, QSizePolicy::Fixed);
    modeCaption->setMinimumHeight(20);
    modeRow->addWidget(modeCaption);

    m_pairModeMenu = new QMenu(this);
    m_pairModeGroup = new QActionGroup(this);
    m_pairModeGroup->setExclusive(true);
    const QStringList modeKeys = {
        QStringLiteral("temporary"),
        QStringLiteral("custom"),
        QStringLiteral("both"),
    };
    static const char *const modeLabels[] = {
        QT_TRANSLATE_NOOP("NyaDesk", "仅使用临时验证码"),
        QT_TRANSLATE_NOOP("NyaDesk", "仅使用自定义验证码"),
        QT_TRANSLATE_NOOP("NyaDesk", "同时使用两种验证码"),
    };
    for (int i = 0; i < modeKeys.size(); ++i) {
        QAction *action = m_pairModeMenu->addAction(QString());
        I18n::bind(action, &QAction::setText, modeLabels[i]);
        action->setCheckable(true);
        action->setData(modeKeys.at(i));
        action->setChecked(modeKeys.at(i) == m_mode);
        m_pairModeGroup->addAction(action);
    }
    m_pairModeButton = new QPushButton(selfBody);
    m_pairModeButton->setObjectName(QStringLiteral("inlineDropdown"));
    m_pairModeButton->setLayoutDirection(Qt::RightToLeft);
    AppStyle::bindColorIcon(m_pairModeButton, QStringLiteral("chevron-down"), QColor(0x6b, 0x72, 0x80), 12);
    m_pairModeButton->setIconSize(QSize(12, 12));
    m_pairModeButton->setCursor(Qt::PointingHandCursor);
    m_pairModeButton->setSizePolicy(QSizePolicy::Maximum, QSizePolicy::Fixed);
    m_pairModeButton->setMinimumHeight(20);
    connect(m_pairModeButton, &QPushButton::clicked, this, [this] {
        m_pairModeMenu->exec(m_pairModeButton->mapToGlobal(QPoint(0, m_pairModeButton->height() + 4)));
    });
    connect(m_pairModeGroup, &QActionGroup::triggered, this, [this](QAction *action) {
        m_mode = action->data().toString();
        m_pairModeButton->setText(action->text());
        updatePairHint();
        emitPairingPolicy();
    });
    modeRow->addWidget(m_pairModeButton);

    modeRow->addStretch();
    codeCol->addLayout(modeRow);

    auto *codeRow = new QHBoxLayout();
    codeRow->setContentsMargins(0, 0, 0, 0);
    codeRow->setSpacing(8);
    m_pairCode = new PairCodeLabel(selfBody);
    auto *expiry = new PairingExpiryTimer(this);
    connect(expiry, &QTimer::timeout, this, [this, expiry] {
        const qint64 remaining = expiry->remainingMs();
        if (remaining > 0)
            expiry->schedule(remaining);
        else
            setPairingCode({});
    });
    QFont codeFont = m_pairCode->font();
    codeFont.setPointSize(16);
    codeFont.setBold(true);
    codeFont.setLetterSpacing(QFont::AbsoluteSpacing, 3);
    m_pairCode->setFont(codeFont);
    m_pairCode->setMinimumHeight(34);
    m_pairCode->setAlignment(Qt::AlignLeft | Qt::AlignVCenter);
    m_pairCode->setTextInteractionFlags(Qt::TextSelectableByMouse);
    codeRow->addWidget(m_pairCode);
    codeRow->addStretch(1);

    m_pairToggleButton = new QPushButton(selfBody);
    m_pairToggleButton->setObjectName(QStringLiteral("iconFlat"));
    m_pairToggleButton->setIcon(Icons::icon(QStringLiteral("eye-closed"), QColor(0x26, 0x2a, 0x30), 18));
    m_pairToggleButton->setIconSize(QSize(18, 18));
    m_pairToggleButton->setFixedSize(28, 28);
    m_pairToggleButton->setCursor(Qt::PointingHandCursor);
    connect(m_pairToggleButton, &QPushButton::clicked, this, [this] {
        if (AssistPairing::clearIfExpired(*this))
            return;
        m_pairVisible = !m_pairVisible;
        updatePairDisplay();
    });
    codeRow->addWidget(m_pairToggleButton, 0, Qt::AlignVCenter);

    // 刷新策略齿轮：立即刷新是动作，其余为互斥的刷新策略。
    m_refreshMenu = new QMenu(this);
    QAction *refreshNow = m_refreshMenu->addAction(QString());
    I18n::bind(refreshNow, &QAction::setText, QT_TRANSLATE_NOOP("NyaDesk", "立即刷新"));
    connect(refreshNow, &QAction::triggered, this, &AssistPage::pairingRequested);
    m_refreshMenu->addSeparator();
    m_refreshGroup = new QActionGroup(this);
    m_refreshGroup->setExclusive(true);
    const QStringList refreshKeys = {
        QStringLiteral("after_session"), QStringLiteral("5m"), QStringLiteral("1h"),
        QStringLiteral("12h"), QStringLiteral("24h"), QStringLiteral("off"),
    };
    static const char *const refreshLabels[] = {
        QT_TRANSLATE_NOOP("NyaDesk", "每次远控结束"), QT_TRANSLATE_NOOP("NyaDesk", "每 5 分钟"),
        QT_TRANSLATE_NOOP("NyaDesk", "每小时"),
        QT_TRANSLATE_NOOP("NyaDesk", "每 12 小时"), QT_TRANSLATE_NOOP("NyaDesk", "每 24 小时"),
        QT_TRANSLATE_NOOP("NyaDesk", "关闭"),
    };
    for (int i = 0; i < refreshKeys.size(); ++i) {
        QAction *action = m_refreshMenu->addAction(QString());
        I18n::bind(action, &QAction::setText, refreshLabels[i]);
        action->setCheckable(true);
        action->setData(refreshKeys.at(i));
        action->setChecked(refreshKeys.at(i) == m_refresh);
        m_refreshGroup->addAction(action);
    }
    connect(m_refreshGroup, &QActionGroup::triggered, this, [this](QAction *action) {
        m_refresh = action->data().toString();
        updatePairHint();
        emitPairingPolicy();
    });

    m_pairMenuButton = new QPushButton(selfBody);
    m_pairMenuButton->setObjectName(QStringLiteral("iconFlat"));
    AppStyle::bindColorIcon(m_pairMenuButton, QStringLiteral("settings"), QColor(0x26, 0x2a, 0x30), 18);
    m_pairMenuButton->setIconSize(QSize(18, 18));
    m_pairMenuButton->setFixedSize(28, 28);
    m_pairMenuButton->setCursor(Qt::PointingHandCursor);
    I18n::bind(m_pairMenuButton, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "刷新策略"));
    connect(m_pairMenuButton, &QPushButton::clicked, this, [this] {
        m_refreshMenu->exec(m_pairMenuButton->mapToGlobal(QPoint(0, m_pairMenuButton->height() + 4)));
    });
    codeRow->addWidget(m_pairMenuButton, 0, Qt::AlignVCenter);
    codeRow->addSpacing(12);

    m_copyShareButton = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "复制并分享"), selfBody);
    m_copyShareButton->setObjectName(QStringLiteral("outlineBtn"));
    m_copyShareButton->setFixedSize(124, 34);
    m_copyShareButton->setCursor(Qt::PointingHandCursor);
    m_copyIdTimer = new QTimer(this);
    m_copyIdTimer->setSingleShot(true);
    m_copyIdTimer->setInterval(1600);
    connect(m_copyIdTimer, &QTimer::timeout, this, [this] {
        if (!m_copyShareButton)
            return;
        m_copyShareButton->setText(I18n::tr("复制并分享"));
        m_copyShareButton->setIcon(QIcon());
        AppStyle::setState(m_copyShareButton, "copied", false);
    });
    connect(m_copyShareButton, &QPushButton::clicked, this, [this] {
        QStringList parts;
        if (!m_deviceIdRaw.isEmpty())
            parts << QStringLiteral("设备 ID：%1").arg(m_deviceIdRaw);
        if (!AssistPairing::clearIfExpired(*this) && !m_pairCodeRaw.isEmpty())
            parts << QStringLiteral("配对码：%1").arg(m_pairCodeRaw);
        if (parts.isEmpty())
            return;
        QGuiApplication::clipboard()->setText(parts.join(QLatin1Char('\n')));
        flashCopied(m_copyShareButton, m_copyIdTimer, I18n::tr("复制并分享"));
    });
    codeRow->addWidget(m_copyShareButton, 0, Qt::AlignVCenter);

    codeCol->addLayout(codeRow);

    m_pairHint = makeHint(QString(), selfBody);
    codeCol->addWidget(m_pairHint);
    infoRow->addLayout(codeCol, 1);

    selfLayout->addWidget(selfBody);

    root->addWidget(selfCard);

    // --- 远控伙伴设备卡片 ---
    auto *peerCard = makeCard(this);
    auto *peerLayout = new QVBoxLayout(peerCard);
    peerLayout->setContentsMargins(0, 0, 0, 0);
    peerLayout->setSpacing(0);

    auto *peerHead = new QWidget(peerCard);
    auto *peerHeadLayout = new QVBoxLayout(peerHead);
    peerHeadLayout->setContentsMargins(22, 18, 22, 16);
    peerHeadLayout->setSpacing(6);
    peerHeadLayout->addWidget(makeCardTitle(QT_TRANSLATE_NOOP("NyaDesk", "远控伙伴设备"), peerHead));
    peerHeadLayout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "通过其他设备的【设备ID】及【设备验证码】启动远程控制"), peerHead));
    peerLayout->addWidget(peerHead);

    peerLayout->addWidget(makeSeparator(peerCard));

    auto *peerBody = new QWidget(peerCard);
    auto *peerBodyLayout = new QVBoxLayout(peerBody);
    peerBodyLayout->setContentsMargins(22, 20, 22, 22);
    peerBodyLayout->setSpacing(0);

    peerBodyLayout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "伙伴的设备ID"), peerBody));
    peerBodyLayout->addSpacing(10);

    auto *inputRow = new QHBoxLayout();
    inputRow->setContentsMargins(0, 0, 0, 0);
    inputRow->setSpacing(12);
    m_input = new QLineEdit(peerBody);
    m_input->setObjectName(QStringLiteral("partnerInput"));
    I18n::bind(m_input, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "请输入设备ID"));
    m_input->setFixedSize(184, 34);
    m_connectButton = new QPushButton(peerBody);
    m_connectButton->setObjectName(QStringLiteral("connectBtn"));
    m_connectButton->setCursor(Qt::PointingHandCursor);
    m_connectButton->setFixedSize(130, 34);
    m_connectButton->setEnabled(false);
    inputRow->addWidget(m_input);
    inputRow->addWidget(m_connectButton);
    inputRow->addStretch();
    peerBodyLayout->addLayout(inputRow);

    m_connectStatus = new QLabel(peerBody);
    m_connectStatus->setWordWrap(true);
    m_connectStatus->setObjectName(QStringLiteral("connectStatus"));
    m_connectStatus->hide();
    peerBodyLayout->addWidget(m_connectStatus);

    peerBodyLayout->addSpacing(22);
    peerBodyLayout->addWidget(makeSeparator(peerBody));
    peerBodyLayout->addSpacing(16);

    auto *recentRow = new QHBoxLayout();
    recentRow->setContentsMargins(0, 0, 0, 0);
    auto *recentTitle = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "最近连接"), peerBody);
    recentTitle->setObjectName(QStringLiteral("sectionLabel"));
    recentRow->addWidget(recentTitle);
    recentRow->addStretch();
    auto *clearRecents = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "清除记录"), peerBody);
    clearRecents->setObjectName(QStringLiteral("textActionBtn"));
    AppStyle::bindColorIcon(clearRecents, QStringLiteral("trash"), QColor(0x4e, 0x59, 0x69), 14);
    clearRecents->setIconSize(QSize(14, 14));
    clearRecents->setCursor(Qt::PointingHandCursor);
    connect(clearRecents, &QPushButton::clicked, this, [this] {
        QSettings settings;
        settings.setValue(QStringLiteral("recent/devices"), QStringList());
        rebuildRecents();
    });
    recentRow->addWidget(clearRecents);
    peerBodyLayout->addLayout(recentRow);
    peerBodyLayout->addSpacing(12);

    auto *recentHost = new QWidget(peerBody);
    m_recentLayout = new QGridLayout(recentHost);
    m_recentLayout->setContentsMargins(0, 0, 0, 0);
    m_recentLayout->setHorizontalSpacing(12);
    m_recentLayout->setVerticalSpacing(10);
    peerBodyLayout->addWidget(recentHost);

    peerLayout->addWidget(peerBody);

    root->addWidget(peerCard);
    root->addStretch();

    connect(m_connectButton, &QPushButton::clicked, this, [this] {
        if (m_busy)
            emit cancelRequested();
        else
            submit();
    });
    connect(m_input, &QLineEdit::returnPressed, this, [this] {
        if (!m_busy)
            submit();
    });
    connect(m_input, &QLineEdit::textChanged, this, [this](const QString &text) {
        if (!m_busy)
            m_connectButton->setEnabled(!text.trimmed().isEmpty());
    });
    connect(m_autoAccept, &QAbstractButton::toggled, this, [this] {
        emit policyChanged(m_autoAccept->isChecked());
    });

    updatePairDisplay();
    rebuildRecents();
    connect(Preferences::instance(), &Preferences::themeChanged, this, &AssistPage::updatePairDisplay);
    I18n::update(this, [this] {
        if (const auto *action = m_pairModeGroup->checkedAction())
            m_pairModeButton->setText(action->text());
        m_connectButton->setText(m_busy ? I18n::tr("取消") : I18n::tr("连接"));
        updatePairHint();
        updatePairDisplay();
    });
}

void AssistPage::setDeviceId(const QString &deviceId, const QString &name) {
    Q_UNUSED(name);
    m_deviceIdRaw = deviceId;
    m_deviceId->setText(formatDeviceId(deviceId));
}

void AssistPage::setPolicy(bool autoAccept) {
    const QSignalBlocker blockAuto(m_autoAccept);
    m_autoAccept->setChecked(autoAccept);
}

void AssistPage::setPairingCode(const QString &code) {
    auto &expiry = pairingExpiryTimer(*this);
    const qint64 remaining = expiry.remainingMs();
    m_pairCodeRaw = remaining > 0 ? code.trimmed() : QString();
    if (m_pairCodeRaw.isEmpty()) {
        expiry.stop();
        expiry.expiresAtMs = 0;
    } else {
        expiry.schedule(remaining);
    }
    updatePairHint();
    updatePairDisplay();
}

void AssistPage::setPairingPolicy(const QString &refresh, const QString &mode, const QString &customCode) {
    m_refresh = refresh.isEmpty() ? QStringLiteral("after_session") : refresh;
    m_mode = mode.isEmpty() ? QStringLiteral("temporary") : mode;
    m_customCodeValue = customCode.trimmed();
    if (m_refreshGroup) {
        for (QAction *action : m_refreshGroup->actions())
            action->setChecked(action->data().toString() == m_refresh);
    }
    if (m_pairModeGroup && m_pairModeButton) {
        const QSignalBlocker blockMode(m_pairModeGroup);
        QAction *matched = nullptr;
        for (QAction *action : m_pairModeGroup->actions()) {
            const bool isMatch = action->data().toString() == m_mode;
            action->setChecked(isMatch);
            if (isMatch)
                matched = action;
        }
        if (!matched && !m_pairModeGroup->actions().isEmpty()) {
            m_mode = QStringLiteral("temporary");
            matched = m_pairModeGroup->actions().first();
            matched->setChecked(true);
        }
        if (matched)
            m_pairModeButton->setText(matched->text());
    }
    updatePairHint();
}

// 刷新策略决定码多久换一次，提示文案要跟着变。
void AssistPage::updatePairHint() {
    if (!m_pairHint)
        return;
    const bool usesCustom = m_mode == QStringLiteral("custom") || m_mode == QStringLiteral("both");
    if (usesCustom && m_customCodeValue.isEmpty()) {
        m_pairHint->setText(I18n::tr("请在「设置 → 安全」中设置自定义验证码"));
        return;
    }
    if (m_pairCodeRaw.isEmpty()) {
        m_pairHint->setText(usesCustom ? I18n::tr("等待信令服务器登记验证码")
                                      : I18n::tr("连接信令服务器后自动生成验证码"));
        return;
    }
    if (m_mode == QStringLiteral("custom")) {
        m_pairHint->setText(I18n::tr("自定义验证码长期有效"));
        return;
    }
    if (m_refresh == QStringLiteral("5m")) {
        m_pairHint->setText(I18n::tr("每 5 分钟刷新"));
    } else if (m_refresh == QStringLiteral("1h")) {
        m_pairHint->setText(I18n::tr("每小时刷新"));
    } else if (m_refresh == QStringLiteral("12h")) {
        m_pairHint->setText(I18n::tr("每 12 小时刷新"));
    } else if (m_refresh == QStringLiteral("24h")) {
        m_pairHint->setText(I18n::tr("每 24 小时刷新"));
    } else if (m_refresh == QStringLiteral("off")) {
        m_pairHint->setText(I18n::tr("已关闭自动刷新"));
    } else {
        m_pairHint->setText(I18n::tr("每次远控结束刷新"));
    }
}

void AssistPage::emitPairingPolicy() {
    emit pairingPolicyChanged(m_refresh, m_mode, m_customCodeValue);
}

// 默认遮挡验证码：截屏、投屏或他人路过时都不至于把码直接暴露出去。
void AssistPage::updatePairDisplay() {
    if (!m_pairCode)
        return;
    m_pairCode->setMasked(!m_pairCodeRaw.isEmpty() && !m_pairVisible);
    if (m_pairToggleButton) {
        m_pairToggleButton->setIcon(Icons::icon(
            m_pairVisible ? QStringLiteral("eye") : QStringLiteral("eye-closed"),
            QColor(0x26, 0x2a, 0x30), 18));
        m_pairToggleButton->setIconSize(QSize(18, 18));
        m_pairToggleButton->setToolTip(m_pairVisible ? I18n::tr("隐藏验证码")
                                                     : I18n::tr("显示验证码"));
    }
    if (m_pairCodeRaw.isEmpty()) {
        m_pairCode->setObjectName(QStringLiteral("hint"));
        m_pairCode->setStyleSheet(QStringLiteral("font-size:14px;font-weight:400;"));
        m_pairCode->setText(I18n::tr("获取中…"));
        if (m_pairToggleButton)
            m_pairToggleButton->setEnabled(false);
        return;
    }
    m_pairCode->setObjectName(QStringLiteral("pairCode"));
    if (m_pairToggleButton)
        m_pairToggleButton->setEnabled(true);
    if (!m_pairVisible) {
        m_pairCode->setStyleSheet(QString());
        return;
    }
    m_pairCode->setStyleSheet(
        QStringLiteral("font-size:21px;font-weight:700;letter-spacing:1.5px;"));
    m_pairCode->setText(m_pairCodeRaw.size() == 6
                            ? m_pairCodeRaw.left(3) + QLatin1Char(' ') + m_pairCodeRaw.right(3)
                            : m_pairCodeRaw);
}

void AssistPage::flashCopied(QPushButton *button, QTimer *timer, const QString &originalText) {
    Q_UNUSED(originalText);
    if (!button || !timer)
        return;
    button->setText(I18n::tr("已复制"));
    button->setIcon(Icons::icon(QStringLiteral("check"), QColor(0x1a, 0x9c, 0x5b), 14));
    button->setIconSize(QSize(14, 14));
    AppStyle::setState(button, "copied", true);
    timer->start();
}

void AssistPage::setBusy(bool busy, const QString &status) {
    m_busy = busy;
    m_input->setEnabled(!busy);
    if (busy) {
        m_connectButton->setEnabled(true);
        m_connectButton->setObjectName(QStringLiteral("danger"));
        m_connectButton->setText(I18n::tr("取消"));
        m_connectButton->setIcon(QIcon());
        setConnectingStatus(status.isEmpty() ? I18n::tr("正在连接…") : status, false);
    } else {
        m_connectButton->setObjectName(QStringLiteral("connectBtn"));
        m_connectButton->setText(I18n::tr("连接"));
        m_connectButton->setIcon(QIcon());
        // Nothing to connect to until the field has an ID.
        m_connectButton->setEnabled(!m_input->text().trimmed().isEmpty());
        if (!status.isEmpty())
            setConnectingStatus(status, false);
        else
            m_connectStatus->hide();
    }
    m_connectButton->style()->unpolish(m_connectButton);
    m_connectButton->style()->polish(m_connectButton);
    m_connectButton->update();
    emit busyChanged(busy);
}

void AssistPage::refreshRecents() {
    rebuildRecents();
}

void AssistPage::fillPeerInput(const QString &deviceId) {
    if (!m_input)
        return;
    m_input->setText(deviceId);
    if (!m_busy && m_connectButton)
        m_connectButton->setEnabled(!deviceId.trimmed().isEmpty());
}

void AssistPage::setConnectingStatus(const QString &status, bool isError) {
    if (!m_connectStatus)
        return;
    if (status.isEmpty()) {
        m_connectStatus->clear();
        m_connectStatus->hide();
        return;
    }
    m_connectStatus->setText(status);
    AppStyle::setState(m_connectStatus, "error", isError);
    m_connectStatus->show();
}

void AssistPage::submit() {
    QString text = m_input->text().simplified();
    text.remove(QLatin1Char(' '));
    if (text.isEmpty())
        return;
    // 若该设备在收藏中配置了验证码，自动携带以支持一键直连；否则走对方弹窗确认。
    QString savedCode;
    const QList<FavoriteDevice> favs = loadFavorites();
    const int idx = findFavoriteIndex(favs, text);
    if (idx >= 0)
        savedCode = favs.at(idx).code;
    emit connectRequested(text, savedCode);
}

void AssistPage::rememberDevice(const QString &id) {
    if (!isDeviceId(id))
        return;
    QSettings settings;
    QStringList list = settings.value(QStringLiteral("recent/devices")).toStringList();
    // Legacy clients sometimes saved the raw input, including secret pairing codes.
    list.removeIf([&](const QString &entry) { return !isDeviceId(entry) || entry == id; });
    list.prepend(id);
    while (list.size() > 8)
        list.removeLast();
    settings.setValue(QStringLiteral("recent/devices"), list);
    rebuildRecents();
}

void AssistPage::rebuildRecents() {
    while (QLayoutItem *item = m_recentLayout->takeAt(0)) {
        if (QWidget *widget = item->widget())
            widget->deleteLater();
        delete item;
    }
    QWidget *host = m_recentLayout->parentWidget();
    QSettings settings;
    QStringList list = settings.value(QStringLiteral("recent/devices")).toStringList();
    list.removeIf([](const QString &entry) { return !isDeviceId(entry); });
    const QList<FavoriteDevice> favs = loadFavorites();
    if (list.isEmpty()) {
        m_recentLayout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "暂无记录"), host), 0, 0);
        return;
    }
    // 收藏/置顶的排前面，其余保持原有顺序。
    QStringList ordered;
    for (const auto &fav : favs) {
        if (list.contains(fav.id) && !ordered.contains(fav.id))
            ordered << fav.id;
    }
    for (const QString &id : list) {
        if (!ordered.contains(id))
            ordered << id;
    }

    constexpr int kColumns = 4;
    for (int column = 0; column < kColumns; ++column)
        m_recentLayout->setColumnStretch(column, 1);

    for (int i = 0; i < ordered.size(); ++i) {
        const QString id = ordered.at(i);
        const int favIdx = findFavoriteIndex(favs, id);
        const bool isPinned = favIdx >= 0;
        const QString displayText =
            (isPinned && !favs.at(favIdx).alias.isEmpty()) ? favs.at(favIdx).alias : id;

        auto *cell = new QFrame(host);
        cell->setObjectName(QStringLiteral("recentChip"));
        auto *cellLayout = new QHBoxLayout(cell);
        cellLayout->setContentsMargins(10, 0, 8, 0);
        cellLayout->setSpacing(7);

        auto *star = new QPushButton(cell);
        star->setObjectName(QStringLiteral("recentStar"));
        star->setIcon(Icons::icon(
            isPinned ? QStringLiteral("star-filled") : QStringLiteral("star"),
            isPinned ? QColor(0xd9, 0xb8, 0x00) : QColor(0xc4, 0xc9, 0xd2), 14));
        star->setIconSize(QSize(14, 14));
        star->setFixedSize(16, 16);
        star->setCursor(Qt::PointingHandCursor);
        star->setToolTip(isPinned ? I18n::tr("取消收藏") : I18n::tr("收藏设备"));
        connect(star, &QPushButton::clicked, this, [this, id, isPinned] {
            QList<FavoriteDevice> next = loadFavorites();
            const int pos = findFavoriteIndex(next, id);
            if (isPinned) {
                if (pos >= 0)
                    next.removeAt(pos);
            } else if (pos < 0) {
                next.prepend({id, QString(), QString()});
            }
            saveFavorites(next);
            rebuildRecents();
            emit favoritesChanged();
        });
        cellLayout->addWidget(star);

        auto *name = new QPushButton(displayText, cell);
        name->setObjectName(QStringLiteral("recentId"));
        name->setCursor(Qt::PointingHandCursor);
        if (displayText != id)
            name->setToolTip(I18n::tr("设备ID：%1").arg(id));
        connect(name, &QPushButton::clicked, this, [this, id] {
            m_input->setText(id);
            m_connectButton->setEnabled(true);
        });
        cellLayout->addWidget(name, 1);

        auto *remove = new QPushButton(cell);
        remove->setObjectName(QStringLiteral("recentRemove"));
        AppStyle::bindColorIcon(remove, QStringLiteral("close"), QColor(0x9a, 0xa0, 0xa8), 10);
        remove->setIconSize(QSize(10, 10));
        remove->setCursor(Qt::PointingHandCursor);
        remove->setFixedSize(16, 16);
        I18n::bind(remove, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "移除记录"));
        connect(remove, &QPushButton::clicked, this, [this, id] {
            QSettings store;
            QStringList next = store.value(QStringLiteral("recent/devices")).toStringList();
            next.removeAll(id);
            store.setValue(QStringLiteral("recent/devices"), next);
            rebuildRecents();
        });
        cellLayout->addWidget(remove);

        m_recentLayout->addWidget(cell, i / kColumns, i % kColumns);
    }

    // 少于 4 项时补齐占位列，保证单条标签宽度与四列网格一致、不会拉宽占满整行。
    if (ordered.size() < kColumns) {
        for (int col = ordered.size(); col < kColumns; ++col) {
            auto *spacer = new QWidget(host);
            spacer->setFixedHeight(32);
            m_recentLayout->addWidget(spacer, 0, col);
        }
    }
}
