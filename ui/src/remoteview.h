#pragma once

#include <QElapsedTimer>
#include <QImage>
#include <QJsonObject>
#include <QTimer>
#include <QWidget>

struct NyadeskDecoder;
class QPainter;

// RemoteView decodes H.264 access units delivered by the daemon (IPC type 2)
// and paints them with letterboxing. It converts local mouse/keyboard events
// into protocol input events for the remote host.
class RemoteView : public QWidget {
    Q_OBJECT

public:
    explicit RemoteView(QWidget *parent = nullptr);
    ~RemoteView() override;

    void setSessionId(qint64 id);
    void setControlEnabled(bool enabled);
    void clear();
    void setStatistics(double rttMs, bool showOverlay);
    void setOverlayVisible(bool visible);

public slots:
    // payload = 30-byte frame header + Annex-B access unit.
    void handleVideoFrame(const QByteArray &payload);

signals:
    void inputEvent(const QJsonObject &event);
    void escapePressed();

protected:
    void paintEvent(QPaintEvent *event) override;
    void mouseMoveEvent(QMouseEvent *event) override;
    void mousePressEvent(QMouseEvent *event) override;
    void mouseReleaseEvent(QMouseEvent *event) override;
    void wheelEvent(QWheelEvent *event) override;
    void keyPressEvent(QKeyEvent *event) override;
    void keyReleaseEvent(QKeyEvent *event) override;

private:
    QRect imageRect() const;
    bool sendMouseMove(const QPointF &pos);
    void sendButton(QMouseEvent *event, bool down);

    void paintStatistics(QPainter &painter);

    NyadeskDecoder *m_decoder = nullptr;
    QImage m_image;
    qint64 m_sessionId = 0;
    bool m_controlEnabled = true;
    QSize m_sourceSize;

    // Live statistics for the overlay: frames/bytes accumulate until the
    // one-second timer folds them into fps/kbps.
    QTimer m_statsTimer;
    QElapsedTimer m_sessionClock;
    quint64 m_frames = 0;
    quint64 m_bytes = 0;
    double m_fps = 0.0;
    double m_kbps = 0.0;
    double m_rttMs = -1.0;
    bool m_overlayVisible = true;
};
