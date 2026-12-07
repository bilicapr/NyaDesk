#include "pages.h"

#include <QAction>
#include <QActionGroup>
#include <QCheckBox>
#include <QClipboard>
#include <QColor>
#include <QComboBox>
#include <QFont>
#include <QFrame>
#include <QGuiApplication>
#include <QGridLayout>
#include <QHBoxLayout>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QObject>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QRegularExpression>
#include <QRegularExpressionValidator>
#include <QSettings>
#include <QSignalBlocker>
#include <QStyle>
#include <QTimer>
#include <QVBoxLayout>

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

} // namespace

AssistPage::AssistPage(QWidget *parent) : QWidget(parent) {
    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(28, 24, 28, 24);
    root->setSpacing(18);

    root->addWidget(makePageTitle(QStringLiteral("远程协助"), this));

    // --- 本设备卡片 ---
    auto *selfCard = makeCard(this);
    auto *selfLayout = new QVBoxLayout(selfCard);
    selfLayout->setContentsMargins(24, 20, 24, 20);
    selfLayout->setSpacing(12);

    auto *selfHead = new QHBoxLayout();
    selfHead->addWidget(makeCardTitle(QStringLiteral("本设备"), selfCard));
    selfHead->addStretch();
    selfHead->addWidget(new QLabel(QStringLiteral("允许他人远程协助"), selfCard));
    m_autoAccept = new SwitchButton(selfCard);
    selfHead->addWidget(m_autoAccept);
    selfLayout->addLayout(selfHead);

    selfLayout->addWidget(makeSeparator(selfCard));

    // 三列：设备 ID · 验证方式与验证码 · 复制并分享
    auto *infoRow = new QHBoxLayout();
    infoRow->setSpacing(36);

    auto *idCol = new QVBoxLayout();
    idCol->setSpacing(6);
    idCol->addWidget(makeHint(QStringLiteral("本设备 ID"), selfCard));
    m_deviceId = new QLabel(QStringLiteral("— — —"), selfCard);
    QFont idFont = m_deviceId->font();
    idFont.setPointSize(24);
    idFont.setBold(true);
    idFont.setLetterSpacing(QFont::AbsoluteSpacing, 3);
    m_deviceId->setFont(idFont);
    m_deviceId->setTextInteractionFlags(Qt::TextSelectableByMouse);
    idCol->addWidget(m_deviceId);
    idCol->addStretch();
    infoRow->addLayout(idCol);

    auto *codeCol = new QVBoxLayout();
    codeCol->setSpacing(6);

    auto *modeRow = new QHBoxLayout();
    modeRow->setSpacing(6);
    modeRow->addWidget(makeHint(QStringLiteral("验证方式："), selfCard));
    m_pairMode = new QComboBox(selfCard);
    m_pairMode->addItem(QStringLiteral("仅使用临时验证码"), QStringLiteral("temporary"));
    m_pairMode->addItem(QStringLiteral("仅使用自定义验证码"), QStringLiteral("custom"));
    m_pairMode->addItem(QStringLiteral("同时使用两种验证码"), QStringLiteral("both"));
    connect(m_pairMode, &QComboBox::currentIndexChanged, this, [this](int) {
        m_mode = m_pairMode->currentData().toString();
        if (m_customCode)
            m_customCode->setVisible(m_mode != QStringLiteral("temporary"));
        updatePairHint();
        emitPairingPolicy();
    });
    modeRow->addWidget(m_pairMode);

    m_customCode = new QLineEdit(selfCard);
    m_customCode->setPlaceholderText(QStringLiteral("自定义码"));
    m_customCode->setMaxLength(6);
    m_customCode->setMaximumWidth(110);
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
    codeRow->setSpacing(4);
    m_pairCode = new QLabel(QStringLiteral("获取中…"), selfCard);
    QFont codeFont = m_pairCode->font();
    codeFont.setPointSize(18);
    codeFont.setBold(true);
    codeFont.setLetterSpacing(QFont::AbsoluteSpacing, 3);
    m_pairCode->setFont(codeFont);
    m_pairCode->setStyleSheet(QStringLiteral("color:#2b6cf7;"));
    m_pairCode->setTextInteractionFlags(Qt::TextSelectableByMouse);
    codeRow->addWidget(m_pairCode);

    m_pairToggleButton = new QPushButton(selfCard);
    m_pairToggleButton->setObjectName(QStringLiteral("ghost"));
    m_pairToggleButton->setIcon(Icons::icon(QStringLiteral("eye-off"), QColor(0x3c, 0x40, 0x48), 14));
    m_pairToggleButton->setIconSize(QSize(14, 14));
    m_pairToggleButton->setCursor(Qt::PointingHandCursor);
    m_pairToggleButton->setToolTip(QStringLiteral("显示 / 隐藏验证码"));
    connect(m_pairToggleButton, &QPushButton::clicked, this, [this] {
        m_pairVisible = !m_pairVisible;
        updatePairDisplay();
    });
    codeRow->addWidget(m_pairToggleButton);

    // 刷新策略齿轮：立即刷新是动作，下面五个是互斥的刷新间隔。
    m_refreshMenu = new QMenu(this);
    QAction *refreshNow = m_refreshMenu->addAction(QStringLiteral("立即刷新"));
    connect(refreshNow, &QAction::triggered, this, &AssistPage::pairingRequested);
    m_refreshMenu->addSeparator();
    m_refreshGroup = new QActionGroup(this);
    m_refreshGroup->setExclusive(true);
    const QStringList refreshKeys = {
        QStringLiteral("after_session"), QStringLiteral("1h"), QStringLiteral("12h"),
        QStringLiteral("24h"), QStringLiteral("off"),
    };
    const QStringList refreshLabels = {
        QStringLiteral("每次远控结束"), QStringLiteral("每小时"), QStringLiteral("每 12 小时"),
        QStringLiteral("每 24 小时"), QStringLiteral("关闭"),
    };
    for (int i = 0; i < refreshKeys.size(); ++i) {
        QAction *action = m_refreshMenu->addAction(refreshLabels.at(i));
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

    m_pairMenuButton = new QPushButton(selfCard);
    m_pairMenuButton->setObjectName(QStringLiteral("ghost"));
    m_pairMenuButton->setIcon(Icons::icon(QStringLiteral("settings"), QColor(0x3c, 0x40, 0x48), 14));
    m_pairMenuButton->setIconSize(QSize(14, 14));
    m_pairMenuButton->setCursor(Qt::PointingHandCursor);
    m_pairMenuButton->setToolTip(QStringLiteral("刷新策略"));
    connect(m_pairMenuButton, &QPushButton::clicked, this, [this] {
        m_refreshMenu->exec(m_pairMenuButton->mapToGlobal(QPoint(0, m_pairMenuButton->height() + 4)));
    });
    codeRow->addWidget(m_pairMenuButton);
    codeRow->addStretch();
    codeCol->addLayout(codeRow);

    m_pairHint = makeHint(QStringLiteral("每次远控结束后自动刷新"), selfCard);
    codeCol->addWidget(m_pairHint);
    infoRow->addLayout(codeCol, 1);

    m_copyShareButton = new QPushButton(QStringLiteral("复制并分享"), selfCard);
    m_copyShareButton->setObjectName(QStringLiteral("ghost"));
    m_copyShareButton->setIcon(Icons::icon(QStringLiteral("copy"), QColor(0x3c, 0x40, 0x48), 14));
    m_copyShareButton->setIconSize(QSize(14, 14));
    m_copyShareButton->setCursor(Qt::PointingHandCursor);
    m_copyIdTimer = new QTimer(this);
    m_copyIdTimer->setSingleShot(true);
    m_copyIdTimer->setInterval(1600);
    connect(m_copyIdTimer, &QTimer::timeout, this, [this] {
        if (!m_copyShareButton)
            return;
        m_copyShareButton->setText(QStringLiteral("复制并分享"));
        m_copyShareButton->setIcon(Icons::icon(QStringLiteral("copy"), QColor(0x3c, 0x40, 0x48), 14));
        m_copyShareButton->setStyleSheet(QString());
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
        flashCopied(m_copyShareButton, m_copyIdTimer, QStringLiteral("复制并分享"));
    });
    infoRow->addWidget(m_copyShareButton, 0, Qt::AlignVCenter);

    selfLayout->addLayout(infoRow);

    root->addWidget(selfCard);

    // --- 远控伙伴设备卡片 ---
    auto *peerCard = makeCard(this);
    auto *peerLayout = new QVBoxLayout(peerCard);
    peerLayout->setContentsMargins(24, 20, 24, 20);
    peerLayout->setSpacing(10);
    peerLayout->addWidget(makeCardTitle(QStringLiteral("远控伙伴设备"), peerCard));
    peerLayout->addWidget(makeHint(
        QStringLiteral("通过其他设备的【设备 ID】及【设备验证码】启动远程控制"), peerCard));
    peerLayout->addSpacing(4);
    peerLayout->addWidget(makeHint(QStringLiteral("伙伴的设备 ID"), peerCard));

    auto *inputRow = new QHBoxLayout();
    inputRow->setSpacing(10);
    m_input = new QLineEdit(peerCard);
    m_input->setPlaceholderText(QStringLiteral("请输入设备 ID"));
    m_connectButton = new QPushButton(QStringLiteral("连接"), peerCard);
    m_connectButton->setObjectName(QStringLiteral("primary"));
    m_connectButton->setIcon(Icons::icon(QStringLiteral("play"), QColor(0xff, 0xff, 0xff), 13));
    m_connectButton->setIconSize(QSize(13, 13));
    m_connectButton->setCursor(Qt::PointingHandCursor);
    m_connectButton->setMinimumWidth(92);
    m_connectButton->setEnabled(false);
    inputRow->addWidget(m_input, 1);
    inputRow->addWidget(m_connectButton);
    peerLayout->addLayout(inputRow);

    m_connectStatus = new QLabel(peerCard);
    m_connectStatus->setWordWrap(true);
    m_connectStatus->setStyleSheet(QStringLiteral("color:#2b6cf7;font-size:12px;"));
    m_connectStatus->hide();
    peerLayout->addWidget(m_connectStatus);

    auto *recentRow = new QHBoxLayout();
    recentRow->addWidget(makeHint(QStringLiteral("最近连接"), peerCard));
    recentRow->addStretch();
    auto *clearRecents = new QPushButton(QStringLiteral("清除记录"), peerCard);
    clearRecents->setObjectName(QStringLiteral("ghost"));
    clearRecents->setCursor(Qt::PointingHandCursor);
    connect(clearRecents, &QPushButton::clicked, this, [this] {
        QSettings settings;
        settings.setValue(QStringLiteral("recent/devices"), QStringList());
        settings.setValue(QStringLiteral("recent/pinned"), QStringList());
        rebuildRecents();
    });
    recentRow->addWidget(clearRecents);
    peerLayout->addLayout(recentRow);

    auto *recentHost = new QWidget(peerCard);
    m_recentLayout = new QGridLayout(recentHost);
    m_recentLayout->setContentsMargins(0, 0, 0, 0);
    m_recentLayout->setHorizontalSpacing(10);
    m_recentLayout->setVerticalSpacing(8);
    peerLayout->addWidget(recentHost);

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

    rebuildRecents();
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
    if (m_pairMode) {
        const QSignalBlocker blockMode(m_pairMode);
        int index = m_pairMode->findData(m_mode);
        if (index < 0) {
            m_mode = QStringLiteral("temporary");
            index = 0;
        }
        m_pairMode->setCurrentIndex(index);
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
        m_pairHint->setText(QStringLiteral("连接信令服务器后将自动生成验证码"));
        return;
    }
    if ((m_mode == QStringLiteral("custom") || m_mode == QStringLiteral("both"))
        && m_customCodeValue.isEmpty()) {
        m_pairHint->setText(QStringLiteral("请先填写 6 位自定义验证码"));
        return;
    }
    if (m_mode == QStringLiteral("custom")) {
        m_pairHint->setText(QStringLiteral("自定义验证码长期有效，可反复使用"));
        return;
    }
    if (m_refresh == QStringLiteral("1h")) {
        m_pairHint->setText(QStringLiteral("每小时自动刷新"));
    } else if (m_refresh == QStringLiteral("12h")) {
        m_pairHint->setText(QStringLiteral("每 12 小时自动刷新"));
    } else if (m_refresh == QStringLiteral("24h")) {
        m_pairHint->setText(QStringLiteral("每 24 小时自动刷新"));
    } else if (m_refresh == QStringLiteral("off")) {
        m_pairHint->setText(QStringLiteral("已关闭自动刷新"));
    } else {
        m_pairHint->setText(QStringLiteral("每次远控结束后自动刷新"));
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
            m_pairVisible ? QStringLiteral("eye") : QStringLiteral("eye-off"),
            QColor(0x3c, 0x40, 0x48), 14));
        m_pairToggleButton->setIconSize(QSize(14, 14));
        m_pairToggleButton->setToolTip(m_pairVisible ? QStringLiteral("隐藏验证码")
                                                     : QStringLiteral("显示验证码"));
    }
    if (m_pairCodeRaw.isEmpty()) {
        m_pairCode->setText(QStringLiteral("获取中…"));
        if (m_pairToggleButton)
            m_pairToggleButton->setEnabled(false);
        return;
    }
    if (m_pairToggleButton)
        m_pairToggleButton->setEnabled(true);
    if (!m_pairVisible) {
        m_pairCode->setText(QString(6, QChar(0x2022)));
        return;
    }
    m_pairCode->setText(m_pairCodeRaw.size() == 6
                            ? m_pairCodeRaw.left(3) + QLatin1Char(' ') + m_pairCodeRaw.right(3)
                            : m_pairCodeRaw);
}

