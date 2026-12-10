#include "appstyle.h"
#include "preferences.h"
#include "approvalpopup.h"
#include "icons.h"

#include <QApplication>
#include <QCloseEvent>
#include <QColor>
#include <QFrame>
#include <QGraphicsDropShadowEffect>
#include <QGridLayout>
#include <QGuiApplication>
#include <QHBoxLayout>
#include <QIcon>
#include <QLabel>
#include <QPushButton>
#include <QScreen>
#include <QShowEvent>
#include <QTimer>
#include <QVBoxLayout>

namespace {

constexpr int kCardWidth = 376;
constexpr int kShadowPad = 12;
constexpr int kScreenMargin = 18;
constexpr int kStackGap = 12;

QString formatDeviceId(const QString &id) {
    const QString trimmed = id.trimmed();
    if (trimmed.size() != 9)
        return trimmed;
    return trimmed.left(3) + QLatin1Char(' ') + trimmed.mid(3, 3) + QLatin1Char(' ') +
           trimmed.right(3);
}

} // namespace

ApprovalPopup::ApprovalPopup(const Request &req, QWidget *parent)
    : QWidget(parent),
      m_sessionId(req.sessionId),
      m_allowControl(req.allowControl),
      m_remainingSec(req.timeoutSeconds > 0 ? req.timeoutSeconds : 45) {
    setWindowFlags(Qt::Tool | Qt::FramelessWindowHint | Qt::WindowStaysOnTopHint);
    setAttribute(Qt::WA_TranslucentBackground);
    setWindowTitle(I18n::tr("远程协助连接请求"));

    auto *outer = new QVBoxLayout(this);
    outer->setContentsMargins(kShadowPad, kShadowPad, kShadowPad, kShadowPad);
    outer->setSpacing(0);

    auto *card = new QFrame(this);
    card->setObjectName(QStringLiteral("approvalCard"));
    card->setFixedWidth(kCardWidth);


    auto *shadow = new QGraphicsDropShadowEffect(card);
    shadow->setBlurRadius(22);
    shadow->setOffset(0, 4);
    shadow->setColor(QColor(15, 23, 42, 52));
    card->setGraphicsEffect(shadow);

    auto *layout = new QVBoxLayout(card);
    layout->setContentsMargins(18, 16, 18, 16);
    layout->setSpacing(12);

    // --- Header ---
    auto *headerRow = new QHBoxLayout();
    headerRow->setContentsMargins(0, 0, 0, 0);
    headerRow->setSpacing(8);

    auto *iconLabel = new QLabel(card);
    const QColor shieldColor =
        req.hasPairingCode ? QColor(0x2b, 0x6c, 0xf7) : QColor(0xd9, 0x77, 0x06);
    iconLabel->setPixmap(Icons::pixmap(QStringLiteral("shield-alert"), shieldColor, 20));
    iconLabel->setFixedSize(20, 20);
    iconLabel->setAlignment(Qt::AlignCenter);
    iconLabel->setStyleSheet(QStringLiteral("background:transparent;"));
    headerRow->addWidget(iconLabel);

    auto *titleLabel = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "远程协助连接请求"), card);
    titleLabel->setObjectName(QStringLiteral("approvalTitle"));
    headerRow->addWidget(titleLabel);
    headerRow->addStretch();

    m_countdownLabel = new QLabel(card);
    m_countdownLabel->setAlignment(Qt::AlignCenter);
    updateCountdownBadge();
    headerRow->addWidget(m_countdownLabel);
    layout->addLayout(headerRow);

    // --- Warning subtitle ---
    auto *subtitle = new QLabel(
        req.hasPairingCode ? I18n::tr("对方已提供配对码，正在请求连接您的电脑")
                           : I18n::tr("对方未使用配对码，正在请求连接您的电脑"),
        card);
    subtitle->setWordWrap(true);
    subtitle->setStyleSheet(
        req.hasPairingCode
            ? QStringLiteral("background:#eff6ff;color:#1d4ed8;border:1px solid #bfdbfe;"
                             "border-radius:8px;padding:6px 10px;font-size:12px;")
            : QStringLiteral("background:#fffbeb;color:#b45309;border:1px solid #fde68a;"
                             "border-radius:8px;padding:6px 10px;font-size:12px;"));
    layout->addWidget(subtitle);

    // --- Info grid ---
    auto *infoBox = new QFrame(card);
    infoBox->setObjectName(QStringLiteral("approvalInfoBox"));
    auto *grid = new QGridLayout(infoBox);
    grid->setContentsMargins(12, 10, 12, 10);
    grid->setHorizontalSpacing(12);
    grid->setVerticalSpacing(7);
    grid->setColumnStretch(1, 1);

    auto makeKey = [infoBox](const QString &text) {
        auto *lbl = new QLabel(text, infoBox);
        lbl->setObjectName(QStringLiteral("approvalKey"));
        lbl->setMinimumWidth(68);
        return lbl;
    };
    auto makeVal = [infoBox](const QString &text) {
        auto *lbl = new QLabel(text, infoBox);
        lbl->setObjectName(QStringLiteral("approvalVal"));
        lbl->setTextInteractionFlags(Qt::TextSelectableByMouse);
        lbl->setWordWrap(true);
        return lbl;
    };

    // Row 0: 控制者设备
    grid->addWidget(makeKey(I18n::tr("控制者设备")), 0, 0, Qt::AlignTop);
    const QString name = req.fromName.trimmed();
    const QString formattedId = formatDeviceId(req.fromDeviceId);
    if (!name.isEmpty() && !formattedId.isEmpty()) {
        auto *devCol = new QVBoxLayout();
        devCol->setContentsMargins(0, 0, 0, 0);
        devCol->setSpacing(1);
        devCol->addWidget(makeVal(name));
        auto *idLbl = new QLabel(formattedId, infoBox);
        idLbl->setObjectName(QStringLiteral("approvalMuted"));
        idLbl->setTextInteractionFlags(Qt::TextSelectableByMouse);
        devCol->addWidget(idLbl);
        grid->addLayout(devCol, 0, 1);
    } else {
        const QString fallbackDev =
            !name.isEmpty() ? name : (!formattedId.isEmpty() ? formattedId : I18n::tr("未知设备"));
        grid->addWidget(makeVal(fallbackDev), 0, 1);
    }

    // Row 1: 操作系统
    grid->addWidget(makeKey(I18n::tr("操作系统")), 1, 0, Qt::AlignVCenter);
    const QString platform =
        req.fromPlatform.trimmed().isEmpty() ? I18n::tr("未知") : req.fromPlatform.trimmed();
    grid->addWidget(makeVal(platform), 1, 1);

    // Row 2: 公网 IP
    grid->addWidget(makeKey(I18n::tr("公网 IP")), 2, 0, Qt::AlignVCenter);
    const QString publicIp = req.fromPublicIp.trimmed().isEmpty()
                                 ? I18n::tr("局域网直连 / 未知")
                                 : req.fromPublicIp.trimmed();
    grid->addWidget(makeVal(publicIp), 2, 1);

    layout->addWidget(infoBox);

    // --- Action buttons ---
    auto *btnRow = new QHBoxLayout();
    btnRow->setContentsMargins(0, 2, 0, 0);
    btnRow->setSpacing(8);

    auto *acceptBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "同意"), card);
    acceptBtn->setObjectName(QStringLiteral("approvalAccept"));
    AppStyle::bindColorIcon(acceptBtn, QStringLiteral("check"), QColor(0xff, 0xff, 0xff), 15);
    acceptBtn->setIconSize(QSize(15, 15));
    acceptBtn->setCursor(Qt::PointingHandCursor);
    connect(acceptBtn, &QPushButton::clicked, this, [this] { decideAccept(m_allowControl); });
    btnRow->addWidget(acceptBtn, 1);

    if (m_allowControl) {
        auto *viewOnlyBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "仅观看"), card);
        viewOnlyBtn->setObjectName(QStringLiteral("approvalViewOnly"));
        AppStyle::bindColorIcon(viewOnlyBtn, QStringLiteral("eye"), QColor(0x1f, 0x23, 0x29), 15);
        viewOnlyBtn->setIconSize(QSize(15, 15));
        viewOnlyBtn->setCursor(Qt::PointingHandCursor);
        connect(viewOnlyBtn, &QPushButton::clicked, this, [this] { decideAccept(false); });
        btnRow->addWidget(viewOnlyBtn, 1);
    }

    auto *rejectBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "拒绝"), card);
    rejectBtn->setObjectName(QStringLiteral("approvalReject"));
    AppStyle::bindColorIcon(rejectBtn, QStringLiteral("close"), QColor(0xff, 0xff, 0xff), 15);
    rejectBtn->setIconSize(QSize(15, 15));
    rejectBtn->setCursor(Qt::PointingHandCursor);
    connect(rejectBtn, &QPushButton::clicked, this,
            [this] { decideReject(I18n::tr("对方拒绝了连接请求")); });
    btnRow->addWidget(rejectBtn, 1);

    layout->addLayout(btnRow);
    outer->addWidget(card);

    adjustSize();

    m_timer = new QTimer(this);
    m_timer->setInterval(1000);
    connect(m_timer, &QTimer::timeout, this, &ApprovalPopup::onTick);
    m_timer->start();
}

