#include "appstyle.h"
#include "preferences.h"
#include "pages.h"

#include <QAction>
#include <QActionGroup>
#include <QCheckBox>
#include <QClipboard>
#include <QColor>
#include <QComboBox>
#include <QCoreApplication>
#include <QCryptographicHash>
#include <QDesktopServices>
#include <QDialog>
#include <QDir>
#include <QFileDialog>
#include <QFont>
#include <QEvent>
#include <QFrame>
#include <QGuiApplication>
#include <QGridLayout>
#include <QHBoxLayout>
#include <QHostAddress>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QObject>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QRegularExpression>
#include <QRegularExpressionValidator>
#include <QScrollArea>
#include <QSettings>
#include <QSignalBlocker>
#include <QStackedWidget>
#include <QStandardPaths>
#include <QStyle>
#include <QTimer>
#include <QUrl>
#include <QVBoxLayout>

#ifdef Q_OS_WIN
#include <windows.h>
#endif

#include "icons.h"
#include "switchbutton.h"

namespace {

QFrame *makeCard(QWidget *parent) {
    auto *card = new QFrame(parent);
    card->setObjectName(QStringLiteral("card"));
    return card;
}

QLabel *makePageTitle(const QString &text, QWidget *parent) {
    auto *label = new QLabel(text, parent);
    label->setObjectName(QStringLiteral("pageTitle"));
    return label;
}

QLabel *makeHint(const QString &text, QWidget *parent) {
    auto *label = new QLabel(text, parent);
    label->setObjectName(QStringLiteral("hint"));
    label->setWordWrap(true);
    return label;
}

QLabel *makeCardTitle(const QString &text, QWidget *parent) {
    auto *label = new QLabel(text, parent);
    label->setObjectName(QStringLiteral("cardTitle"));
    return label;
}

QLabel *makePageTitle(const char *source, QWidget *parent) {
    auto *label = makePageTitle(QString(), parent);
    I18n::bind(label, &QLabel::setText, source);
    return label;
}

QLabel *makeHint(const char *source, QWidget *parent) {
    auto *label = makeHint(QString(), parent);
    I18n::bind(label, &QLabel::setText, source);
    return label;
}

QLabel *makeCardTitle(const char *source, QWidget *parent) {
    auto *label = makeCardTitle(QString(), parent);
    I18n::bind(label, &QLabel::setText, source);
    return label;
}

QFrame *makeSeparator(QWidget *parent) {
    auto *line = new QFrame(parent);
    line->setObjectName(QStringLiteral("line"));
    line->setFrameShape(QFrame::NoFrame);
    return line;
}

QString formatDeviceId(const QString &id) {
    if (id.size() != 9)
        return id;
    return id.left(3) + QLatin1Char(' ') + id.mid(3, 3) + QLatin1Char(' ') + id.right(3);
}

struct FavoriteDevice {
    QString id;
    QString alias;
    QString code;
};

QList<FavoriteDevice> loadFavorites() {
    QSettings store;
    QList<FavoriteDevice> items;
    const QByteArray raw = store.value(QStringLiteral("favorites/items")).toByteArray();
    if (!raw.isEmpty()) {
        const QJsonDocument doc = QJsonDocument::fromJson(raw);
        if (doc.isArray()) {
            for (const QJsonValue &val : doc.array()) {
                const QJsonObject obj = val.toObject();
                const QString id = obj.value(QStringLiteral("id")).toString().trimmed();
                if (id.isEmpty())
                    continue;
                items.append({
                    id,
                    obj.value(QStringLiteral("alias")).toString().trimmed(),
                    obj.value(QStringLiteral("code")).toString().trimmed(),
                });
            }
        }
    }
    // 兼容已有置顶记录：将 recent/pinned 中尚未落入 favorites/items 的设备自动同步进来。
    const QStringList pinned = store.value(QStringLiteral("recent/pinned")).toStringList();
    bool migrated = false;
    for (const QString &pinId : pinned) {
        const QString clean = pinId.trimmed();
        if (clean.isEmpty())
            continue;
        bool exists = false;
        for (const auto &it : items) {
            if (it.id.compare(clean, Qt::CaseInsensitive) == 0) {
                exists = true;
                break;
            }
        }
        if (!exists) {
            items.append({clean, QString(), QString()});
            migrated = true;
        }
    }
    if (migrated) {
        QJsonArray arr;
        for (const auto &it : items) {
            arr.append(QJsonObject{
                {QStringLiteral("id"), it.id},
                {QStringLiteral("alias"), it.alias},
                {QStringLiteral("code"), it.code},
            });
        }
        store.setValue(QStringLiteral("favorites/items"),
                       QJsonDocument(arr).toJson(QJsonDocument::Compact));
    }
    return items;
}

void saveFavorites(const QList<FavoriteDevice> &items) {
    QJsonArray arr;
    QStringList pinned;
    for (const auto &it : items) {
        const QString id = it.id.trimmed();
        if (id.isEmpty())
            continue;
        arr.append(QJsonObject{
            {QStringLiteral("id"), id},
            {QStringLiteral("alias"), it.alias.trimmed()},
            {QStringLiteral("code"), it.code.trimmed()},
        });
        pinned.append(id);
    }
    QSettings store;
    store.setValue(QStringLiteral("favorites/items"),
                   QJsonDocument(arr).toJson(QJsonDocument::Compact));
    store.setValue(QStringLiteral("recent/pinned"), pinned);
}

int findFavoriteIndex(const QList<FavoriteDevice> &items, const QString &id) {
    for (int i = 0; i < items.size(); ++i) {
        if (items.at(i).id.compare(id, Qt::CaseInsensitive) == 0)
            return i;
    }
    return -1;
}

} // namespace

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
        if (m_customCode)
            m_customCode->setVisible(m_mode != QStringLiteral("temporary"));
        updatePairHint();
        emitPairingPolicy();
    });
    modeRow->addWidget(m_pairModeButton);

    m_customCode = new QLineEdit(selfBody);
    m_customCode->setObjectName(QStringLiteral("customCodeInput"));
    I18n::bind(m_customCode, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "6位自定义码"));
    m_customCode->setMaxLength(6);
    m_customCode->setFixedWidth(96);
    m_customCode->setFixedHeight(22);
    m_customCode->setValidator(new QRegularExpressionValidator(
        QRegularExpression(QStringLiteral("[0-9]{0,6}")), m_customCode));
    m_customCode->setVisible(false);
    connect(m_customCode, &QLineEdit::editingFinished, this, [this] {
        const QString value = m_customCode->text().trimmed();
        if (value == m_customCodeValue)
            return;
        m_customCodeValue = value;
        updatePairHint();
        emitPairingPolicy();
    });
    modeRow->addWidget(m_customCode);
    modeRow->addStretch();
    codeCol->addLayout(modeRow);

    auto *codeRow = new QHBoxLayout();
    codeRow->setContentsMargins(0, 0, 0, 0);
    codeRow->setSpacing(8);
    m_pairCode = new QLabel(selfBody);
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
        m_pairVisible = !m_pairVisible;
        updatePairDisplay();
    });
    codeRow->addWidget(m_pairToggleButton, 0, Qt::AlignVCenter);

    // 刷新策略齿轮：立即刷新是动作，下面五个是互斥的刷新间隔。
    m_refreshMenu = new QMenu(this);
    QAction *refreshNow = m_refreshMenu->addAction(QString());
    I18n::bind(refreshNow, &QAction::setText, QT_TRANSLATE_NOOP("NyaDesk", "立即刷新"));
    connect(refreshNow, &QAction::triggered, this, &AssistPage::pairingRequested);
    m_refreshMenu->addSeparator();
    m_refreshGroup = new QActionGroup(this);
    m_refreshGroup->setExclusive(true);
    const QStringList refreshKeys = {
        QStringLiteral("after_session"), QStringLiteral("1h"), QStringLiteral("12h"),
        QStringLiteral("24h"), QStringLiteral("off"),
    };
    static const char *const refreshLabels[] = {
        QT_TRANSLATE_NOOP("NyaDesk", "每次远控结束"), QT_TRANSLATE_NOOP("NyaDesk", "每小时"),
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
        if (!m_pairCodeRaw.isEmpty())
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
    m_pairCodeRaw = code.trimmed();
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
    if (m_customCode) {
        const QSignalBlocker blockCustom(m_customCode);
        m_customCode->setText(m_customCodeValue);
        m_customCode->setVisible(m_mode != QStringLiteral("temporary"));
    }
    updatePairHint();
}

