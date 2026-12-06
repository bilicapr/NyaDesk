#pragma once

#include <QString>

#include "framelesswindow.h"

class NetClient;
class RemoteView;
class QLabel;
class QToolBar;

class RemoteViewWindow : public FramelessWindow {
    Q_OBJECT

public:
    explicit RemoteViewWindow(NetClient *net, const QString &sessionId,
                              const QString &peerTitle,
                              QWidget *parent = nullptr);
    ~RemoteViewWindow() override;

    QString sessionId() const { return m_sessionId; }
    void setPermission(bool view, bool control);
    void handleVideoFrame(const QByteArray &payload);

signals:
    void closed(const QString &sessionId);

protected:
    void closeEvent(QCloseEvent *event) override;

private:
    void toggleFullscreen();
    void requestDisconnect();

    NetClient *m_net = nullptr;
    RemoteView *m_view = nullptr;
    QToolBar *m_toolbar = nullptr;
    QLabel *m_status = nullptr;
    QString m_sessionId;
    bool m_fullscreen = false;
    bool m_viewAllowed = true;
    bool m_controlAllowed = true;
};