void ApprovalPopup::positionBottomRight(int stackOffset) {
    m_stackOffset = stackOffset;
    adjustSize();
    QScreen *screen = QGuiApplication::primaryScreen();
    if (!screen)
        return;
    const QRect avail = screen->availableGeometry();
    const QSize sz = sizeHint().expandedTo(size());
    const int cardHeight = sz.height() - 2 * kShadowPad;

    int x = avail.x() + avail.width() - sz.width() - kScreenMargin + kShadowPad;
    int y = avail.y() + avail.height() - sz.height() - kScreenMargin + kShadowPad -
            stackOffset * (cardHeight + kStackGap);
    if (x < avail.x())
        x = avail.x();
    if (y < avail.y())
        y = avail.y();
    move(x, y);
}

void ApprovalPopup::dismissSilently() {
    m_decided = true;
    if (m_timer)
        m_timer->stop();
    close();
}

void ApprovalPopup::showEvent(QShowEvent *event) {
    QWidget::showEvent(event);
    if (!m_shownOnce) {
        m_shownOnce = true;
        positionBottomRight(m_stackOffset);
        QApplication::beep();
    }
}

void ApprovalPopup::closeEvent(QCloseEvent *event) {
    if (m_timer)
        m_timer->stop();
    if (!m_decided) {
        m_decided = true;
        emit rejected(m_sessionId, I18n::tr("对方拒绝了连接请求"));
    }
    QWidget::closeEvent(event);
}