// 刷新策略决定码多久换一次，提示文案要跟着变。
void AssistPage::updatePairHint() {
    if (!m_pairHint)
        return;
    if (m_pairCodeRaw.isEmpty()) {
        m_pairHint->setText(I18n::tr("连接信令服务器后自动生成验证码"));
        return;
    }
    if ((m_mode == QStringLiteral("custom") || m_mode == QStringLiteral("both"))
        && m_customCodeValue.isEmpty()) {
        m_pairHint->setText(I18n::tr("请先填写 6 位自定义验证码"));
        return;
    }
    if (m_mode == QStringLiteral("custom")) {
        m_pairHint->setText(I18n::tr("自定义验证码长期有效"));
        return;
    }
    if (m_refresh == QStringLiteral("1h")) {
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
        m_pairCode->setStyleSheet(
            QStringLiteral("font-size:19px;font-weight:700;letter-spacing:3px;"));
        m_pairCode->setText(QString(8, QChar(0x2022)));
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
    addRecent(text);
    // 若该设备在收藏中配置了验证码，自动携带以支持一键直连；否则走对方弹窗确认。
    QString savedCode;
    const QList<FavoriteDevice> favs = loadFavorites();
    const int idx = findFavoriteIndex(favs, text);
    if (idx >= 0)
        savedCode = favs.at(idx).code;
    emit connectRequested(text, savedCode);
}

void AssistPage::addRecent(const QString &id) {
    QSettings settings;
    QStringList list = settings.value(QStringLiteral("recent/devices")).toStringList();
    list.removeAll(id);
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
    const QStringList list = settings.value(QStringLiteral("recent/devices")).toStringList();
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

FavoritesPage::FavoritesPage(QWidget *parent) : QWidget(parent) {
    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(32, 22, 32, 24);
    root->setSpacing(16);

    auto *headRow = new QHBoxLayout();
    headRow->setContentsMargins(0, 0, 0, 0);
    headRow->addWidget(makePageTitle(QT_TRANSLATE_NOOP("NyaDesk", "收藏设备"), this));
    headRow->addStretch();

    auto *addButton = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "添加收藏设备"), this);
    addButton->setObjectName(QStringLiteral("outlineBtn"));
    addButton->setFixedHeight(34);
    addButton->setMinimumWidth(116);
    addButton->setCursor(Qt::PointingHandCursor);
    connect(addButton, &QPushButton::clicked, this, [this] { openEditor(); });
    headRow->addWidget(addButton);
    root->addLayout(headRow);

    auto *scroll = new QScrollArea(this);
    scroll->setObjectName(QStringLiteral("favScroll"));
    scroll->setWidgetResizable(true);
    scroll->setFrameShape(QFrame::NoFrame);
    scroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);

    m_listHost = new QWidget(scroll);
    m_listLayout = new QVBoxLayout(m_listHost);
    m_listLayout->setContentsMargins(0, 0, 0, 0);
    m_listLayout->setSpacing(10);
    scroll->setWidget(m_listHost);

    root->addWidget(scroll, 1);

    rebuildList();
}

void FavoritesPage::reload() {
    rebuildList();
}

void FavoritesPage::setBusy(bool busy) {
    if (m_busy == busy)
        return;
    m_busy = busy;
    rebuildList();
}

void FavoritesPage::openEditor(const QString &existingId) {
    QList<FavoriteDevice> favs = loadFavorites();
    const int existingIdx = existingId.isEmpty() ? -1 : findFavoriteIndex(favs, existingId);
    const bool isEdit = existingIdx >= 0;

    QDialog dialog(this);
    dialog.setObjectName(QStringLiteral("favDialog"));
    dialog.setWindowTitle(isEdit ? I18n::tr("编辑收藏设备") : I18n::tr("添加收藏设备"));
    dialog.setModal(true);
    dialog.setFixedWidth(380);

    auto *layout = new QVBoxLayout(&dialog);
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(10);

    layout->addWidget(makeCardTitle(
        isEdit ? I18n::tr("编辑收藏设备") : I18n::tr("添加收藏设备"), &dialog));
    layout->addSpacing(4);

    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "设备ID"), &dialog));
    auto *idEdit = new QLineEdit(&dialog);
    I18n::bind(idEdit, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "请输入 9 位设备ID"));
    idEdit->setFixedHeight(34);
    if (isEdit)
        idEdit->setText(favs.at(existingIdx).id);
    layout->addWidget(idEdit);

    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "备注名称（选填）"), &dialog));
    auto *aliasEdit = new QLineEdit(&dialog);
    I18n::bind(aliasEdit, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "留空则直接显示设备ID"));
    aliasEdit->setFixedHeight(34);
    if (isEdit)
        aliasEdit->setText(favs.at(existingIdx).alias);
    layout->addWidget(aliasEdit);

    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "设备验证码（选填，填写后可一键免确认直连）"), &dialog));
    auto *codeEdit = new QLineEdit(&dialog);
    I18n::bind(codeEdit, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "6 位设备验证码（选填）"));
    codeEdit->setMaxLength(6);
    codeEdit->setFixedHeight(34);
    codeEdit->setEchoMode(QLineEdit::Password);
    if (isEdit)
        codeEdit->setText(favs.at(existingIdx).code);
    layout->addWidget(codeEdit);

    auto *errorLabel = new QLabel(&dialog);
    errorLabel->setObjectName(QStringLiteral("errorLabel"));
    errorLabel->hide();
    layout->addWidget(errorLabel);

    layout->addSpacing(8);
    auto *btnRow = new QHBoxLayout();
    btnRow->setSpacing(10);
    btnRow->addStretch();
    auto *cancelBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "取消"), &dialog);
    cancelBtn->setObjectName(QStringLiteral("outlineBtn"));
    cancelBtn->setFixedSize(80, 32);
    cancelBtn->setCursor(Qt::PointingHandCursor);
    connect(cancelBtn, &QPushButton::clicked, &dialog, &QDialog::reject);
    btnRow->addWidget(cancelBtn);

    auto *saveBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "保存"), &dialog);
    saveBtn->setObjectName(QStringLiteral("primary"));
    saveBtn->setFixedSize(80, 32);
    saveBtn->setCursor(Qt::PointingHandCursor);
    saveBtn->setDefault(true);
    connect(saveBtn, &QPushButton::clicked, &dialog, [&] {
        QString cleanId = idEdit->text().simplified();
        cleanId.remove(QLatin1Char(' '));
        if (cleanId.isEmpty()) {
            errorLabel->setText(I18n::tr("请输入设备ID"));
            errorLabel->show();
            idEdit->setFocus();
            return;
        }
        const QString alias = aliasEdit->text().trimmed();
        const QString code = codeEdit->text().trimmed();

        QList<FavoriteDevice> next = loadFavorites();
        const int dupIdx = findFavoriteIndex(next, cleanId);
        if (isEdit) {
            const int curIdx = findFavoriteIndex(next, existingId);
            if (curIdx >= 0) {
                if (dupIdx >= 0 && dupIdx != curIdx)
                    next.removeAt(dupIdx);
                const int targetIdx = findFavoriteIndex(next, existingId);
                if (targetIdx >= 0)
                    next[targetIdx] = {cleanId, alias, code};
            }
        } else {
            if (dupIdx >= 0) {
                next[dupIdx] = {cleanId, alias, code};
            } else {
                next.prepend({cleanId, alias, code});
            }
        }
        saveFavorites(next);
        dialog.accept();
    });
    btnRow->addWidget(saveBtn);
    layout->addLayout(btnRow);

    if (dialog.exec() == QDialog::Accepted) {
        rebuildList();
        emit favoritesChanged();
    }
}

