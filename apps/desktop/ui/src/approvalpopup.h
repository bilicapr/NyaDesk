#pragma once

#include <QString>
#include <QWidget>

class QCloseEvent;
class QLabel;
class QShowEvent;
class QTimer;

// Non-modal, always-on-top bottom-right notification card for incoming remote
// assistance requests that require explicit user approval.
class ApprovalPopup : public QWidget {
    Q_OBJECT

public:
    struct Request {
        QString sessionId;
        QString fromDeviceId;
        QString fromName;
        QString fromPlatform;
        QString fromPublicIp;
        bool allowControl = true;
        bool hasPairingCode = false;
        int timeoutSeconds = 45;
    };

    explicit ApprovalPopup(const Request &req, QWidget *parent = nullptr);

    QString sessionId() const { return m_sessionId; }

    // Positions the popup at the bottom-right corner of the primary screen's
    // available geometry with an 18px margin from right & bottom edges.
    void positionBottomRight(int stackOffset = 0);

    // Closes the popup without emitting accepted/rejected (used when the remote
    // session already failed or closed).
    void dismissSilently();

signals:
    void accepted(const QString &sessionId, bool view, bool control);
    void rejected(const QString &sessionId, const QString &reason);

protected:
    void showEvent(QShowEvent *event) override;
    void closeEvent(QCloseEvent *event) override;

private slots:
    void onTick();

private:
    void updateCountdownBadge();
    void decideAccept(bool control);
    void decideReject(const QString &reason);

    QString m_sessionId;
    bool m_allowControl = true;
    int m_remainingSec = 45;
    int m_stackOffset = 0;
    bool m_decided = false;
    bool m_shownOnce = false;

    QLabel *m_countdownLabel = nullptr;
    QTimer *m_timer = nullptr;
};
