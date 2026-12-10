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

#include <optional>

using namespace PageWidgets;

namespace {
const auto kClientLock = QStringLiteral("security/client_lock");
const auto kLockHash = QStringLiteral("security/lock_hash");
const auto kLockOnAssist = QStringLiteral("security/lock_on_assist");
const auto kLockOnMinimize = QStringLiteral("security/lock_on_minimize");

QString hashPassword(const QString &password) {
    return QString::fromLatin1(
        QCryptographicHash::hash(password.toUtf8(), QCryptographicHash::Sha256).toHex());
}

QLineEdit *addPasswordField(FramelessDialog &dialog, const char *placeholder) {
    auto *field = new QLineEdit(&dialog);
    I18n::bind(field, &QLineEdit::setPlaceholderText, placeholder);
    I18n::bind(field, &QWidget::setAccessibleName, placeholder);
    field->setEchoMode(QLineEdit::Password);
    field->setFixedHeight(34);
    dialog.bodyLayout()->addWidget(field);
    return field;
}

QLabel *addPasswordError(FramelessDialog &dialog) {
    auto *error = new QLabel(&dialog);
    error->setObjectName(QStringLiteral("errorLabel"));
    error->setWordWrap(true);
    error->hide();
    dialog.bodyLayout()->addWidget(error);
    return error;
}

QHBoxLayout *addPasswordButtons(FramelessDialog &dialog, const char *action) {
    auto *buttons = new QHBoxLayout();
    buttons->addStretch();
    auto *cancel = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "取消"), &dialog);
    cancel->setObjectName(QStringLiteral("outlineBtn"));
    cancel->setMinimumSize(76, 32);
    QObject::connect(cancel, &QPushButton::clicked, &dialog, &QDialog::reject);
    buttons->addWidget(cancel);
    auto *submit = I18n::make<QPushButton>(action, &dialog);
    submit->setObjectName(QStringLiteral("primary"));
    submit->setMinimumSize(76, 32);
    submit->setDefault(true);
    buttons->addWidget(submit);
    dialog.bodyLayout()->addLayout(buttons);
    return buttons;
}

bool verifyExistingPassword(QWidget *parent, const QString &expectedHash) {
    if (expectedHash.isEmpty())
        return true;

    FramelessDialog dialog(parent);
    I18n::bind(&dialog, &QWidget::setWindowTitle, QT_TRANSLATE_NOOP("NyaDesk", "验证安全密码"));
    dialog.setFixedWidth(360);
    dialog.bodyLayout()->setContentsMargins(24, 20, 24, 20);
    dialog.bodyLayout()->setSpacing(10);
    auto *password = addPasswordField(dialog, QT_TRANSLATE_NOOP("NyaDesk", "输入当前安全密码"));
    auto *error = addPasswordError(dialog);
    addPasswordButtons(dialog, QT_TRANSLATE_NOOP("NyaDesk", "确认"));
    auto *submit = dialog.findChild<QPushButton *>(QStringLiteral("primary"));
    QObject::connect(submit, &QPushButton::clicked, &dialog, [&] {
        if (hashPassword(password->text()) == expectedHash) {
            dialog.accept();
            return;
        }
        error->setText(I18n::tr("安全密码不正确"));
        error->show();
        password->selectAll();
        password->setFocus();
    });
    password->setFocus();
    return dialog.exec() == QDialog::Accepted;
}

std::optional<QString> promptLockPassword(QWidget *parent, bool hasPassword) {
    FramelessDialog dialog(parent);
    I18n::bind(&dialog, &QWidget::setWindowTitle, QT_TRANSLATE_NOOP("NyaDesk", "设置安全密码"));
    dialog.setFixedWidth(360);
    auto *layout = dialog.bodyLayout();
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(10);
    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "用于锁定与解锁 NyaDesk 客户端设置"),
                               &dialog));
    auto *password = addPasswordField(
        dialog, QT_TRANSLATE_NOOP("NyaDesk", "输入新安全密码（至少 4 位）"));
    auto *confirmation = addPasswordField(dialog, QT_TRANSLATE_NOOP("NyaDesk", "再次确认安全密码"));
    auto *error = addPasswordError(dialog);
    auto *buttons = addPasswordButtons(dialog, QT_TRANSLATE_NOOP("NyaDesk", "保存"));
    auto *submit = dialog.findChild<QPushButton *>(QStringLiteral("primary"));
    std::optional<QString> newHash;
    QObject::connect(submit, &QPushButton::clicked, &dialog, [&] {
        const QString value = password->text();
        if (value.size() < 4) {
            error->setText(I18n::tr("安全密码至少需要 4 位字符"));
        } else if (value != confirmation->text()) {
            error->setText(I18n::tr("两次输入的密码不一致"));
        } else {
            newHash = hashPassword(value);
            dialog.accept();
            return;
        }
        error->show();
    });
    if (hasPassword) {
        auto *remove = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "移除安全密码"), &dialog);
        remove->setObjectName(QStringLiteral("outlineBtn"));
        remove->setMinimumHeight(32);
        buttons->insertWidget(0, remove);
        QObject::connect(remove, &QPushButton::clicked, &dialog, [&] {
            newHash = QString();
            dialog.accept();
        });
    }
    password->setFocus();
    dialog.exec();
    return newHash;
}
} // namespace

bool ClientLock::enabledFor(Trigger trigger) {
    const QSettings store;
    const auto &key = trigger == Trigger::Minimize ? kLockOnMinimize : kLockOnAssist;
    return store.value(kClientLock, false).toBool() && store.value(key, false).toBool() &&
           !store.value(kLockHash).toString().isEmpty();
}