void FavoritesPage::rebuildList() {
    if (!m_listLayout || !m_listHost)
        return;
    while (QLayoutItem *item = m_listLayout->takeAt(0)) {
        if (QWidget *w = item->widget())
            w->deleteLater();
        delete item;
    }

    const QList<FavoriteDevice> favs = loadFavorites();
    if (favs.isEmpty()) {
        auto *emptyCard = makeCard(m_listHost);
        auto *emptyLayout = new QVBoxLayout(emptyCard);
        emptyLayout->setContentsMargins(24, 40, 24, 40);
        emptyLayout->setSpacing(8);
        auto *title = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "暂无收藏设备"), emptyCard);
        title->setAlignment(Qt::AlignCenter);
        title->setObjectName(QStringLiteral("favoriteEmpty"));
        auto *hint = makeHint(QT_TRANSLATE_NOOP("NyaDesk", "点击右上角「添加收藏设备」，或在「开始协助」的最近连接中点亮星标收藏"),
            emptyCard);
        hint->setAlignment(Qt::AlignCenter);
        emptyLayout->addWidget(title);
        emptyLayout->addWidget(hint);
        m_listLayout->addWidget(emptyCard);
        m_listLayout->addStretch();
        return;
    }

    for (const FavoriteDevice &fav : favs) {
        auto *card = new QFrame(m_listHost);
        card->setObjectName(QStringLiteral("favCard"));
        card->setFixedHeight(66);

        auto *row = new QHBoxLayout(card);
        row->setContentsMargins(18, 0, 16, 0);
        row->setSpacing(14);

        auto *badge = new QLabel(card);
        badge->setObjectName(QStringLiteral("favBadge"));
        badge->setFixedSize(34, 34);
        badge->setAlignment(Qt::AlignCenter);
        AppStyle::bindPixmap(badge, QStringLiteral("win-grid"), QColor(0xff, 0xff, 0xff), 18);
        row->addWidget(badge);

        const QString labelText = fav.alias.isEmpty() ? fav.id : fav.alias;
        auto *nameLabel = new QLabel(labelText, card);
        nameLabel->setObjectName(QStringLiteral("favName"));
        if (!fav.alias.isEmpty())
            nameLabel->setToolTip(I18n::tr("设备ID：%1").arg(fav.id));
        row->addWidget(nameLabel);
        row->addStretch();

        auto *connectBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "连接"), card);
        connectBtn->setObjectName(QStringLiteral("outlineBtn"));
        connectBtn->setFixedSize(72, 30);
        connectBtn->setCursor(Qt::PointingHandCursor);
        connectBtn->setEnabled(!m_busy);
        const QString devId = fav.id;
        const QString devCode = fav.code;
        connect(connectBtn, &QPushButton::clicked, this, [this, devId, devCode] {
            // 同步写入最近连接，保持两侧记录一致。
            QSettings store;
            QStringList recents = store.value(QStringLiteral("recent/devices")).toStringList();
            recents.removeAll(devId);
            recents.prepend(devId);
            while (recents.size() > 8)
                recents.removeLast();
            store.setValue(QStringLiteral("recent/devices"), recents);
            emit favoritesChanged();
            emit connectRequested(devId, devCode);
        });
        row->addWidget(connectBtn);

        auto *moreBtn = new QPushButton(card);
        moreBtn->setObjectName(QStringLiteral("iconFlat"));
        AppStyle::bindColorIcon(moreBtn, QStringLiteral("more"), QColor(0x26, 0x2a, 0x30), 16);
        moreBtn->setIconSize(QSize(16, 16));
        moreBtn->setFixedSize(28, 28);
        moreBtn->setCursor(Qt::PointingHandCursor);
        I18n::bind(moreBtn, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "更多操作"));
        connect(moreBtn, &QPushButton::clicked, this, [this, moreBtn, devId] {
            QMenu menu(this);
            QAction *editAct = menu.addAction(
                Icons::icon(QStringLiteral("edit"), QColor(0x3c, 0x40, 0x48), 14),
                I18n::tr("编辑"));
            QAction *delAct = menu.addAction(
                Icons::icon(QStringLiteral("trash"), QColor(0x3c, 0x40, 0x48), 14),
                I18n::tr("删除设备"));
            QAction *chosen = menu.exec(
                moreBtn->mapToGlobal(QPoint(0, moreBtn->height() + 4)));
            if (chosen == editAct) {
                openEditor(devId);
            } else if (chosen == delAct) {
                QList<FavoriteDevice> next = loadFavorites();
                const int idx = findFavoriteIndex(next, devId);
                if (idx >= 0) {
                    next.removeAt(idx);
                    saveFavorites(next);
                    rebuildList();
                    emit favoritesChanged();
                }
            }
        });
        row->addWidget(moreBtn);

        m_listLayout->addWidget(card);
    }
    m_listLayout->addStretch();
}

namespace {

#ifdef Q_OS_WIN
constexpr auto kWinRunRegPath =
    "HKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr auto kWinRunValueName = "NyaDesk";

bool isWindowsAutoStartEnabled() {
    QSettings reg(QString::fromLatin1(kWinRunRegPath), QSettings::NativeFormat);
    return !reg.value(QString::fromLatin1(kWinRunValueName)).toString().trimmed().isEmpty();
}

void setWindowsAutoStartEnabled(bool enabled) {
    QSettings reg(QString::fromLatin1(kWinRunRegPath), QSettings::NativeFormat);
    if (enabled) {
        const QString exe = QDir::toNativeSeparators(QCoreApplication::applicationFilePath());
        reg.setValue(QString::fromLatin1(kWinRunValueName),
                     QStringLiteral("\"%1\"").arg(exe));
    } else {
        reg.remove(QString::fromLatin1(kWinRunValueName));
    }
    reg.sync();
}
#else
bool isWindowsAutoStartEnabled() { return false; }
void setWindowsAutoStartEnabled(bool) {}
#endif

QFrame *makeSettingsCard(QWidget *parent) {
    auto *card = new QFrame(parent);
    card->setObjectName(QStringLiteral("settingsCard"));
    return card;
}

QWidget *makeSettingsRow(QWidget *parent, const QString &iconName, const char *title,
                         const char *subtitle, QWidget *rightWidget, bool indentWithoutIcon = false) {
    auto *row = new QWidget(parent);
    auto *layout = new QHBoxLayout(row);
    layout->setContentsMargins(20, 15, 20, 15);
    layout->setSpacing(14);
    row->setMinimumHeight(subtitle ? 68 : 60);

    if (!iconName.isEmpty()) {
        auto *iconLbl = new QLabel(row);
        iconLbl->setFixedSize(22, 22);
        iconLbl->setAlignment(Qt::AlignCenter);
        iconLbl->setStyleSheet(QStringLiteral("background:transparent;"));
        AppStyle::bindPixmap(iconLbl, iconName, QColor(0x1f, 0x23, 0x29), 20);
        layout->addWidget(iconLbl, 0, Qt::AlignVCenter);
    } else if (indentWithoutIcon) {
        layout->addSpacing(36);
    }

    auto *textCol = new QVBoxLayout();
    textCol->setContentsMargins(0, 0, 0, 0);
    textCol->setSpacing(3);
    auto *titleLbl = I18n::make<QLabel>(title, row);
    titleLbl->setObjectName(QStringLiteral("settingsRowTitle"));
    titleLbl->setWordWrap(true);
    textCol->addWidget(titleLbl);
    if (subtitle) {
        auto *subLbl = I18n::make<QLabel>(subtitle, row);
        subLbl->setObjectName(QStringLiteral("settingsRowSub"));
        subLbl->setWordWrap(true);
        textCol->addWidget(subLbl);
    }
    layout->addLayout(textCol, 1);

    if (rightWidget)
        layout->addWidget(rightWidget, 0, Qt::AlignVCenter);

    return row;
}

void addTranslatedItem(QComboBox *box, const char *source, const QVariant &data = {}) {
    const int index = box->count();
    box->addItem(QString(), data);
    I18n::update(box, [box, index, source] { box->setItemText(index, I18n::tr(source)); });
}

QWidget *makeSwitchControl(QWidget *parent, SwitchButton **outSwitch, bool initialState) {
    auto *box = new QWidget(parent);
    box->setStyleSheet(QStringLiteral("background:transparent;"));
    auto *layout = new QHBoxLayout(box);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(10);

    auto *stateLbl = new QLabel(box);
    stateLbl->setObjectName(QStringLiteral("settingsState"));
    auto *sw = new SwitchButton(box);
    sw->setChecked(initialState);
    sw->setProperty("_stateLabel", QVariant::fromValue<QObject *>(stateLbl));
    I18n::update(stateLbl, [stateLbl, sw] {
        stateLbl->setText(sw->isChecked() ? I18n::tr("开") : I18n::tr("关"));
    });
    QObject::connect(sw, &QAbstractButton::toggled, stateLbl, [stateLbl](bool checked) {
        stateLbl->setText(checked ? I18n::tr("开") : I18n::tr("关"));
    });
    layout->addWidget(stateLbl);
    layout->addWidget(sw);

    if (outSwitch)
        *outSwitch = sw;
    return box;
}

void setSwitchCheckedSilent(SwitchButton *sw, bool checked) {
    if (!sw)
        return;
    {
        const QSignalBlocker block(sw);
        sw->setChecked(checked);
    }
    if (auto *lbl = qobject_cast<QLabel *>(sw->property("_stateLabel").value<QObject *>()))
        lbl->setText(checked ? I18n::tr("开") : I18n::tr("关"));
}

QScrollArea *makeTabScroll(QWidget *parent, QVBoxLayout **outLayout) {
    auto *scroll = new QScrollArea(parent);
    scroll->setObjectName(QStringLiteral("settingsScroll"));
    scroll->setWidgetResizable(true);
    scroll->setFrameShape(QFrame::NoFrame);
    scroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);

    auto *host = new QWidget(scroll);
    auto *layout = new QVBoxLayout(host);
    layout->setContentsMargins(0, 8, 4, 16);
    layout->setSpacing(10);
    scroll->setWidget(host);
    if (outLayout)
        *outLayout = layout;
    return scroll;
}

} // namespace

