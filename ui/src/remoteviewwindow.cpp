#include "remoteviewwindow.h"

#include <QAction>
#include <QCloseEvent>
#include <QHBoxLayout>
#include <QLabel>
#include <QStatusBar>
#include <QToolBar>

#include "netclient.h"
#include "remoteview.h"

RemoteViewWindow::RemoteViewWindow(NetClient *net, const QString &sessionId,
                                   const QString &peerTitle, QWidget *parent)
    : FramelessWindow(parent), m_net(net), m_sessionId(sessionId) {
    setWindowTitle(tr("NyaDesk — %1").arg(peerTitle));
    setAttribute(Qt::WA_DeleteOnClose);
    resize(1280, 800);

    auto *titleLeft = new QWidget(this);
    auto *titleRow = new QHBoxLayout(titleLeft);
    titleRow->setContentsMargins(2, 0, 0, 0);
    titleRow->setSpacing(8);
    auto *title = new QLabel(peerTitle, titleLeft);
    title->setObjectName(QStringLiteral("titleText"));
    titleRow->addWidget(title);
    installTitleBar(titleLeft);

    m_view = new RemoteView(this);
    m_view->setSessionId(sessionId.toLongLong());
    setCentralWidget(m_view);

    m_toolbar = addToolBar(tr("Session"));
    m_toolbar->setMovable(false);

    auto *fullscreen = m_toolbar->addAction(tr("全屏"));
    connect(fullscreen, &QAction::triggered, this, &RemoteViewWindow::toggleFullscreen);

    auto *disconnectAction = m_toolbar->addAction(tr("断开"));
    connect(disconnectAction, &QAction::triggered, this,
            &RemoteViewWindow::requestDisconnect);

    m_status = new QLabel(tr("已连接"), this);
    statusBar()->addWidget(m_status);

    connect(m_view, &RemoteView::inputEvent, this, [this](const QJsonObject &ev) {
        if (m_controlAllowed && m_net)
            m_net->sendInput(m_sessionId, ev);
    });
    connect(m_view, &RemoteView::escapePressed, this,
            &RemoteViewWindow::toggleFullscreen);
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
    m_status->setText(control ? tr("已连接 · 可控制")
                              : (view ? tr("已连接 · 仅观看")
                                      : tr("未授权")));
}

void RemoteViewWindow::toggleFullscreen() {
    m_fullscreen = !m_fullscreen;
    if (m_fullscreen) {
        m_toolbar->hide();
        statusBar()->hide();
        showFullScreen();
    } else {
        showNormal();
        m_toolbar->show();
        statusBar()->show();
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
    QMainWindow::closeEvent(event);
}
