#include "pages.h"

#include "pagewidgets.h"
#include "preferences.h"
#include "framelessdialog.h"
#include "switchbutton.h"

#include <QComboBox>
#include <QCryptographicHash>
#include <QFrame>
#include <QHBoxLayout>
#include <QLabel>
#include <QLineEdit>
#include <QPushButton>
#include <QRegularExpressionValidator>
#include <QScrollArea>
#include <QSettings>
#include <QSignalBlocker>
#include <QStackedWidget>
#include <QVBoxLayout>

using namespace PageWidgets;

void SettingsPage::buildSecurityTab() {
    QSettings store;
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
                                       : I18n::tr("已设置"));
    }
}

void SettingsPage::openCustomCodeDialog() {
    FramelessDialog dialog(this);
    I18n::bind(&dialog, &QWidget::setWindowTitle, QT_TRANSLATE_NOOP("NyaDesk", "修改自定义验证码"));
    dialog.setModal(true);
    dialog.setFixedWidth(360);

    auto *layout = dialog.bodyLayout();
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(10);
    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "请输入 6 位英文字母或数字（区分大小写，留空则清除）"), &dialog));

    auto *edit = new QLineEdit(&dialog);
    I18n::bind(edit, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "6 位英文字母或数字"));
    edit->setFixedHeight(34);
    edit->setValidator(new QRegularExpressionValidator(
        QRegularExpression(QStringLiteral("[A-Za-z0-9]{6}")), edit));
    edit->setText(m_customCodeValue);
    edit->selectAll();
    layout->addWidget(edit);

    auto *errLbl = new QLabel(&dialog);
    errLbl->setObjectName(QStringLiteral("errorLabel"));
    errLbl->setWordWrap(true);
    errLbl->hide();
    layout->addWidget(errLbl);

    layout->addSpacing(6);
    auto *btnRow = new QHBoxLayout();
    btnRow->addStretch();
    auto *cancelBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "取消"), &dialog);
    cancelBtn->setObjectName(QStringLiteral("outlineBtn"));
    cancelBtn->setMinimumSize(76, 32);
    connect(cancelBtn, &QPushButton::clicked, &dialog, &QDialog::reject);
    btnRow->addWidget(cancelBtn);
    auto *okBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "保存"), &dialog);
    okBtn->setObjectName(QStringLiteral("primary"));
    okBtn->setMinimumSize(76, 32);
    okBtn->setDefault(true);
    connect(okBtn, &QPushButton::clicked, &dialog, [&] {
        const QString v = edit->text().trimmed();
        if (!v.isEmpty() && !edit->hasAcceptableInput()) {
            errLbl->setText(I18n::tr("自定义验证码必须为 6 位英文字母或数字"));
            errLbl->show();
            return;
        }
        m_customCodeValue = v;
        if (m_customCodeState) {
            m_customCodeState->setText(v.isEmpty() ? I18n::tr("未设置")
                                                   : I18n::tr("已设置"));
        }
        dialog.accept();
    });
    btnRow->addWidget(okBtn);
    layout->addLayout(btnRow);

    if (dialog.exec() == QDialog::Accepted)
        emit pairingPolicyChanged(m_refresh, m_mode, m_customCodeValue);
}

void SettingsPage::openLockPasswordDialog() {
    FramelessDialog dialog(this);
    I18n::bind(&dialog, &QWidget::setWindowTitle, QT_TRANSLATE_NOOP("NyaDesk", "设置安全密码"));
    dialog.setModal(true);
    dialog.setFixedWidth(360);

    auto *layout = dialog.bodyLayout();
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(10);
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
    errLbl->setWordWrap(true);
    errLbl->hide();
    layout->addWidget(errLbl);

    layout->addSpacing(6);
    auto *btnRow = new QHBoxLayout();
    btnRow->addStretch();
    auto *cancelBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "取消"), &dialog);
    cancelBtn->setObjectName(QStringLiteral("outlineBtn"));
    cancelBtn->setMinimumSize(76, 32);
    connect(cancelBtn, &QPushButton::clicked, &dialog, &QDialog::reject);
    btnRow->addWidget(cancelBtn);
    auto *okBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "保存"), &dialog);
    okBtn->setObjectName(QStringLiteral("primary"));
    okBtn->setMinimumSize(76, 32);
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