void SettingsPage::applySystemSleepPolicy(bool preventSleep) {
#ifdef Q_OS_WIN
    if (preventSleep)
        SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED);
    else
        SetThreadExecutionState(ES_CONTINUOUS);
#else
    Q_UNUSED(preventSleep);
#endif
}

QString SettingsPage::defaultSaveDir() {
    QString dir = QSettings().value(QStringLiteral("settings/save_dir")).toString().trimmed();
    if (dir.isEmpty())
        dir = QStandardPaths::writableLocation(QStandardPaths::PicturesLocation);
    if (dir.isEmpty())
        dir = QDir::homePath();
    return QDir::toNativeSeparators(dir);
}

SettingsPage::SettingsPage(QWidget *parent) : QWidget(parent) {
    QSettings store;
    const bool preventSleep = store.value(QStringLiteral("settings/prevent_sleep"), true).toBool();
    applySystemSleepPolicy(preventSleep);

    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(32, 22, 32, 16);
    root->setSpacing(0);

    root->addWidget(makePageTitle(QT_TRANSLATE_NOOP("NyaDesk", "设置"), this));
    root->addSpacing(14);

    // --- 顶部下划线标签栏（常规 · 安全 · 画质 · 网络） ---
    auto *tabBar = new QFrame(this);
    tabBar->setObjectName(QStringLiteral("settingsTabBar"));
    auto *tabRow = new QHBoxLayout(tabBar);
    tabRow->setContentsMargins(0, 0, 0, 0);
    tabRow->setSpacing(28);

    static const char *const tabNames[] = {
        QT_TRANSLATE_NOOP("NyaDesk", "常规"), QT_TRANSLATE_NOOP("NyaDesk", "安全"),
        QT_TRANSLATE_NOOP("NyaDesk", "画质"), QT_TRANSLATE_NOOP("NyaDesk", "网络"),
    };
    for (int i = 0; i < int(std::size(tabNames)); ++i) {
        auto *col = new QVBoxLayout();
        col->setContentsMargins(0, 0, 0, 0);
        col->setSpacing(4);
        auto *btn = I18n::make<QPushButton>(tabNames[i], tabBar);
        btn->setObjectName(QStringLiteral("settingsTab"));
        btn->setCheckable(true);
        btn->setCursor(Qt::PointingHandCursor);
        btn->setSizePolicy(QSizePolicy::Maximum, QSizePolicy::Fixed);
        connect(btn, &QPushButton::clicked, this, [this, i] { selectTab(i); });
        col->addWidget(btn, 0, Qt::AlignHCenter);

        auto *bar = new QFrame(tabBar);
        bar->setFixedSize(18, 3);
        bar->setStyleSheet(QStringLiteral("background:#3370ff;border-radius:1.5px;"));
        col->addWidget(bar, 0, Qt::AlignHCenter);

        m_tabButtons.append(btn);
        m_tabIndicators.append(bar);
        tabRow->addLayout(col);
    }
    tabRow->addStretch();
    root->addWidget(tabBar);
    root->addSpacing(8);

    m_tabs = new QStackedWidget(this);
    root->addWidget(m_tabs, 1);

    // =========================================================================
    // Tab 0: 常规
    // =========================================================================
    QVBoxLayout *genLayout = nullptr;
    m_tabs->addWidget(makeTabScroll(m_tabs, &genLayout));

    {
        auto *card = makeSettingsCard(m_tabs);
        auto *layout = new QVBoxLayout(card);
        layout->setContentsMargins(0, 0, 0, 0);
        layout->setSpacing(0);
        auto *prefs = Preferences::instance();

        auto *language = new QComboBox(card);
        language->setObjectName(QStringLiteral("languageSelector"));
        language->addItem(I18n::tr("跟随系统"), QStringLiteral("system"));
        addTranslatedItem(language, QT_TRANSLATE_NOOP("NyaDesk", "简体中文"), QStringLiteral("zh_CN"));
        addTranslatedItem(language, QT_TRANSLATE_NOOP("NyaDesk", "繁體中文"), QStringLiteral("zh_TW"));
        language->addItem(QStringLiteral("English"), QStringLiteral("en"));
        addTranslatedItem(language, QT_TRANSLATE_NOOP("NyaDesk", "日本語"), QStringLiteral("ja"));
        language->setCurrentIndex(language->findData(prefs->language()));
        I18n::update(language, [language] {
            language->setItemText(0, I18n::tr("跟随系统"));
            language->setAccessibleName(I18n::tr("界面语言"));
        });
        connect(language, &QComboBox::activated, this, [language, prefs](int index) {
            prefs->setLanguage(language->itemData(index).toString());
        });
        layout->addWidget(makeSettingsRow(card, QStringLiteral("globe"),
                                         QT_TRANSLATE_NOOP("NyaDesk", "界面语言"), nullptr, language));
        layout->addWidget(makeSeparator(card));

        auto *theme = new QComboBox(card);
        theme->setObjectName(QStringLiteral("themeSelector"));
        theme->addItem(QString(), QStringLiteral("system"));
        theme->addItem(QString(), QStringLiteral("light"));
        theme->addItem(QString(), QStringLiteral("dark"));
        theme->setCurrentIndex(theme->findData(prefs->theme()));
        I18n::update(theme, [theme] {
            theme->setItemText(0, I18n::tr("跟随系统"));
            theme->setItemText(1, I18n::tr("浅色"));
            theme->setItemText(2, I18n::tr("深色"));
            theme->setAccessibleName(I18n::tr("外观"));
        });
        connect(theme, &QComboBox::activated, this, [theme, prefs](int index) {
            prefs->setTheme(theme->itemData(index).toString());
        });
        layout->addWidget(makeSettingsRow(card, QStringLiteral("monitor-sun"),
                                         QT_TRANSLATE_NOOP("NyaDesk", "外观"), nullptr, theme));
        genLayout->addWidget(card);
    }

    // 1. 开机自动启动
    {
        auto *card = makeSettingsCard(m_tabs);
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(0, 0, 0, 0);
        cl->setSpacing(0);
        auto *swCtrl = makeSwitchControl(card, &m_autoStart, isWindowsAutoStartEnabled());
        connect(m_autoStart, &QAbstractButton::toggled, this, [](bool checked) {
            setWindowsAutoStartEnabled(checked);
        });
        cl->addWidget(makeSettingsRow(card, QStringLiteral("monitor-check"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "开机自动启动"), {}, swCtrl));
        genLayout->addWidget(card);
    }

    // 2. 防止电脑休眠
    {
        auto *card = makeSettingsCard(m_tabs);
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(0, 0, 0, 0);
        cl->setSpacing(0);
        auto *swCtrl = makeSwitchControl(card, &m_preventSleep, preventSleep);
        connect(m_preventSleep, &QAbstractButton::toggled, this, [](bool checked) {
            QSettings s;
            s.setValue(QStringLiteral("settings/prevent_sleep"), checked);
            applySystemSleepPolicy(checked);
        });
        cl->addWidget(makeSettingsRow(
            card, QStringLiteral("monitor-sun"), QT_TRANSLATE_NOOP("NyaDesk", "防止电脑休眠"),
            QT_TRANSLATE_NOOP("NyaDesk", "休眠将导致电脑无法远程控制（强烈推荐开启）"), swCtrl));
        genLayout->addWidget(card);
    }

    // 3. 远程协助剪贴板识别
    {
        auto *card = makeSettingsCard(m_tabs);
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(0, 0, 0, 0);
        cl->setSpacing(0);
        const bool clipDetect =
            store.value(QStringLiteral("settings/clipboard_detect"), true).toBool();
        auto *swCtrl = makeSwitchControl(card, &m_clipboardDetect, clipDetect);
        connect(m_clipboardDetect, &QAbstractButton::toggled, this, [](bool checked) {
            QSettings s;
            s.setValue(QStringLiteral("settings/clipboard_detect"), checked);
        });
        cl->addWidget(makeSettingsRow(
            card, QStringLiteral("clipboard"), QT_TRANSLATE_NOOP("NyaDesk", "远程协助剪贴板识别"),
            QT_TRANSLATE_NOOP("NyaDesk", "开启后，可检测剪贴板中邀请协助的信息，快速发起远控"), swCtrl));
        genLayout->addWidget(card);
    }

    // 4. 截图与文件存储路径
    {
        auto *card = makeSettingsCard(m_tabs);
        auto *row = new QHBoxLayout(card);
        row->setContentsMargins(20, 15, 20, 15);
        row->setSpacing(14);
        card->setMinimumHeight(68);

        auto *iconLbl = new QLabel(card);
        iconLbl->setFixedSize(22, 22);
        iconLbl->setAlignment(Qt::AlignCenter);
        iconLbl->setStyleSheet(QStringLiteral("background:transparent;"));
        AppStyle::bindPixmap(iconLbl, QStringLiteral("folder-down"), QColor(0x1f, 0x23, 0x29), 20);
        row->addWidget(iconLbl, 0, Qt::AlignVCenter);

        auto *textCol = new QVBoxLayout();
        textCol->setContentsMargins(0, 0, 0, 0);
        textCol->setSpacing(3);
        auto *titleLbl = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "截图与文件存储路径"), card);
        titleLbl->setObjectName(QStringLiteral("settingsRowTitle"));
        textCol->addWidget(titleLbl);
        m_saveDirLabel = new QLabel(defaultSaveDir(), card);
        m_saveDirLabel->setObjectName(QStringLiteral("settingsRowSub"));
        m_saveDirLabel->setTextInteractionFlags(Qt::TextSelectableByMouse);
        textCol->addWidget(m_saveDirLabel);
        row->addLayout(textCol, 1);

        auto *editDirBtn = new QPushButton(card);
        editDirBtn->setObjectName(QStringLiteral("iconFlat"));
        AppStyle::bindColorIcon(editDirBtn, QStringLiteral("edit"), QColor(0x3c, 0x40, 0x48), 16);
        editDirBtn->setIconSize(QSize(16, 16));
        editDirBtn->setFixedSize(30, 30);
        editDirBtn->setCursor(Qt::PointingHandCursor);
        I18n::bind(editDirBtn, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "更改存储路径"));
        connect(editDirBtn, &QPushButton::clicked, this, [this] {
            const QString picked = QFileDialog::getExistingDirectory(
                this, I18n::tr("选择存储路径"), defaultSaveDir());
            if (picked.isEmpty())
                return;
            const QString native = QDir::toNativeSeparators(picked);
            QSettings s;
            s.setValue(QStringLiteral("settings/save_dir"), native);
            m_saveDirLabel->setText(native);
        });
        row->addWidget(editDirBtn, 0, Qt::AlignVCenter);

        auto *openDirBtn = new QPushButton(card);
        openDirBtn->setObjectName(QStringLiteral("iconFlat"));
        AppStyle::bindColorIcon(openDirBtn, QStringLiteral("folder"), QColor(0x3c, 0x40, 0x48), 16);
        openDirBtn->setIconSize(QSize(16, 16));
        openDirBtn->setFixedSize(30, 30);
        openDirBtn->setCursor(Qt::PointingHandCursor);
        I18n::bind(openDirBtn, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "打开文件夹"));
        connect(openDirBtn, &QPushButton::clicked, this, [] {
            const QString dir = defaultSaveDir();
            QDir().mkpath(dir);
            QDesktopServices::openUrl(QUrl::fromLocalFile(dir));
        });
        row->addWidget(openDirBtn, 0, Qt::AlignVCenter);

        genLayout->addWidget(card);
    }

    // 5. 关闭窗口时
    {
        auto *card = makeSettingsCard(m_tabs);
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(0, 0, 0, 0);
        cl->setSpacing(0);
        m_closeAction = new QComboBox(card);
        addTranslatedItem(m_closeAction, QT_TRANSLATE_NOOP("NyaDesk", "隐藏至系统托盘"), QStringLiteral("tray"));
        addTranslatedItem(m_closeAction, QT_TRANSLATE_NOOP("NyaDesk", "直接退出程序"), QStringLiteral("quit"));
        m_closeAction->setMinimumWidth(182);
        const bool minToTray =
            store.value(QStringLiteral("settings/minimize_to_tray"), true).toBool();
        m_closeAction->setCurrentIndex(minToTray ? 0 : 1);
        connect(m_closeAction, &QComboBox::currentIndexChanged, this, [this](int) {
            QSettings s;
            s.setValue(QStringLiteral("settings/minimize_to_tray"),
                       m_closeAction->currentData().toString() == QStringLiteral("tray"));
        });
        cl->addWidget(makeSettingsRow(card, QStringLiteral("layout"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "关闭窗口时"), {}, m_closeAction));
        genLayout->addWidget(card);
    }

    genLayout->addStretch();

    // =========================================================================
    // Tab 1: 安全
    // =========================================================================
    QVBoxLayout *secLayout = nullptr;
    m_tabs->addWidget(makeTabScroll(m_tabs, &secLayout));

    // 1. 允许他人远程协助
    {
        auto *card = makeSettingsCard(m_tabs);
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(0, 0, 0, 0);
        cl->setSpacing(0);
        auto *swCtrl = makeSwitchControl(card, &m_allowRemote, false);
        connect(m_allowRemote, &QAbstractButton::toggled, this, [this](bool checked) {
            emit policyChanged(checked);
        });
        cl->addWidget(makeSettingsRow(card, QStringLiteral("shield"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "允许他人远程协助"), {}, swCtrl));
        secLayout->addWidget(card);
    }

    // 2. 分组卡片：远程协助连接本设备的方式 · 验证码连接 · 自定义验证码
    {
        auto *card = makeSettingsCard(m_tabs);
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(0, 0, 0, 0);
        cl->setSpacing(0);

        auto *connWay = new QComboBox(card);
        addTranslatedItem(connWay, QT_TRANSLATE_NOOP("NyaDesk", "验证码连接"));
        connWay->setMinimumWidth(132);
        cl->addWidget(makeSettingsRow(
            card, QStringLiteral("lock"), QT_TRANSLATE_NOOP("NyaDesk", "远程协助连接本设备的方式"),
            QT_TRANSLATE_NOOP("NyaDesk", "通过本机【设备 ID】和【设备验证码】即可发起远程协助"), connWay));

        cl->addWidget(makeSeparator(card));

        m_pairModeCombo = new QComboBox(card);
        addTranslatedItem(m_pairModeCombo, QT_TRANSLATE_NOOP("NyaDesk", "仅使用临时验证码"), QStringLiteral("temporary"));
        addTranslatedItem(m_pairModeCombo, QT_TRANSLATE_NOOP("NyaDesk", "仅使用自定义验证码"), QStringLiteral("custom"));
        addTranslatedItem(m_pairModeCombo, QT_TRANSLATE_NOOP("NyaDesk", "同时使用两种验证码"), QStringLiteral("both"));
        m_pairModeCombo->setMinimumWidth(208);
        connect(m_pairModeCombo, &QComboBox::currentIndexChanged, this, [this](int) {
            m_mode = m_pairModeCombo->currentData().toString();
            emit pairingPolicyChanged(m_refresh, m_mode, m_customCodeValue);
        });
        cl->addWidget(makeSettingsRow(card, {}, QT_TRANSLATE_NOOP("NyaDesk", "验证码连接"), {},
                                      m_pairModeCombo, true));

        cl->addWidget(makeSeparator(card));

        auto *customRow = new QWidget(card);
        auto *customLayout = new QHBoxLayout(customRow);
        customLayout->setContentsMargins(20, 15, 20, 15);
        customLayout->setSpacing(14);
        customRow->setMinimumHeight(60);
        customLayout->addSpacing(36);
        auto *customTextCol = new QVBoxLayout();
        customTextCol->setContentsMargins(0, 0, 0, 0);
        customTextCol->setSpacing(2);
        auto *customTitle = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "自定义验证码"), customRow);
        customTitle->setObjectName(QStringLiteral("settingsRowTitle"));
        customTextCol->addWidget(customTitle);
        m_customCodeState = new QLabel(customRow);
        m_customCodeState->setObjectName(QStringLiteral("settingsRowSub"));
        customTextCol->addWidget(m_customCodeState);
        customLayout->addLayout(customTextCol, 1);
        auto *editCodeBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "修改"), customRow);
        editCodeBtn->setObjectName(QStringLiteral("outlineBtn"));
        editCodeBtn->setFixedSize(76, 30);
        editCodeBtn->setCursor(Qt::PointingHandCursor);
        connect(editCodeBtn, &QPushButton::clicked, this, &SettingsPage::openCustomCodeDialog);
        customLayout->addWidget(editCodeBtn, 0, Qt::AlignVCenter);
        cl->addWidget(customRow);

        secLayout->addWidget(card);
    }

    // 3. 允许不安全 HTTP 信令
    {
        auto *card = makeSettingsCard(m_tabs);
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(0, 0, 0, 0);
        cl->setSpacing(0);
        auto *swCtrl = makeSwitchControl(card, &m_allowInsecureHttp, false);
        m_allowInsecureHttp->setEnabled(false);
        connect(m_allowInsecureHttp, &QAbstractButton::toggled, this, [this](bool checked) {
            queueNetworkSettings(QJsonObject{{QStringLiteral("allow_insecure_http"), checked}});
            if (checked && m_serverEdited)
                saveNetworkText();
        });
        cl->addWidget(makeSettingsRow(
            card, QStringLiteral("shield-alert"), QT_TRANSLATE_NOOP("NyaDesk", "允许不安全 HTTP 信令"),
            QT_TRANSLATE_NOOP("NyaDesk", "仅测试环境使用：明文传输设备令牌（http 默认仅允许回环地址）"), swCtrl));
        secLayout->addWidget(card);
    }

    // 4. 分组卡片：客户端锁定
    {
        auto *card = makeSettingsCard(m_tabs);
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(0, 0, 0, 0);
        cl->setSpacing(0);

        const bool lockOn = store.value(QStringLiteral("security/client_lock"), false).toBool();
        auto *swCtrl = makeSwitchControl(card, &m_clientLock, lockOn);
        cl->addWidget(makeSettingsRow(
            card, QStringLiteral("lock"), QT_TRANSLATE_NOOP("NyaDesk", "客户端锁定"),
            QT_TRANSLATE_NOOP("NyaDesk", "防止客户端设置被修改，保障数据与使用安全"), swCtrl));

        m_lockDetails = new QWidget(card);
        auto *dl = new QVBoxLayout(m_lockDetails);
        dl->setContentsMargins(0, 0, 0, 0);
        dl->setSpacing(0);

        dl->addWidget(makeSeparator(m_lockDetails));
        const bool hasPwd = !store.value(QStringLiteral("security/lock_hash")).toString().isEmpty();
        m_lockPwdBtn = new QPushButton(
            hasPwd ? I18n::tr("修改") : I18n::tr("设置"), m_lockDetails);
        m_lockPwdBtn->setObjectName(QStringLiteral("outlineBtn"));
        m_lockPwdBtn->setFixedSize(76, 30);
        m_lockPwdBtn->setCursor(Qt::PointingHandCursor);
        connect(m_lockPwdBtn, &QPushButton::clicked, this, &SettingsPage::openLockPasswordDialog);
        dl->addWidget(makeSettingsRow(m_lockDetails, {}, QT_TRANSLATE_NOOP("NyaDesk", "安全密码"), {},
                                      m_lockPwdBtn, true));

        dl->addWidget(makeSeparator(m_lockDetails));
        auto *assistSw = makeSwitchControl(
            m_lockDetails, &m_lockOnAssist,
            store.value(QStringLiteral("security/lock_on_assist"), false).toBool());
        connect(m_lockOnAssist, &QAbstractButton::toggled, this, [](bool checked) {
            QSettings().setValue(QStringLiteral("security/lock_on_assist"), checked);
        });
        dl->addWidget(makeSettingsRow(
            m_lockDetails, {}, QT_TRANSLATE_NOOP("NyaDesk", "远程协助本设备期间，自动锁定客户端"),
            QT_TRANSLATE_NOOP("NyaDesk", "远程协助结束后，客户端将自动解锁"), assistSw, true));

        dl->addWidget(makeSeparator(m_lockDetails));
        auto *minSw = makeSwitchControl(
            m_lockDetails, &m_lockOnMinimize,
            store.value(QStringLiteral("security/lock_on_minimize"), false).toBool());
        connect(m_lockOnMinimize, &QAbstractButton::toggled, this, [](bool checked) {
            QSettings().setValue(QStringLiteral("security/lock_on_minimize"), checked);
        });
        dl->addWidget(makeSettingsRow(m_lockDetails, {}, QT_TRANSLATE_NOOP("NyaDesk", "最小化时自动锁定客户端"),
                                      {}, minSw, true));

        m_lockDetails->setVisible(lockOn);
        cl->addWidget(m_lockDetails);

        connect(m_clientLock, &QAbstractButton::toggled, this, [this](bool checked) {
            QSettings().setValue(QStringLiteral("security/client_lock"), checked);
            m_lockDetails->setVisible(checked);
        });

        secLayout->addWidget(card);
    }

    secLayout->addStretch();

    // =========================================================================
    // Tab 2: 画质
    // =========================================================================
    QVBoxLayout *qualLayout = nullptr;
    m_tabs->addWidget(makeTabScroll(m_tabs, &qualLayout));

    {
        auto *card = makeSettingsCard(m_tabs);
        auto *cl = new QVBoxLayout(card);
        cl->setContentsMargins(0, 0, 0, 0);
        cl->setSpacing(0);

        m_resolution = new QComboBox(card);
        addTranslatedItem(m_resolution, QT_TRANSLATE_NOOP("NyaDesk", "智能 1080P (自动)"), QStringLiteral("auto"));
        addTranslatedItem(m_resolution, QT_TRANSLATE_NOOP("NyaDesk", "原生 (2K/4K)"), QStringLiteral("native"));
        m_resolution->addItem(QStringLiteral("1080p"), QStringLiteral("1080p"));
        m_resolution->addItem(QStringLiteral("720p"), QStringLiteral("720p"));
        m_resolution->addItem(QStringLiteral("540p"), QStringLiteral("540p"));
        m_resolution->setFixedWidth(164);
        cl->addWidget(makeSettingsRow(card, QStringLiteral("monitor"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "分辨率"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "画质在对方接受连接时生效（本机作为被控端）"),
                                      m_resolution));

        cl->addWidget(makeSeparator(card));
        m_codec = new QComboBox(card);
        m_codec->addItem(QStringLiteral("H.264"), QStringLiteral("h264"));
        m_codec->addItem(QStringLiteral("H.265 (HEVC)"), QStringLiteral("hevc"));
        m_codec->setFixedWidth(164);
        cl->addWidget(makeSettingsRow(card, QStringLiteral("sliders"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "视频编码"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "优先使用硬件编码器，兼容性最佳推荐 H.264"),
                                      m_codec));

        cl->addWidget(makeSeparator(card));
        m_fps = new QComboBox(card);
        for (const int fps : {30, 60, 90, 144, 165, 240})
            m_fps->addItem(QStringLiteral("%1 fps").arg(fps), fps);
        m_fps->setFixedWidth(164);
        cl->addWidget(makeSettingsRow(card, QStringLiteral("zap"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "目标帧率"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "240 fps 建议配合 720p/540p 与硬件解码使用"),
                                      m_fps));

        cl->addWidget(makeSeparator(card));
        m_bitrate = new QComboBox(card);
        for (const int mbps : {4, 8, 14, 20, 30})
            m_bitrate->addItem(QStringLiteral("%1 Mbps").arg(mbps), mbps * 1000);
        m_bitrate->setFixedWidth(164);
        cl->addWidget(makeSettingsRow(card, QStringLiteral("sparkles"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "目标码率"),
                                      QT_TRANSLATE_NOOP("NyaDesk", "弱网环境下会自动触发动态码率平滑降档"),
                                      m_bitrate));

        cl->addWidget(makeSeparator(card));
        auto *footer = new QWidget(card);
        auto *fl = new QHBoxLayout(footer);
        fl->setContentsMargins(20, 14, 20, 14);
        m_qualityStatus = makeHint(QString(), footer);
        I18n::update(m_qualityStatus, [this] {
            m_qualityStatus->setText(I18n::tr("修改后点击保存立即写入守护进程配置"));
        });
        fl->addWidget(m_qualityStatus, 1);
        auto *saveQualBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "保存"), footer);
        saveQualBtn->setObjectName(QStringLiteral("primary"));
        saveQualBtn->setFixedSize(84, 32);
        saveQualBtn->setCursor(Qt::PointingHandCursor);
        connect(saveQualBtn, &QPushButton::clicked, this, &SettingsPage::saveQuality);
        fl->addWidget(saveQualBtn);
        cl->addWidget(footer);

        qualLayout->addWidget(card);
    }
    qualLayout->addStretch();

    // =========================================================================
    // Tab 3: 网络
    // =========================================================================
    QVBoxLayout *netLayout = nullptr;
    m_tabs->addWidget(makeTabScroll(m_tabs, &netLayout));

    {
        auto *connCard = makeSettingsCard(m_tabs);
        m_networkControls = connCard;
        m_networkControls->setEnabled(false);
        m_networkSaveTimer = new QTimer(this);
        m_networkSaveTimer->setSingleShot(true);
        m_networkSaveTimer->setInterval(650);
        connect(m_networkSaveTimer, &QTimer::timeout, this, &SettingsPage::saveNetworkText);
        auto *connLayout = new QVBoxLayout(connCard);
        connLayout->setContentsMargins(20, 18, 20, 18);
        connLayout->setSpacing(10);
        connLayout->addWidget(makeCardTitle(QT_TRANSLATE_NOOP("NyaDesk", "连接与打洞设置"), connCard));
        connLayout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "信令服务器"), connCard));
        m_server = new QLineEdit(connCard);
        m_server->setObjectName(QStringLiteral("serverUrlEdit"));
        I18n::bind(m_server, &QWidget::setAccessibleName, QT_TRANSLATE_NOOP("NyaDesk", "信令服务器"));
        m_server->setPlaceholderText(QStringLiteral("https://signaling.example.com"));
        connect(m_server, &QLineEdit::textEdited, this, [this] {
            m_serverEdited = true;
            m_queuedNetworkSettings.remove(QStringLiteral("server_url"));
            m_networkSaveTimer->start();
        });
        connect(m_server, &QLineEdit::editingFinished, this, &SettingsPage::saveNetworkText);
        connLayout->addWidget(m_server);
        connLayout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "STUN 服务器"), connCard));
        m_stun = new QPlainTextEdit(connCard);
        m_stun->setFixedHeight(86);
        m_stun->setObjectName(QStringLiteral("stunServersEdit"));
        I18n::bind(m_stun, &QWidget::setAccessibleName, QT_TRANSLATE_NOOP("NyaDesk", "STUN 服务器"));
        m_stun->setPlaceholderText(QStringLiteral("stun.cloudflare.com:3478"));
        m_stun->installEventFilter(this);
        connect(m_stun, &QPlainTextEdit::textChanged, this, [this] {
            m_stunEdited = true;
            m_queuedNetworkSettings.remove(QStringLiteral("stun"));
            m_networkSaveTimer->start();
        });
        connLayout->addWidget(m_stun);

