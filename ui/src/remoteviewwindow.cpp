#include "remoteviewwindow.h"

#include <QCloseEvent>
#include <QHBoxLayout>
#include <QLabel>
#include <QPushButton>

#include "netclient.h"
#include "remoteview.h"

RemoteViewWindow::RemoteViewWindow(NetClient *net, const QString &sessionId,
                                   const QString &peerTitle, QWidget *parent)
    : FramelessWindow(parent), m_net(net), m_sessionId(sessionId) {
    setWindowTitle(tr("NyaDesk — %1").arg(peerTitle));
    setAttribute(Qt::WA_DeleteOnClose);
    resize(1280, 800);

    m_view = new RemoteView(this);
    m_view->setSessionId(sessionId.toLongLong());
    setCentralWidget(m_view);

    // Tab-like title: screen glyph, session name, close-session button.
    auto *tab = new QWidget(this);
    auto *tabRow = new QHBoxLayout(tab);
    tabRow->setContentsMargins(2, 0, 0, 0);
    tabRow->setSpacing(8);
    auto *screenGlyph = new QLabel(QStringLiteral("▣"), tab);
    screenGlyph->setStyleSheet(QStringLiteral("color:#2b6cf7;font-size:15px;"));
    tabRow->addWidget(screenGlyph);
    auto *tabTitle = new QLabel(peerTitle, tab);
    tabRow->addWidget(tabTitle);
    auto *closeSession = new QPushButton(QStringLiteral("✕"), tab);
    closeSession->setObjectName(QStringLiteral("titleButton"));
    closeSession->setFixedSize(22, 22);
    closeSession->setCursor(Qt::PointingHandCursor);
    closeSession->setToolTip(tr("断开连接"));
    connect(closeSession, &QPushButton::clicked, this, &RemoteViewWindow::requestDisconnect);
    tabRow->addWidget(closeSession);
    installTitleBar(tab);

    auto makeAction = [this](const QString &text, bool checkable) {
        auto *button = new QPushButton(text, this);
        button->setObjectName(QStringLiteral("titleGhost"));
        button->setCheckable(checkable);
        button->setCursor(Qt::PointingHandCursor);
        button->setFixedHeight(28);
        button->setFocusPolicy(Qt::NoFocus);
        return button;
    };
    m_duration = new QLabel(QStringLiteral("00:00:00"), this);
    m_duration->setObjectName(QStringLiteral("titleText"));
    addTitleAction(m_duration);

    m_statsButton = makeAction(tr("状态"), true);
    m_statsButton->setChecked(true);
    m_statsButton->setToolTip(tr("显示/隐藏实时状态"));
    addTitleAction(m_statsButton);

    auto *fullscreen = makeAction(tr("全屏"), false);
    addTitleAction(fullscreen);
    auto *disconnect = makeAction(tr("断开"), false);
    addTitleAction(disconnect);

    connect(fullscreen, &QPushButton::clicked, this, &RemoteViewWindow::toggleFullscreen);
    connect(disconnect, &QPushButton::clicked, this, &RemoteViewWindow::requestDisconnect);
    connect(m_statsButton, &QPushButton::toggled, this, [this](bool checked) {
        m_view->setOverlayVisible(checked);
    });
    connect(m_view, &RemoteView::inputEvent, this, [this](const QJsonObject &ev) {
        if (m_controlAllowed && m_net)
            m_net->sendInput(m_sessionId, ev);
    });
    connect(m_view, &RemoteView::escapePressed, this, &RemoteViewWindow::toggleFullscreen);

    m_start.start();
    m_clock.setInterval(1000);
    connect(&m_clock, &QTimer::timeout, this, [this] {
        const qint64 secs = m_start.elapsed() / 1000;
        m_duration->setText(QStringLiteral("%1:%2:%3")
                                .arg(secs / 3600, 2, 10, QLatin1Char('0'))
                                .arg((secs / 60) % 60, 2, 10, QLatin1Char('0'))
                                .arg(secs % 60, 2, 10, QLatin1Char('0')));
        m_view->setStatistics(m_rttMs, m_statsButton->isChecked());
    });
    m_clock.start();

    setPermission(true, true);
}

RemoteViewWindow::~RemoteViewWindow() = default;

void RemoteViewWindow::handleVideoFrame(const QByteArray &payload) {
    if (m_view)
        m_view->handleVideoFrame(payload);
}

void RemoteViewWindow::setPermission(bool view, bool control) {
    m_viewAllowed = view;
    m_controlAllowed = control;
    m_view->setControlEnabled(control);
    if (!view)
        m_view->clear();
}

void RemoteViewWindow::setStatus(double rttMs) {
    m_rttMs = rttMs;
    m_view->setStatistics(m_rttMs, m_statsButton->isChecked());
}

void RemoteViewWindow::toggleFullscreen() {
    m_fullscreen = !m_fullscreen;
    if (m_fullscreen) {
        setTitleBarVisible(false);
        showFullScreen();
    } else {
        showNormal();
        setTitleBarVisible(true);
    }
}

void RemoteViewWindow::requestDisconnect() {
    if (m_net)
        m_net->closeSession(m_sessionId);
    close();
}

void RemoteViewWindow::closeEvent(QCloseEvent *event) {
    if (m_net)
        m_net->closeSession(m_sessionId);
    emit closed(m_sessionId);
    FramelessWindow::closeEvent(event);
}
