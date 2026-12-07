#pragma once

#include <QString>
#include <QStringList>
#include <QWidget>

class QCheckBox;
class QComboBox;
class QHBoxLayout;
class QLabel;
class QLineEdit;
class QMenu;
class QActionGroup;
class QPushButton;
class QPlainTextEdit;
class QTimer;
class SwitchButton;

// 「远程协助」页：本设备卡片（策略开关、设备 ID、配对码）+ 伙伴连接卡片。
class AssistPage : public QWidget {
    Q_OBJECT

public:
    explicit AssistPage(QWidget *parent = nullptr);
    void setDeviceId(const QString &deviceId, const QString &name);
    void setPolicy(bool autoAccept, bool allowControl);
    void setPairingPolicy(const QString &refresh, const QString &mode, const QString &customCode);
    void setPairingCode(const QString &code);
    void setBusy(bool busy, const QString &status = {});
    void setConnectingStatus(const QString &status, bool isError = false);

signals:
    void connectRequested(const QString &input, const QString &password);
    void cancelRequested();
    void pairingRequested();
    void policyChanged(bool autoAccept, bool allowControl);
    void pairingPolicyChanged(const QString &refresh, const QString &mode, const QString &customCode);

private:
    void submit();
    void addRecent(const QString &id);
    void rebuildRecents();
    void flashCopied(QPushButton *button, QTimer *timer, const QString &originalText);
    void updatePairDisplay();
    void updatePairHint();
    void emitPairingPolicy();

    QLabel *m_deviceId = nullptr;
    QLabel *m_pairCode = nullptr;
    QLabel *m_pairHint = nullptr;
    QLineEdit *m_input = nullptr;
    QLineEdit *m_password = nullptr;
    QPushButton *m_connectButton = nullptr;
    QLabel *m_connectStatus = nullptr;
    QPushButton *m_pairButton = nullptr;
    QPushButton *m_copyShareButton = nullptr;
    QPushButton *m_pairToggleButton = nullptr;
    QPushButton *m_pairMenuButton = nullptr;
    QComboBox *m_pairMode = nullptr;
    QLineEdit *m_customCode = nullptr;
    QMenu *m_refreshMenu = nullptr;
    QActionGroup *m_refreshGroup = nullptr;
    QTimer *m_copyIdTimer = nullptr;
    bool m_pairVisible = false;
    SwitchButton *m_autoAccept = nullptr;
    SwitchButton *m_allowControl = nullptr;
    QHBoxLayout *m_recentLayout = nullptr;
    QString m_deviceIdRaw;
    QString m_pairCodeRaw;
    QString m_refresh = QStringLiteral("after_session");
    QString m_mode = QStringLiteral("temporary");
    QString m_customCodeValue;
    bool m_busy = false;
};

// 「本机」页：设备信息概览。
class DevicePage : public QWidget {
    Q_OBJECT

public:
    explicit DevicePage(QWidget *parent = nullptr);
    void setInfo(const QString &name, const QString &deviceId, const QString &platform,
                 bool serverConnected, bool autoAccept, bool allowControl);
    void setSignaling(bool online, const QString &error);

private:
    QLabel *m_name = nullptr;
    QLabel *m_id = nullptr;
    QLabel *m_platform = nullptr;
    QLabel *m_status = nullptr;
    QLabel *m_policy = nullptr;
};

// 「设置」页：信令/STUN + 画质（帧率、码率）+ 诊断日志。
class SettingsPage : public QWidget {
    Q_OBJECT

public:
    explicit SettingsPage(QWidget *parent = nullptr);
    void setSettings(const QString &serverUrl, const QStringList &stun, int fps,
                     int bitrateKbps, const QString &resolution, const QString &codec,
                     bool allowInsecureHttp);
    void appendLog(const QString &text);
    void setSaveResult(bool ok, const QString &message);
    void setServiceStatus(const QString &text);

signals:
    void saveRequested(const QString &serverUrl, const QStringList &stun, int fps,
                       int bitrateKbps, const QString &resolution, const QString &codec,
                       bool allowInsecureHttp);

private:
    void save();

    QLineEdit *m_server = nullptr;
    QPlainTextEdit *m_stun = nullptr;
    QComboBox *m_resolution = nullptr;
    QComboBox *m_codec = nullptr;
    QCheckBox *m_allowInsecureHttp = nullptr;
    QComboBox *m_fps = nullptr;
    QComboBox *m_bitrate = nullptr;
    QLabel *m_status = nullptr;
    QLabel *m_service = nullptr;
    QPlainTextEdit *m_log = nullptr;
};
