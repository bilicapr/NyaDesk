#pragma once

#include <QJsonArray>
#include <QList>
#include <QMenu>
#include <QString>

#include "remoteview.h"

struct RemoteMonitorInfo {
    int index = 0;
    QString name;
    int width = 0;
    int height = 0;
    bool primary = false;
};

struct ControlCenterState {
    QList<RemoteMonitorInfo> monitors;
    int currentScreen = 0;

    // Quality
    QString qualityPreset = QStringLiteral("auto"); // auto, 30m, 14m, 8m, 4m, custom
    QString resolution = QStringLiteral("auto");    // auto, 1080p, 720p, 540p
    int fps = 60;                                   // 30, 60, 90, 144
    int bitrateKbps = 8000;
    int videoCodec = 0;
    bool hevcAvailable = false;

    // Window
    RemoteView::ScaleMode scaleMode = RemoteView::ScaleMode::Fit;
    bool vsync = false;
    bool miniWindow = false;
    int miniOpacity = 100; // 100, 90, 80, 70, 50
    bool fullscreen = false;

    // Audio
    int volume = 80;
    bool muted = false;

    // Security
    bool lockOnDisconnect = false;
    bool muteHost = false;
    QString privacyMode = QStringLiteral("off"); // off, monitor_off

    // Peripherals
    bool sendSystemKeys = true;
    bool clipboardSync = true;
    RemoteView::MouseMode mouseMode = RemoteView::MouseMode::Smart;

    // Tools & More
    bool viewOnly = false;
    bool showStats = false;
    bool hideFloatBallInFullscreen = false;
    bool hostControlAllowed = false;
    bool hostControlGranted = false;

    // Android peer navigation keys
    bool peerAndroid = false;
    bool videoReady = false;
};

// UU-style cascading Control Center popup menu for RemoteViewWindow.
class ControlCenterMenu : public QMenu {
    Q_OBJECT

public:
    explicit ControlCenterMenu(QWidget *parent = nullptr);

    void setState(const ControlCenterState &state);
    void popupBelow(QWidget *anchor);

signals:
    void screenSelected(int index);
    void nextScreenRequested();
    void qualityChanged(const QString &preset, const QString &resolution,
                        int fps, int bitrateKbps);
    void videoCodecRequested(int codecId);
    void scaleModeChanged(RemoteView::ScaleMode mode);
    void vsyncToggled(bool enabled);
    void miniWindowToggled(bool enabled);
    void miniOpacityChanged(int percent);
    void volumeChanged(int volume, bool muted);
    void lockOnDisconnectToggled(bool enabled);
    void lockScreenNowRequested();
    void revokeControlRequested();
    void muteHostToggled(bool enabled);
    void privacyModeChanged(const QString &mode);
    void sendSystemKeysToggled(bool enabled);
    void clipboardSyncToggled(bool enabled);
    void mouseModeChanged(RemoteView::MouseMode mode);
    void keyComboRequested(const QString &label, const QList<quint16> &hidCodes);
    void screenshotRequested();
    void viewOnlyToggled(bool enabled);
    void refreshFrameRequested();
    void showStatsToggled(bool enabled);
    void hideFloatBallToggled(bool enabled);
    void openDebugLogRequested();
    void toggleFullscreenRequested();
    void disconnectRequested();

private:
    void rebuild();
    QMenu *createStyledSubmenu(const QString &iconName, const QString &title, QMenu *parentMenu);
    QAction *addRichItem(QMenu *menu, const QString &iconName, const QString &title,
                         const QString &subtitle, const QString &shortcut = QString(),
                         bool active = false, bool danger = false);
    void addSectionHeader(QMenu *menu, const QString &text);

    ControlCenterState m_state;
    bool m_dirty = true;
};