#ifdef Q_OS_WIN
        auto *physicalUdpControl = makeSwitchControl(connCard, &m_preferPhysicalUdp, false);
        m_preferPhysicalUdp->setObjectName(QStringLiteral("preferPhysicalUdpSwitch"));
        I18n::bind(m_preferPhysicalUdp, &QWidget::setToolTip,
                   QT_TRANSLATE_NOOP("NyaDesk", "开启后，新建 P2P 连接可能绕过 TUN，并向对端公开实际出口 IP。"));
        I18n::bind(m_preferPhysicalUdp, &QWidget::setAccessibleName, QT_TRANSLATE_NOOP("NyaDesk", "P2P 优先使用实体网卡"));
        auto *physicalRow = makeSettingsRow(connCard, {}, QT_TRANSLATE_NOOP("NyaDesk", "P2P 优先使用实体网卡"),
                                            {}, physicalUdpControl);
        physicalRow->layout()->setContentsMargins(0, 6, 0, 0);
        physicalRow->setMinimumHeight(34);
        connLayout->addWidget(physicalRow);
        connect(m_preferPhysicalUdp, &QAbstractButton::toggled, this, [this](bool checked) {
            queueNetworkSettings(QJsonObject{{QStringLiteral("prefer_physical_udp"), checked}});
        });
