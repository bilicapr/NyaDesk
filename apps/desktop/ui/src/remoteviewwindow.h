#pragma once

#include <memory>
#include <mutex>

#include <QByteArray>
#include <QElapsedTimer>
#include <QJsonObject>
#include <QList>
#include <QPointer>
#include <QSize>
#include <QString>
#include <QTimer>

#include "controlcenter.h"
#include "framelesswindow.h"

class NetClient;
class RemoteView;
class AndroidNavRail;
class QLabel;
class QPushButton;
class QTabBar;
class QWidget;

class RemoteViewWindow : public FramelessWindow {
    Q_OBJECT

public:
    explicit RemoteViewWindow(NetClient *net, const QString &sessionId,
                              const QString &peerTitle,
                              QWidget *parent = nullptr);
    ~RemoteViewWindow() override;

    QString sessionId() const { return m_sessionId; }
    QString peerPlatform() const { return m_peerPlatform; }
    void setVideoCodecs(const QJsonArray &codecs);
    void setPeerPlatform(const QString &platform);
    void setPermission(bool view, bool control);
    bool sessionEnded() const { return m_sessionEnded; }
    void handleControlEvent(const QJsonObject &data);
    void setStatus(double rttMs, const QString &addr, const QString &transport);
    void notifyRemoteDisconnected(const QString &reason = {});

signals:
    void closed(const QString &sessionId);
    void reconnectRequested();

protected:
    bool event(QEvent *e) override;
    bool eventFilter(QObject *watched, QEvent *event) override;
    void closeEvent(QCloseEvent *event) override;
    void resizeEvent(QResizeEvent *event) override;

private:
    void toggleFullscreen();
    void toggleMiniWindow(bool enabled);
    void applyMiniOpacity(int percent);
    void requestDisconnect();
    void openControlCenter(QWidget *anchor);
    void rebuildScreenTabs();
    void updateSelectedScreen(int index);
    void selectScreen(int index);
    void selectNextScreen();
    void requestMonitorList();
    void detachVideoSink();
    bool hasControlGrant() const;
    bool hasEffectiveControl() const;
    void updateAndroidNav();
    void sendAndroidNavKeys(const QList<quint16> &codes);
    void applyAndroidWindowOrientation(const QSize &sourceSize);
    void positionAndroidRail();
    void resetAndroidWindowOrientation();
    void sendClipboardSyncIntent();
    void setViewOnly(bool enabled);
    void revokeRemoteControl();
    void updateSignalIndicator();
    void updatePerfPill();
    void applyAudioMute(bool muted);
    void updateFloatingBarVisibility();
    void showToast(const QString &message);
    void sendControl(const QJsonObject &params);
    bool canSyncClipboard() const;
    void onLocalClipboardChanged();
    void positionDisconnectBanner();

    struct VideoSinkGate {
        std::mutex mu;
        RemoteView *view = nullptr;
    };

    QPointer<NetClient> m_net;
    RemoteView *m_view = nullptr;
    std::shared_ptr<VideoSinkGate> m_videoGate;
    ControlCenterMenu *m_menu = nullptr;
    ControlCenterState m_state;

    // Top bar elements
    QTabBar *m_screenTabs = nullptr;
    QTimer m_screenSwitchTimer;
    int m_renderedScreen = -1;
    int m_requestedScreen = -1;
    QLabel *m_signalBars = nullptr;
    QLabel *m_perfPill = nullptr;
    QLabel *m_duration = nullptr;
    // Floating Android navigation rail, only visible for an Android peer.
    AndroidNavRail *m_androidRail = nullptr;
    QPushButton *m_controlCenterButton = nullptr;

    // Fullscreen floating pill, toast, and unexpected disconnect banner
    QWidget *m_floatingBar = nullptr;
    QLabel *m_floatDuration = nullptr;
    QPushButton *m_floatMenuBtn = nullptr;
    QLabel *m_toast = nullptr;
    QTimer m_toastTimer;
    QWidget *m_disconnectBanner = nullptr;
    QLabel *m_disconnectReason = nullptr;

    QTimer m_clock;
    QElapsedTimer m_start;
    double m_rttMs = -1.0;
    QString m_transport;
    QString m_sessionId;
    QString m_peerPlatform;
    enum class AppliedOrientation { None, Portrait, Landscape };
    AppliedOrientation m_appliedOrientation = AppliedOrientation::None;
    // Direction of the last video source size seen, used to distinguish a real
    // phone rotation from other source-size churn (resolution/screen changes).
    AppliedOrientation m_lastSourceOrientation = AppliedOrientation::None;
    // Set while this window resizes itself; keeps resizeEvent from mistaking a
    // programmatic resize for a user drag.
    bool m_programmaticResize = false;
    // Expected size of the next programmatic resize, in case the platform
    // delivers the resize event asynchronously.
    QSize m_programmaticSize;
    // True once the user dragged an edge/corner; auto-fit must not override it
    // until the video source actually rotates.
    bool m_userResized = false;
    bool m_frameReady = false;
    QRect m_normalGeometry;
    QByteArray m_lastClipboardHash;
    bool m_viewAllowed = true;
    bool m_controlAllowed = false;
    bool m_controlRevoked = false;
    bool m_userDisconnected = false;
    bool m_sessionEnded = false;
};
