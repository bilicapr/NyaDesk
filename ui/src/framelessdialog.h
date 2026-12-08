#pragma once

#include <QDialog>

#include <functional>

class QVBoxLayout;

// A Qt dialog with NyaDesk chrome. QDialog still owns modality, focus,
// default buttons, and accept/reject (including Escape and Alt+F4).
class FramelessDialog : public QDialog {
public:
    enum class Frame { Compact, Resizable };

    explicit FramelessDialog(QWidget *parent = nullptr, Frame frame = Frame::Compact);
    QVBoxLayout *bodyLayout() const { return m_bodyLayout; }

    // Title sources use the existing NyaDesk translation context.
    static bool confirm(QWidget *parent, const char *title,
                        const std::function<QString()> &message, bool defaultYes = false);
    static QString chooseDirectory(QWidget *parent, const char *title, const QString &directory);
    static QString chooseSaveFile(QWidget *parent, const char *title, const QString &path,
                                  const QString &filter);

private:
    QVBoxLayout *m_bodyLayout = nullptr;
};