#endif

        netLayout->addWidget(connCard);
    }

    {
        auto *logCard = makeSettingsCard(m_tabs);
        auto *logLayout = new QVBoxLayout(logCard);
        logLayout->setContentsMargins(20, 16, 20, 16);
        logLayout->setSpacing(8);
        logLayout->addWidget(makeCardTitle(QT_TRANSLATE_NOOP("NyaDesk", "诊断日志"), logCard));
        m_log = new QPlainTextEdit(logCard);
        m_log->setReadOnly(true);
        m_log->setMinimumHeight(140);
        I18n::bind(m_log, &QPlainTextEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "事件日志"));
        logLayout->addWidget(m_log);
        netLayout->addWidget(logCard);
    }
    netLayout->addStretch();

    I18n::update(this, [this] {
        setPairingPolicy(m_refresh, m_mode, m_customCodeValue);
        const bool hasPassword = !QSettings().value(QStringLiteral("security/lock_hash")).toString().isEmpty();
        m_lockPwdBtn->setText(hasPassword ? I18n::tr("修改") : I18n::tr("设置"));
    });
    selectTab(0);
}

void SettingsPage::selectTab(int index) {
    if (!m_tabs || index < 0 || index >= m_tabs->count())
        return;
    if (m_tabs->currentIndex() == 3 && index != 3)
        saveNetworkText();
    m_tabs->setCurrentIndex(index);
    for (int i = 0; i < m_tabButtons.size(); ++i) {
        const bool active = (i == index);
        m_tabButtons.at(i)->setChecked(active);
        m_tabIndicators.at(i)->setVisible(active);
    }
}