bool ClientLock::matchesPassword(const QString &password) {
    const QString expected = QSettings().value(kLockHash).toString();
    return !expected.isEmpty() && hashPassword(password) == expected;
}

bool ClientLock::authorizeSettings(QWidget *parent) {
    const QSettings store;
    return !store.value(kClientLock, false).toBool() ||
           verifyExistingPassword(parent, store.value(kLockHash).toString());
}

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

        // Keyboard/mouse grant is independent from auto-accept: a user can
        // accept connections but still restrict them to screen viewing.
        cl->addWidget(makeSeparator(card));
        auto *controlSwCtrl = makeSwitchControl(card, &m_allowControl, true);
        connect(m_allowControl, &QAbstractButton::toggled, this, [this](bool checked) {
            emit allowControlChanged(checked);
        });
        cl->addWidget(makeSettingsRow(
            card, QStringLiteral("keyboard"),
            QT_TRANSLATE_NOOP("NyaDesk", "允许远程控制（键鼠）"),
            QT_TRANSLATE_NOOP("NyaDesk", "关闭后，其他设备连接本机时默认仅能观看屏幕，无法使用键盘和鼠标"),
            controlSwCtrl));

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

        const bool lockOn = store.value(kClientLock, false).toBool();
        auto *swCtrl = makeSwitchControl(card, &m_clientLock, lockOn);
        cl->addWidget(makeSettingsRow(
            card, QStringLiteral("lock"), QT_TRANSLATE_NOOP("NyaDesk", "客户端锁定"),
            QT_TRANSLATE_NOOP("NyaDesk", "防止客户端设置被修改，保障数据与使用安全"), swCtrl));

        m_lockDetails = new QWidget(card);
        auto *dl = new QVBoxLayout(m_lockDetails);
        dl->setContentsMargins(0, 0, 0, 0);
        dl->setSpacing(0);

        dl->addWidget(makeSeparator(m_lockDetails));
        const bool hasPwd = !store.value(kLockHash).toString().isEmpty();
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
            m_lockDetails, &m_lockOnAssist, store.value(kLockOnAssist, false).toBool());
        connect(m_lockOnAssist, &QAbstractButton::toggled, this, [this](bool checked) {
            setLockOption(m_lockOnAssist, kLockOnAssist, checked);
        });
        dl->addWidget(makeSettingsRow(
            m_lockDetails, {}, QT_TRANSLATE_NOOP("NyaDesk", "远程协助本设备期间，自动锁定客户端"),
            QT_TRANSLATE_NOOP("NyaDesk", "远程协助结束后，客户端将自动解锁"), assistSw, true));

        dl->addWidget(makeSeparator(m_lockDetails));
        auto *minSw = makeSwitchControl(
            m_lockDetails, &m_lockOnMinimize, store.value(kLockOnMinimize, false).toBool());
        connect(m_lockOnMinimize, &QAbstractButton::toggled, this, [this](bool checked) {
            setLockOption(m_lockOnMinimize, kLockOnMinimize, checked);
        });
        dl->addWidget(makeSettingsRow(m_lockDetails, {}, QT_TRANSLATE_NOOP("NyaDesk", "最小化时自动锁定客户端"),
                                      {}, minSw, true));

        m_lockDetails->setVisible(lockOn);
        cl->addWidget(m_lockDetails);

        connect(m_clientLock, &QAbstractButton::toggled, this, [this](bool checked) {
            setLockOption(m_clientLock, kClientLock, checked);
        });

        secLayout->addWidget(card);
    }

    secLayout->addStretch();
}

void SettingsPage::setPolicy(bool autoAccept) {
    setSwitchCheckedSilent(m_allowRemote, autoAccept);
}

void SettingsPage::setAllowControl(bool allowControl) {
    setSwitchCheckedSilent(m_allowControl, allowControl);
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

void SettingsPage::setLockOption(SwitchButton *control, const QString &key, bool checked) {
    QSettings store;
    const bool previous = store.value(key, false).toBool();
    if (checked == previous)
        return;
    setSwitchCheckedSilent(control, previous);

    const QString oldHash = store.value(kLockHash).toString();
    if (!verifyExistingPassword(this, oldHash))
        return;
    std::optional<QString> newHash;
    if (checked && oldHash.isEmpty()) {
        newHash = promptLockPassword(this, false);
        if (!newHash)
            return;
    }
    if (store.value(kLockHash).toString() != oldHash)
        return;
    if (newHash)
        store.setValue(kLockHash, *newHash);
    store.setValue(key, checked);
    refreshLockControls();
}

void SettingsPage::refreshLockControls() {
    const QSettings store;
    const bool enabled = store.value(kClientLock, false).toBool();
    setSwitchCheckedSilent(m_clientLock, enabled);
    setSwitchCheckedSilent(m_lockOnAssist, store.value(kLockOnAssist, false).toBool());
    setSwitchCheckedSilent(m_lockOnMinimize, store.value(kLockOnMinimize, false).toBool());
    m_lockDetails->setVisible(enabled);
    m_lockPwdBtn->setText(store.value(kLockHash).toString().isEmpty() ? I18n::tr("设置")
                                                                     : I18n::tr("修改"));
}

void SettingsPage::openLockPasswordDialog() {
    QSettings store;
    const QString oldHash = store.value(kLockHash).toString();
    if (!verifyExistingPassword(this, oldHash))
        return;
    const auto newHash = promptLockPassword(this, !oldHash.isEmpty());
    if (!newHash || store.value(kLockHash).toString() != oldHash)
        return;
    if (newHash->isEmpty()) {
        store.setValue(kClientLock, false);
        store.remove(kLockHash);
    } else {
        store.setValue(kLockHash, *newHash);
    }
    refreshLockControls();
}