void ApprovalPopup::onTick() {
    if (m_decided) {
        m_timer->stop();
        return;
    }
    --m_remainingSec;
    if (m_remainingSec <= 0) {
        m_remainingSec = 0;
        updateCountdownBadge();
        decideReject(I18n::tr("等待确认超时"));
        return;
    }
    updateCountdownBadge();
}

void ApprovalPopup::updateCountdownBadge() {
    if (!m_countdownLabel)
        return;
    m_countdownLabel->setText(QStringLiteral("%1s").arg(m_remainingSec));
    const bool urgent = m_remainingSec <= 10;
    m_countdownLabel->setStyleSheet(
        urgent ? QStringLiteral("background:#fee2e2;color:#dc2626;border-radius:10px;"
                                "padding:2px 9px;font-size:12px;font-weight:700;")
               : QStringLiteral("background:#fff4e5;color:#d97706;border-radius:10px;"
                                "padding:2px 9px;font-size:12px;font-weight:700;"));
}

void ApprovalPopup::decideAccept(bool control) {
    if (m_decided)
        return;
    m_decided = true;
    if (m_timer)
        m_timer->stop();
    emit accepted(m_sessionId, true, control);
    close();
}

void ApprovalPopup::decideReject(const QString &reason) {
    if (m_decided)
        return;
    m_decided = true;
    if (m_timer)
        m_timer->stop();
    emit rejected(m_sessionId, reason);
    close();
}
