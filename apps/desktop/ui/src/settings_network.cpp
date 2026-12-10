#include "pages.h"

#include "pagewidgets.h"
#include "preferences.h"
#include "switchbutton.h"

#include <QComboBox>
#include <QEvent>
#include <QFrame>
#include <QHostAddress>
#include <QJsonArray>
#include <QLabel>
#include <QLineEdit>
#include <QPlainTextEdit>
#include <QRegularExpression>
#include <QScrollArea>
#include <QSignalBlocker>
#include <QStackedWidget>
#include <QTimer>
#include <QUrl>
#include <QVBoxLayout>

using namespace PageWidgets;

void SettingsPage::buildNetworkTab() {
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
}

void SettingsPage::appendLog(const QString &text) {
    if (m_log)
        m_log->appendPlainText(text);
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