void SettingsPage::setSettings(const QString &serverUrl, const QStringList &stun, int fps,
                               int bitrateKbps, const QString &resolution,
                               const QString &codec, bool allowInsecureHttp,
                               bool preferPhysicalUdp) {
    const auto stunValues = QJsonArray::fromStringList(stun);
    m_savedNetworkSettings = QJsonObject{{QStringLiteral("server_url"), serverUrl},
                                          {QStringLiteral("stun"), stunValues},
                                          {QStringLiteral("allow_insecure_http"), allowInsecureHttp},
                                          {QStringLiteral("prefer_physical_udp"), preferPhysicalUdp}};
    const auto networkValue = [this](const QString &key) {
        return m_queuedNetworkSettings.contains(key) ? m_queuedNetworkSettings.value(key)
                                                     : m_savedNetworkSettings.value(key);
    };
    setSwitchCheckedSilent(m_allowInsecureHttp, networkValue(QStringLiteral("allow_insecure_http")).toBool());
    setSwitchCheckedSilent(m_preferPhysicalUdp, networkValue(QStringLiteral("prefer_physical_udp")).toBool());
    if (!m_serverEdited)
        m_server->setText(networkValue(QStringLiteral("server_url")).toString());
    if (!m_stunEdited) {
        const QSignalBlocker blocker(m_stun);
        QStringList entries;
        for (const auto &entry : networkValue(QStringLiteral("stun")).toArray())
            entries.append(entry.toString());
        m_stun->setPlainText(entries.join(QLatin1Char('\n')));
    }
    m_networkReady = true;
    m_allowInsecureHttp->setEnabled(true);
    m_networkControls->setEnabled(true);
    saveNetworkText();
    const int fpsIndex = m_fps->findData(fps);
    m_fps->setCurrentIndex(fpsIndex >= 0 ? fpsIndex : 0);
    const int bitrateIndex = m_bitrate->findData(bitrateKbps);
    m_bitrate->setCurrentIndex(bitrateIndex >= 0 ? bitrateIndex : 0);
    const int resolutionIndex = m_resolution->findData(resolution);
    m_resolution->setCurrentIndex(resolutionIndex >= 0 ? resolutionIndex : 0);
    const int codecIndex = m_codec->findData(codec);
    m_codec->setCurrentIndex(codecIndex >= 0 ? codecIndex : 0);
}

void SettingsPage::setPolicy(bool autoAccept) {
    setSwitchCheckedSilent(m_allowRemote, autoAccept);
}

void SettingsPage::setPairingPolicy(const QString &refresh, const QString &mode,
                                    const QString &customCode) {
    m_refresh = refresh.isEmpty() ? QStringLiteral("after_session") : refresh;
    m_mode = mode.isEmpty() ? QStringLiteral("temporary") : mode;
    m_customCodeValue = customCode.trimmed();
    if (m_pairModeCombo) {
        const QSignalBlocker block(m_pairModeCombo);
        const int idx = m_pairModeCombo->findData(m_mode);
        m_pairModeCombo->setCurrentIndex(idx >= 0 ? idx : 0);
    }
    if (m_customCodeState) {
        m_customCodeState->setText(m_customCodeValue.isEmpty()
                                       ? I18n::tr("未设置")
                                       : I18n::tr("已设置（6 位数字）"));
    }
}

void SettingsPage::openCustomCodeDialog() {
    QDialog dialog(this);
    dialog.setObjectName(QStringLiteral("favDialog"));
    dialog.setWindowTitle(I18n::tr("修改自定义验证码"));
    dialog.setModal(true);
    dialog.setFixedWidth(360);

    auto *layout = new QVBoxLayout(&dialog);
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(10);
    layout->addWidget(makeCardTitle(QT_TRANSLATE_NOOP("NyaDesk", "修改自定义验证码"), &dialog));
    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "请输入 6 位数字自定义验证码（留空则清除）"), &dialog));

    auto *edit = new QLineEdit(&dialog);
    I18n::bind(edit, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "6 位数字验证码"));
    edit->setMaxLength(6);
    edit->setFixedHeight(34);
    edit->setValidator(new QRegularExpressionValidator(
        QRegularExpression(QStringLiteral("[0-9]{0,6}")), edit));
    edit->setText(m_customCodeValue);
    layout->addWidget(edit);

    auto *errLbl = new QLabel(&dialog);
    errLbl->setObjectName(QStringLiteral("errorLabel"));
    errLbl->hide();
    layout->addWidget(errLbl);

    layout->addSpacing(6);
    auto *btnRow = new QHBoxLayout();
    btnRow->addStretch();
    auto *cancelBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "取消"), &dialog);
    cancelBtn->setObjectName(QStringLiteral("outlineBtn"));
    cancelBtn->setFixedSize(76, 32);
    connect(cancelBtn, &QPushButton::clicked, &dialog, &QDialog::reject);
    btnRow->addWidget(cancelBtn);
    auto *okBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "保存"), &dialog);
    okBtn->setObjectName(QStringLiteral("primary"));
    okBtn->setFixedSize(76, 32);
    okBtn->setDefault(true);
    connect(okBtn, &QPushButton::clicked, &dialog, [&] {
        const QString v = edit->text().trimmed();
        if (!v.isEmpty() && v.size() != 6) {
            errLbl->setText(I18n::tr("自定义验证码需为 6 位数字"));
            errLbl->show();
            return;
        }
        m_customCodeValue = v;
        if (m_customCodeState) {
            m_customCodeState->setText(v.isEmpty() ? I18n::tr("未设置")
                                                   : I18n::tr("已设置（6 位数字）"));
        }
        dialog.accept();
    });
    btnRow->addWidget(okBtn);
    layout->addLayout(btnRow);

    if (dialog.exec() == QDialog::Accepted)
        emit pairingPolicyChanged(m_refresh, m_mode, m_customCodeValue);
}

