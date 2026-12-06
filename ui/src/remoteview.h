#pragma once

#include <QImage>
#include <QJsonObject>
#include <QWidget>

struct NyadeskDecoder;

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

    NyadeskDecoder *m_decoder = nullptr;
    QImage m_image;
    qint64 m_sessionId = 0;
    bool m_controlEnabled = true;
    QSize m_sourceSize;
};
