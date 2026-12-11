#pragma once

#include <QList>
#include <QRect>
#include <QWidget>

class QToolButton;
class QVBoxLayout;

// scrcpy-style floating navigation rail overlaid on the remote Android video.
// It only occupies the rail's own rectangle, so the rest of the picture keeps
// receiving mouse input.
class AndroidNavRail : public QWidget {
    Q_OBJECT

public:
    explicit AndroidNavRail(QWidget *parent = nullptr);

    void setControlEnabled(bool enabled);
    void setFullscreen(bool fullscreen);
    void setExpanded(bool expanded);
    bool expanded() const { return m_expanded; }

    // Vertical center of the video rectangle, flush against its right edge.
    void placeIn(const QRect &videoRect);

signals:
    void navKeysRequested(const QList<quint16> &codes);
    void fullscreenRequested();

private:
    QToolButton *addButton(const QString &iconName, const char *tooltip,
                           const QList<quint16> &codes);
    void updateCollapseButton();
    void updateFullscreenButton();
    void applyExpandedState();

    QVBoxLayout *m_layout = nullptr;
    QToolButton *m_collapseButton = nullptr;
    QToolButton *m_fullscreenButton = nullptr;
    QList<QToolButton *> m_navButtons;
    QRect m_videoRect;
    bool m_controlEnabled = true;
    bool m_fullscreen = false;
    bool m_expanded = true;
};
