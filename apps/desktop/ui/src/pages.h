#pragma once

#include <QJsonObject>
#include <QString>
#include <QStringList>
#include <QWidget>

class QCheckBox;
class QComboBox;
class QFrame;
class QGridLayout;
class QHBoxLayout;
class QLabel;
class QLineEdit;
class QMenu;
class QActionGroup;
class QPushButton;
class QPlainTextEdit;
class QScrollArea;
class QStackedWidget;
class QTimer;
class QVBoxLayout;
class SwitchButton;

namespace ClientLock {
enum class Trigger { Minimize, Assistance };
bool enabledFor(Trigger trigger);
bool matchesPassword(const QString &password);
bool authorizeSettings(QWidget *parent);
}

// 「远程协助」页：本设备卡片（策略开关、设备 ID、配对码）+ 伙伴连接卡片。
class AssistPage : public QWidget {
    Q_OBJECT

public:
    explicit AssistPage(QWidget *parent = nullptr);
    static QString deviceDisplayName(const QString &id);
    void setDeviceId(const QString &deviceId, const QString &name);
    void setPolicy(bool autoAccept);
    void setPairingPolicy(const QString &refresh, const QString &mode, const QString &customCode);
    void setPairingCode(const QString &code);
    void setBusy(bool busy, const QString &status = {});
    void setConnectingStatus(const QString &status, bool isError = false);
    void refreshRecents();
    void rememberDevice(const QString &id);
    void fillPeerInput(const QString &deviceId);

signals:
    void connectRequested(const QString &input, const QString &password);
    void cancelRequested();
    void pairingRequested();
    void policyChanged(bool autoAccept);
    void pairingPolicyChanged(const QString &refresh, const QString &mode, const QString &customCode);
    void favoritesChanged();
    void busyChanged(bool busy);

private:
    void submit();
    void rebuildRecents();
    void flashCopied(QPushButton *button, QTimer *timer, const QString &originalText);
    void updatePairDisplay();
    void updatePairHint();
    void emitPairingPolicy();

    QLabel *m_deviceId = nullptr;
    class PairCodeLabel;
    PairCodeLabel *m_pairCode = nullptr;
    QLabel *m_pairHint = nullptr;
    QLineEdit *m_input = nullptr;
    QPushButton *m_connectButton = nullptr;
    QLabel *m_connectStatus = nullptr;
    QPushButton *m_copyShareButton = nullptr;
    QPushButton *m_pairToggleButton = nullptr;
    QPushButton *m_pairMenuButton = nullptr;
    QPushButton *m_pairModeButton = nullptr;
    QMenu *m_pairModeMenu = nullptr;
    QActionGroup *m_pairModeGroup = nullptr;
    QMenu *m_refreshMenu = nullptr;
    QActionGroup *m_refreshGroup = nullptr;
    QTimer *m_copyIdTimer = nullptr;
    bool m_pairVisible = false;
    SwitchButton *m_autoAccept = nullptr;
    QGridLayout *m_recentLayout = nullptr;
    QString m_deviceIdRaw;
    QString m_pairCodeRaw;
    QString m_refresh = QStringLiteral("after_session");
    QString m_mode = QStringLiteral("temporary");
    QString m_customCodeValue;
    bool m_busy = false;
};

// 「收藏设备」页：常用远程设备列表（添加、编辑备注/验证码、删除、一键连接）。
class FavoritesPage : public QWidget {
    Q_OBJECT

public:
    explicit FavoritesPage(QWidget *parent = nullptr);
    void reload();
    void setBusy(bool busy);

signals:
    void connectRequested(const QString &deviceId, const QString &pairingCode);
    void favoritesChanged();

private:
    void openEditor(const QString &existingId = {});
    void rebuildList();

    QVBoxLayout *m_listLayout = nullptr;
    QWidget *m_listHost = nullptr;
    bool m_busy = false;
};

// 「设置」页：分标签页（常规 / 安全 / 画质 / 网络），卡片式行布局。
class SettingsPage : public QWidget {
    Q_OBJECT

public:
    explicit SettingsPage(QWidget *parent = nullptr);
    void setSettings(const QString &serverUrl, const QStringList &stun, int fps,
                     int bitrateKbps, const QString &resolution, const QString &codec,
                     bool allowInsecureHttp, bool preferPhysicalUdp);
    void setPolicy(bool autoAccept);
    void setAllowControl(bool allowControl);
    void setPairingPolicy(const QString &refresh, const QString &mode, const QString &customCode);
    void appendLog(const QString &text);
    void setSaveResult(bool ok, const QString &message);
    void setNetworkDisconnected();
    void saveNetworkText();
    void finishNetworkSave(bool ok);

    static void applySystemSleepPolicy(bool preventSleep);
    static QString defaultSaveDir();

signals:
    void qualitySaveRequested(const QJsonObject &settings);
    void networkSaveRequested(const QJsonObject &settings);
    void policyChanged(bool autoAccept);
    void allowControlChanged(bool allowControl);
    void pairingPolicyChanged(const QString &refresh, const QString &mode, const QString &customCode);

protected:
    bool eventFilter(QObject *watched, QEvent *event) override;

private:
    void buildGeneralTab();
    void buildSecurityTab();
    void buildQualityTab();
    void buildNetworkTab();
    void saveQuality();
    void queueNetworkSettings(const QJsonObject &settings);
    void sendNetworkSettings();
    void selectTab(int index);
    void openCustomCodeDialog();
    void openLockPasswordDialog();
    void setLockOption(SwitchButton *control, const QString &key, bool checked);
    void refreshLockControls();

    QStackedWidget *m_tabs = nullptr;
    QList<QPushButton *> m_tabButtons;
    QList<QFrame *> m_tabIndicators;

    // 常规
    SwitchButton *m_autoStart = nullptr;
    SwitchButton *m_preventSleep = nullptr;
    SwitchButton *m_clipboardDetect = nullptr;
    QComboBox *m_closeAction = nullptr;
    QLabel *m_saveDirLabel = nullptr;

    // 安全
    SwitchButton *m_allowRemote = nullptr;
    SwitchButton *m_allowControl = nullptr;
    QComboBox *m_pairModeCombo = nullptr;
    QLabel *m_customCodeState = nullptr;
    SwitchButton *m_allowInsecureHttp = nullptr;
    SwitchButton *m_clientLock = nullptr;
    QWidget *m_lockDetails = nullptr;
    QPushButton *m_lockPwdBtn = nullptr;
    SwitchButton *m_lockOnAssist = nullptr;
    SwitchButton *m_lockOnMinimize = nullptr;
    QString m_refresh = QStringLiteral("after_session");
    QString m_mode = QStringLiteral("temporary");
    QString m_customCodeValue;

    // 画质 & 网络
    QLineEdit *m_server = nullptr;
    QPlainTextEdit *m_stun = nullptr;
    SwitchButton *m_preferPhysicalUdp = nullptr;
    QComboBox *m_resolution = nullptr;
    QComboBox *m_codec = nullptr;
    QComboBox *m_fps = nullptr;
    QComboBox *m_bitrate = nullptr;
    QLabel *m_qualityStatus = nullptr;
    QWidget *m_networkControls = nullptr;
    QTimer *m_networkSaveTimer = nullptr;
    QJsonObject m_savedNetworkSettings;
    QJsonObject m_queuedNetworkSettings;
    QJsonObject m_savingNetworkSettings;
    bool m_networkReady = false;
    bool m_serverEdited = false;
    bool m_stunEdited = false;
    QPlainTextEdit *m_log = nullptr;
};
