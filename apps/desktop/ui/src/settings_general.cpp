#include "pages.h"

#include "pagewidgets.h"
#include "preferences.h"
#include "appstyle.h"
#include "framelessdialog.h"
#include "icons.h"
#include "switchbutton.h"

#ifdef Q_OS_WIN
#include <windows.h>
#endif

#include <QComboBox>
#include <QCoreApplication>
#include <QDesktopServices>
#include <QDir>
#include <QFrame>
#include <QHBoxLayout>
#include <QLabel>
#include <QPushButton>
#include <QScrollArea>
#include <QSettings>
#include <QStackedWidget>
#include <QStandardPaths>
#include <QUrl>
#include <QVBoxLayout>

using namespace PageWidgets;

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

void SettingsPage::buildGeneralTab() {
    QSettings store;
    const bool preventSleep = store.value(QStringLiteral("settings/prevent_sleep"), true).toBool();
    applySystemSleepPolicy(preventSleep);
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
            theme->setItemText(2, I18n::tr("黑暗色"));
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
            const QString picked = FramelessDialog::chooseDirectory(
                this, QT_TRANSLATE_NOOP("NyaDesk", "选择存储路径"), defaultSaveDir());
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
}