void AssistPage::flashCopied(QPushButton *button, QTimer *timer, const QString &originalText) {
    Q_UNUSED(originalText);
    if (!button || !timer)
        return;
    button->setText(QStringLiteral("已复制"));
    button->setIcon(Icons::icon(QStringLiteral("check"), QColor(0x1a, 0x9c, 0x5b), 14));
    button->setStyleSheet(QStringLiteral("color:#1a9c5b;border-color:#1a9c5b;"));
    timer->start();
}

void AssistPage::setBusy(bool busy, const QString &status) {
    m_busy = busy;
    m_input->setEnabled(!busy);
    if (busy) {
        m_connectButton->setEnabled(true);
        m_connectButton->setObjectName(QStringLiteral("danger"));
        m_connectButton->setText(QStringLiteral("取消"));
        m_connectButton->setIcon(Icons::icon(QStringLiteral("stop"), QColor(0xff, 0xff, 0xff), 13));
        setConnectingStatus(status.isEmpty() ? QStringLiteral("正在连接…") : status, false);
    } else {
        m_connectButton->setObjectName(QStringLiteral("primary"));
        m_connectButton->setText(QStringLiteral("连接"));
        m_connectButton->setIcon(Icons::icon(QStringLiteral("play"), QColor(0xff, 0xff, 0xff), 13));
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
    m_connectStatus->setStyleSheet(isError ? QStringLiteral("color:#d64545;font-size:12px;")
                                           : QStringLiteral("color:#2b6cf7;font-size:12px;"));
    m_connectStatus->show();
}

void AssistPage::submit() {
    QString text = m_input->text().simplified();
    text.remove(QLatin1Char(' '));
    if (text.isEmpty())
        return;
    addRecent(text);
    // The page connects by device ID only; a pairing code is entered on the
    // peer's side of the handshake instead.
    emit connectRequested(text, QString());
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
    const QStringList pinned = settings.value(QStringLiteral("recent/pinned")).toStringList();
    if (list.isEmpty()) {
        m_recentLayout->addWidget(makeHint(QStringLiteral("暂无记录"), host), 0, 0);
        return;
    }
    // 置顶的排前面，其余保持原有顺序。
    QStringList ordered;
    for (const QString &id : pinned) {
        if (list.contains(id) && !ordered.contains(id))
            ordered << id;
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
        const bool isPinned = pinned.contains(id);

        auto *cell = new QFrame(host);
        cell->setObjectName(QStringLiteral("recentChip"));
        auto *cellLayout = new QHBoxLayout(cell);
        cellLayout->setContentsMargins(8, 2, 4, 2);
        cellLayout->setSpacing(4);

        auto *star = new QPushButton(isPinned ? QStringLiteral("★") : QStringLiteral("☆"), cell);
        star->setObjectName(QStringLiteral("recentStar"));
        star->setCursor(Qt::PointingHandCursor);
        star->setToolTip(isPinned ? QStringLiteral("取消置顶") : QStringLiteral("置顶"));
        star->setStyleSheet(isPinned ? QStringLiteral("color:#f0b400;")
                                     : QStringLiteral("color:#c0c4cc;"));
        connect(star, &QPushButton::clicked, this, [this, id, isPinned] {
            QSettings store;
            QStringList next = store.value(QStringLiteral("recent/pinned")).toStringList();
            if (isPinned)
                next.removeAll(id);
            else
                next.prepend(id);
            store.setValue(QStringLiteral("recent/pinned"), next);
            rebuildRecents();
        });
        cellLayout->addWidget(star);

        auto *name = new QPushButton(id, cell);
        name->setObjectName(QStringLiteral("recentId"));
        name->setCursor(Qt::PointingHandCursor);
        connect(name, &QPushButton::clicked, this, [this, id] {
            m_input->setText(id);
            m_connectButton->setEnabled(true);
        });
        cellLayout->addWidget(name, 1);

        auto *remove = new QPushButton(cell);
        remove->setObjectName(QStringLiteral("recentRemove"));
        remove->setIcon(Icons::icon(QStringLiteral("close"), QColor(0x8a, 0x91, 0x9c), 10));
        remove->setIconSize(QSize(10, 10));
        remove->setCursor(Qt::PointingHandCursor);
        remove->setFixedSize(16, 16);
        remove->setToolTip(QStringLiteral("移除记录"));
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
}

DevicePage::DevicePage(QWidget *parent) : QWidget(parent) {
    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(28, 24, 28, 24);
    root->setSpacing(18);
    root->addWidget(makePageTitle(QStringLiteral("我的设备"), this));

    auto *card = makeCard(this);
    auto *layout = new QVBoxLayout(card);
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(10);
    layout->addWidget(makeCardTitle(QStringLiteral("本机"), card));
    layout->addWidget(makeSeparator(card));

    auto addRow = [&layout, card](const QString &caption) {
        auto *row = new QHBoxLayout();
        auto *label = makeHint(caption, card);
        label->setMinimumWidth(90);
        row->addWidget(label);
        auto *value = new QLabel(QStringLiteral("—"), card);
        value->setObjectName(QStringLiteral("value"));
        value->setTextInteractionFlags(Qt::TextSelectableByMouse);
        row->addWidget(value, 1);
        layout->addLayout(row);
        return value;
    };
    m_name = addRow(QStringLiteral("名称"));
    m_id = addRow(QStringLiteral("设备 ID"));
    m_platform = addRow(QStringLiteral("平台"));
    m_status = addRow(QStringLiteral("信令服务器"));
    m_policy = addRow(QStringLiteral("被控策略"));

    root->addWidget(card);
    root->addStretch();
}

void DevicePage::setInfo(const QString &name, const QString &deviceId, const QString &platform,
                         bool serverConnected, bool autoAccept, bool allowControl) {
    m_name->setText(name);
    m_id->setText(deviceId);
    m_platform->setText(platform);
    m_status->setText(serverConnected ? QStringLiteral("已连接") : QStringLiteral("离线"));
    m_status->setStyleSheet(serverConnected ? QStringLiteral("color:#1a9c5b;")
                                            : QStringLiteral("color:#d64545;"));
    m_policy->setText(autoAccept ? (allowControl ? QStringLiteral("自动接受 · 允许键鼠")
                                                 : QStringLiteral("自动接受 · 仅观看"))
                                 : QStringLiteral("需确认"));
}

void DevicePage::setSignaling(bool online, const QString &error) {
    if (online) {
        m_status->setText(QStringLiteral("已连接"));
        m_status->setStyleSheet(QStringLiteral("color:#1a9c5b;"));
    } else {
        m_status->setText(error.isEmpty() ? QStringLiteral("离线")
                                          : QStringLiteral("离线：%1").arg(error));
        m_status->setStyleSheet(QStringLiteral("color:#d64545;"));
        m_status->setWordWrap(true);
    }
}

SettingsPage::SettingsPage(QWidget *parent) : QWidget(parent) {
    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(28, 24, 28, 24);
    root->setSpacing(18);
    root->addWidget(makePageTitle(QStringLiteral("设置"), this));
    m_service = makeHint(QStringLiteral("本机服务：未知"), this);
    root->addWidget(m_service);

    auto *connCard = makeCard(this);
    auto *connLayout = new QVBoxLayout(connCard);
    connLayout->setContentsMargins(24, 20, 24, 20);
    connLayout->setSpacing(8);
    connLayout->addWidget(makeCardTitle(QStringLiteral("连接设置"), connCard));
    connLayout->addWidget(makeHint(QStringLiteral("信令服务器"), connCard));
    m_server = new QLineEdit(connCard);
    m_server->setPlaceholderText(QStringLiteral("https://signaling.example.com"));
    connLayout->addWidget(m_server);
    m_allowInsecureHttp = new QCheckBox(
        QStringLiteral("允许不安全 HTTP（仅测试：明文传输设备令牌）"), connCard);
    connLayout->addWidget(m_allowInsecureHttp);
    connLayout->addWidget(makeHint(QStringLiteral("STUN 服务器（每行一个）"), connCard));
    m_stun = new QPlainTextEdit(connCard);
    m_stun->setFixedHeight(86);
    m_stun->setPlaceholderText(QStringLiteral("stun.cloudflare.com:3478"));
    connLayout->addWidget(m_stun);

    connLayout->addWidget(makeSeparator(connCard));
    auto *qualityRow = new QHBoxLayout();
    qualityRow->setSpacing(10);
    qualityRow->addWidget(new QLabel(QStringLiteral("分辨率"), connCard));
    m_resolution = new QComboBox(connCard);
    m_resolution->addItem(QStringLiteral("智能 1080P (自动)"), QStringLiteral("auto"));
    m_resolution->addItem(QStringLiteral("原生 (2K/4K)"), QStringLiteral("native"));
    m_resolution->addItem(QStringLiteral("1080p"), QStringLiteral("1080p"));
    m_resolution->addItem(QStringLiteral("720p"), QStringLiteral("720p"));
    m_resolution->addItem(QStringLiteral("540p"), QStringLiteral("540p"));
    qualityRow->addWidget(m_resolution);
    qualityRow->addSpacing(14);
    qualityRow->addWidget(new QLabel(QStringLiteral("编码"), connCard));
    m_codec = new QComboBox(connCard);
    m_codec->addItem(QStringLiteral("H.264"), QStringLiteral("h264"));
    m_codec->addItem(QStringLiteral("H.265 (HEVC)"), QStringLiteral("hevc"));
    qualityRow->addWidget(m_codec);
    qualityRow->addSpacing(14);
    qualityRow->addWidget(new QLabel(QStringLiteral("帧率"), connCard));
    m_fps = new QComboBox(connCard);
    for (const int fps : {30, 60, 90, 144, 165, 240})
        m_fps->addItem(QStringLiteral("%1 fps").arg(fps), fps);
    qualityRow->addWidget(m_fps);
    qualityRow->addSpacing(14);
    qualityRow->addWidget(new QLabel(QStringLiteral("码率"), connCard));
    m_bitrate = new QComboBox(connCard);
    for (const int mbps : {4, 8, 14, 20, 30})
        m_bitrate->addItem(QStringLiteral("%1 Mbps").arg(mbps), mbps * 1000);
    qualityRow->addWidget(m_bitrate);
    qualityRow->addStretch();
    connLayout->addLayout(qualityRow);
    connLayout->addWidget(makeHint(
        QStringLiteral("画质在对方接受连接时生效（本机作为被控端）。实测：NVIDIA 硬编 720p 约 349 fps、"
                       "1080p 约 183 fps；要 240 fps 建议 720p/540p 且接收端使用硬解。"),
        connCard));

    auto *saveRow = new QHBoxLayout();
    m_status = makeHint(QStringLiteral("http 仅允许回环地址；修改服务器后会自动重连"), connCard);
    saveRow->addWidget(m_status, 1);
    auto *saveButton = new QPushButton(QStringLiteral("保存"), connCard);
    saveButton->setObjectName(QStringLiteral("primary"));
    saveButton->setCursor(Qt::PointingHandCursor);
    saveRow->addWidget(saveButton);
    connLayout->addSpacing(4);
    connLayout->addLayout(saveRow);
    root->addWidget(connCard);

    auto *logCard = makeCard(this);
    auto *logLayout = new QVBoxLayout(logCard);
    logLayout->setContentsMargins(24, 20, 24, 20);
    logLayout->setSpacing(8);
    logLayout->addWidget(makeCardTitle(QStringLiteral("诊断日志"), logCard));
    m_log = new QPlainTextEdit(logCard);
    m_log->setReadOnly(true);
    m_log->setPlaceholderText(QStringLiteral("事件日志"));
    logLayout->addWidget(m_log, 1);
    root->addWidget(logCard, 1);

    connect(saveButton, &QPushButton::clicked, this, &SettingsPage::save);
}

void SettingsPage::setSettings(const QString &serverUrl, const QStringList &stun, int fps,
                               int bitrateKbps, const QString &resolution,
                               const QString &codec, bool allowInsecureHttp) {
    m_allowInsecureHttp->setChecked(allowInsecureHttp);
    m_server->setText(serverUrl);
    m_stun->setPlainText(stun.join(QLatin1Char('\n')));
    const int fpsIndex = m_fps->findData(fps);
    m_fps->setCurrentIndex(fpsIndex >= 0 ? fpsIndex : 0);
    const int bitrateIndex = m_bitrate->findData(bitrateKbps);
    m_bitrate->setCurrentIndex(bitrateIndex >= 0 ? bitrateIndex : 0);
    const int resolutionIndex = m_resolution->findData(resolution);
    m_resolution->setCurrentIndex(resolutionIndex >= 0 ? resolutionIndex : 0);
    const int codecIndex = m_codec->findData(codec);
    m_codec->setCurrentIndex(codecIndex >= 0 ? codecIndex : 0);
}

void SettingsPage::setServiceStatus(const QString &text) {
    m_service->setText(QStringLiteral("本机服务：") + text);
}

void SettingsPage::appendLog(const QString &text) {
    m_log->appendPlainText(text);
}

void SettingsPage::setSaveResult(bool ok, const QString &message) {
    m_status->setText(ok ? QStringLiteral("已保存") : message);
    m_status->setStyleSheet(ok ? QStringLiteral("color:#1a9c5b;")
                               : QStringLiteral("color:#d64545;"));
}

void SettingsPage::save() {
    QStringList stun;
    for (const QString &line : m_stun->toPlainText().split(QLatin1Char('\n'))) {
        const QString entry = line.trimmed();
        if (!entry.isEmpty())
            stun.append(entry);
    }
    emit saveRequested(m_server->text().trimmed(), stun,
                       m_fps->currentData().toInt(), m_bitrate->currentData().toInt(),
                       m_resolution->currentData().toString(),
                       m_codec->currentData().toString(),
                       m_allowInsecureHttp->isChecked());
}
