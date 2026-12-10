#include "pages.h"

#include "pagewidgets.h"
#include "preferences.h"
#include "appstyle.h"
#include "nyadesk_core.h"
#include "switchbutton.h"

#include <iterator>

#include <QComboBox>
#include <QFrame>
#include <QHBoxLayout>
#include <QJsonArray>
#include <QLabel>
#include <QLineEdit>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QScrollArea>
#include <QSettings>
#include <QSignalBlocker>
#include <QStackedWidget>
#include <QVBoxLayout>

using namespace PageWidgets;

SettingsPage::SettingsPage(QWidget *parent) : QWidget(parent) {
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

    buildGeneralTab();
    buildSecurityTab();
    buildQualityTab();
    buildNetworkTab();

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

void SettingsPage::buildQualityTab() {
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
        if (nyadesk_decoder_supports_hevc())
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
