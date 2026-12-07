#pragma once

#include <QString>
#include <QStringList>
#include <QWidget>

class QCheckBox;
class QComboBox;
class QGridLayout;
class QHBoxLayout;
class QLabel;
class QLineEdit;
class QMenu;
class QActionGroup;
class QPushButton;
class QPlainTextEdit;
class QScrollArea;
class QTimer;
class QVBoxLayout;
class SwitchButton;

// 「远程协助」页：本设备卡片（策略开关、设备 ID、配对码）+ 伙伴连接卡片。
class AssistPage : public QWidget {
    Q_OBJECT

public:
    explicit AssistPage(QWidget *parent = nullptr);
    void setDeviceId(const QString &deviceId, const QString &name);
    void setPolicy(bool autoAccept);
    void setPairingPolicy(const QString &refresh, const QString &mode, const QString &customCode);
    void setPairingCode(const QString &code);
    void setBusy(bool busy, const QString &status = {});
    void setConnectingStatus(const QString &status, bool isError = false);
    void refreshRecents();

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
    QPushButton *m_connectButton = nullptr;
    QLabel *m_connectStatus = nullptr;
    QPushButton *m_copyShareButton = nullptr;
    QPushButton *m_pairToggleButton = nullptr;
    QPushButton *m_pairMenuButton = nullptr;
    QPushButton *m_pairModeButton = nullptr;
    QMenu *m_pairModeMenu = nullptr;
    QActionGroup *m_pairModeGroup = nullptr;
    QLineEdit *m_customCode = nullptr;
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
