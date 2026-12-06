#pragma once

#include <QElapsedTimer>
#include <QPointer>
#include <QString>
#include <QTimer>

#include "framelesswindow.h"

class NetClient;
class RemoteView;
class QLabel;
class QPushButton;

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
    void setStatus(double rttMs);

signals:
    void closed(const QString &sessionId);

protected:
    void closeEvent(QCloseEvent *event) override;

private:
    void toggleFullscreen();
    void requestDisconnect();

    QPointer<NetClient> m_net;
    RemoteView *m_view = nullptr;
    QLabel *m_duration = nullptr;
    QPushButton *m_statsButton = nullptr;
    QTimer m_clock;
    QElapsedTimer m_start;
    double m_rttMs = -1.0;
    QString m_sessionId;
    bool m_fullscreen = false;
    bool m_viewAllowed = true;
    bool m_controlAllowed = true;
};