void SettingsPage::openLockPasswordDialog() {
    QDialog dialog(this);
    dialog.setObjectName(QStringLiteral("favDialog"));
    dialog.setWindowTitle(I18n::tr("设置安全密码"));
    dialog.setModal(true);
    dialog.setFixedWidth(360);

    auto *layout = new QVBoxLayout(&dialog);
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(10);
    layout->addWidget(makeCardTitle(QT_TRANSLATE_NOOP("NyaDesk", "设置安全密码"), &dialog));
    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "用于锁定与解锁 NyaDesk 客户端设置"), &dialog));

    auto *pwd1 = new QLineEdit(&dialog);
    I18n::bind(pwd1, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "输入新安全密码（至少 4 位）"));
    pwd1->setEchoMode(QLineEdit::Password);
    pwd1->setFixedHeight(34);
    layout->addWidget(pwd1);

    auto *pwd2 = new QLineEdit(&dialog);
    I18n::bind(pwd2, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "再次确认安全密码"));
    pwd2->setEchoMode(QLineEdit::Password);
    pwd2->setFixedHeight(34);
    layout->addWidget(pwd2);

    auto *errLbl = new QLabel(&dialog);
    errLbl->setObjectName(QStringLiteral("errorLabel"));
    errLbl->hide();
    layout->addWidget(errLbl);

    layout->addSpacing(6);
    auto *btnRow = new QHBoxLayout();
    btnRow->addStretch();
    auto *cancelBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "取消"), &dialog);
    cancelBtn->setObjectName(QStringLiteral("outlineBtn"));
    cancelBtn->setFixedSize(76, 32);
    connect(cancelBtn, &QPushButton::clicked, &dialog, &QDialog::reject);
    btnRow->addWidget(cancelBtn);
    auto *okBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "保存"), &dialog);
    okBtn->setObjectName(QStringLiteral("primary"));
    okBtn->setFixedSize(76, 32);
    okBtn->setDefault(true);
    connect(okBtn, &QPushButton::clicked, &dialog, [&] {
        const QString a = pwd1->text();
        const QString b = pwd2->text();
        if (a.size() < 4) {
            errLbl->setText(I18n::tr("安全密码至少需要 4 位字符"));
            errLbl->show();
            return;
        }
        if (a != b) {
            errLbl->setText(I18n::tr("两次输入的密码不一致"));
            errLbl->show();
            return;
        }
        const QByteArray hash =
            QCryptographicHash::hash(a.toUtf8(), QCryptographicHash::Sha256).toHex();
        QSettings().setValue(QStringLiteral("security/lock_hash"), QString::fromLatin1(hash));
        if (m_lockPwdBtn)
            m_lockPwdBtn->setText(I18n::tr("修改"));
        dialog.accept();
    });
    btnRow->addWidget(okBtn);
    layout->addLayout(btnRow);
    dialog.exec();
}

void SettingsPage::appendLog(const QString &text) {
    if (m_log)
        m_log->appendPlainText(text);
}

void SettingsPage::setSaveResult(bool ok, const QString &message) {
    const QString txt = ok ? I18n::tr("已保存") : message;
    if (m_qualityStatus) {
        m_qualityStatus->setText(txt);
        AppStyle::setState(m_qualityStatus, "saved", ok);
    }
}

void SettingsPage::saveQuality() {
    emit qualitySaveRequested(QJsonObject{{QStringLiteral("fps"), m_fps->currentData().toInt()},
                                          {QStringLiteral("bitrate_kbps"), m_bitrate->currentData().toInt()},
                                          {QStringLiteral("resolution"), m_resolution->currentData().toString()},
                                          {QStringLiteral("codec"), m_codec->currentData().toString()}});
}

bool SettingsPage::eventFilter(QObject *watched, QEvent *event) {
    if (watched == m_stun && event->type() == QEvent::FocusOut)
        saveNetworkText();
    return QWidget::eventFilter(watched, event);
}

void SettingsPage::saveNetworkText() {
    m_networkSaveTimer->stop();
    if (!m_networkReady)
        return;

    QJsonObject changes;
    if (m_serverEdited) {
        QString text = m_server->text().trimmed();
        while (text.endsWith(QLatin1Char('/')))
            text.chop(1);
        const QUrl url(text, QUrl::StrictMode);
        const QString host = url.host();
        const bool allowHttp = m_allowInsecureHttp->isChecked() || host == QLatin1String("localhost") ||
                               QHostAddress(host).isLoopback();
        if (url.isValid() && !host.isEmpty() && !url.authority().contains(QLatin1Char('@')) &&
            !url.hasQuery() && !url.hasFragment() &&
            (url.scheme() == QLatin1String("https") ||
             (allowHttp && url.scheme() == QLatin1String("http")))) {
            changes.insert(QStringLiteral("server_url"), text);
            m_serverEdited = false;
        }
    }
    if (m_stunEdited) {
        static const QRegularExpression addressPattern(
            QStringLiteral(R"(^(?:[^:\s\[\]/?#]+|\[[^\[\]\s]+\]):([0-9]{1,5})$)"));
        QJsonArray entries;
        bool valid = true;
        for (const QString &line : m_stun->toPlainText().split(QLatin1Char('\n'))) {
            const QString entry = line.trimmed();
            if (entry.isEmpty())
                continue;
            const int port = addressPattern.match(entry).captured(1).toInt();
            if (port <= 0 || port > 65535 || entries.size() >= 16) {
                valid = false;
                break;
            }
            entries.append(entry);
        }
        if (valid) {
            changes.insert(QStringLiteral("stun"), entries);
            m_stunEdited = false;
        }
    }
    queueNetworkSettings(changes);
}

void SettingsPage::queueNetworkSettings(const QJsonObject &settings) {
    for (auto it = settings.constBegin(); it != settings.constEnd(); ++it)
        m_queuedNetworkSettings.insert(it.key(), it.value());
    sendNetworkSettings();
}

void SettingsPage::sendNetworkSettings() {
    if (!m_networkReady || !m_savingNetworkSettings.isEmpty())
        return;
    for (auto it = m_queuedNetworkSettings.constBegin(); it != m_queuedNetworkSettings.constEnd(); ++it) {
        if (m_savedNetworkSettings.value(it.key()) != it.value())
            m_savingNetworkSettings.insert(it.key(), it.value());
    }
    m_queuedNetworkSettings = {};
    if (!m_savingNetworkSettings.isEmpty())
        emit networkSaveRequested(m_savingNetworkSettings);
}

void SettingsPage::finishNetworkSave(bool ok) {
    const QJsonObject completed = m_savingNetworkSettings;
    m_savingNetworkSettings = {};
    for (auto it = completed.constBegin(); it != completed.constEnd(); ++it) {
        const QString key = it.key();
        if (ok) {
            m_savedNetworkSettings.insert(key, it.value());
        } else if (!m_queuedNetworkSettings.contains(key)) {
            const bool saved = m_savedNetworkSettings.value(key).toBool();
            if (key == QLatin1String("prefer_physical_udp"))
                setSwitchCheckedSilent(m_preferPhysicalUdp, saved);
            if (key == QLatin1String("allow_insecure_http"))
                setSwitchCheckedSilent(m_allowInsecureHttp, saved);
        }
    }
    sendNetworkSettings();
}

void SettingsPage::setNetworkDisconnected() {
    m_networkReady = false;
    m_networkControls->setEnabled(false);
    m_allowInsecureHttp->setEnabled(false);
    for (auto it = m_savingNetworkSettings.constBegin(); it != m_savingNetworkSettings.constEnd(); ++it) {
        const QString key = it.key();
        if (!m_queuedNetworkSettings.contains(key) &&
            !(key == QLatin1String("server_url") && m_serverEdited) &&
            !(key == QLatin1String("stun") && m_stunEdited)) {
            m_queuedNetworkSettings.insert(key, it.value());
        }
    }
    m_savingNetworkSettings = {};
}
