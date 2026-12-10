#include "framelessdialog.h"

#include "framelesswindow.h"
#include "preferences.h"

#include <QApplication>
#include <QDialogButtonBox>
#include <QFileDialog>
#include <QLabel>
#include <QMessageBox>
#include <QPushButton>
#include <QUrl>
#include <QVBoxLayout>

namespace {
constexpr Qt::WindowFlags kDialogFlags = Qt::Dialog | Qt::FramelessWindowHint |
                                         Qt::WindowSystemMenuHint | Qt::WindowCloseButtonHint;

// QFileDialog still uses static QMessageBox helpers for errors and file
// operations. Dress only boxes owned by this picker, before they are shown.
class PickerMessageChrome final : public QObject {
public:
    explicit PickerMessageChrome(const QFileDialog *picker) : m_picker(picker) {
        qApp->installEventFilter(this);
    }

protected:
    bool eventFilter(QObject *watched, QEvent *event) override {
        if (event->type() != QEvent::Polish)
            return false;
        auto *box = qobject_cast<QMessageBox *>(watched);
        if (!box || box->parentWidget() != m_picker || box->isVisible() ||
            !box->layout() || box->property("nyadeskDialog").toBool()) {
            return false;
        }
        // Mark before touching the flags/layout so nested polish is harmless.
        box->setProperty("nyadeskDialog", true);
#if QT_VERSION >= QT_VERSION_CHECK(6, 6, 0)
        box->setOption(QMessageBox::Option::DontUseNativeDialog);
#endif
        box->setWindowFlag(Qt::FramelessWindowHint);
        box->layout()->setMenuBar(new FramelessTitleBar(box, FramelessTitleBar::Mode::CompactDialog));
        return false;
    }

private:
    const QFileDialog *m_picker;
};

// Keep QFileDialog's navigation, selection, and default button behavior.
// A layout menubar is a full-width row above its grid, even with body margins.
class FramelessFileDialog final : public QFileDialog {
public:
    FramelessFileDialog(QWidget *parent, const char *title, AcceptMode mode)
        : QFileDialog(parent, kDialogFlags) {
        setOption(DontUseNativeDialog);
        setAcceptMode(mode);
        setProperty("nyadeskDialog", true);
        I18n::bind(this, &QWidget::setWindowTitle, title);
        layout()->setMenuBar(new FramelessTitleBar(this, FramelessTitleBar::Mode::ResizableDialog));
        resize(700, 460);
    }

    QString pick() {
        PickerMessageChrome messages(this);
        return exec() == QDialog::Accepted ? selectedFiles().value(0) : QString();
    }
};
} // namespace

FramelessDialog::FramelessDialog(QWidget *parent, Frame frame)
    : QDialog(parent, kDialogFlags), m_bodyLayout(new QVBoxLayout(this)) {
    setProperty("nyadeskDialog", true);
    const auto mode = frame == Frame::Compact ? FramelessTitleBar::Mode::CompactDialog
                                              : FramelessTitleBar::Mode::ResizableDialog;
    m_bodyLayout->setMenuBar(new FramelessTitleBar(this, mode));
}

bool FramelessDialog::confirm(QWidget *parent, const char *title,
                             const std::function<QString()> &message, bool defaultYes) {
    FramelessDialog dialog(parent);
    I18n::bind(&dialog, &QWidget::setWindowTitle, title);
    dialog.setMinimumWidth(380);
    auto *layout = dialog.bodyLayout();
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(16);

    auto *label = new QLabel(&dialog);
    label->setTextFormat(Qt::PlainText);
    label->setWordWrap(true);
    I18n::update(label, [label, message] { label->setText(message()); });
    layout->addWidget(label);

    auto *buttons = new QDialogButtonBox(QDialogButtonBox::Yes | QDialogButtonBox::No, &dialog);
    auto *yes = buttons->button(QDialogButtonBox::Yes);
    auto *no = buttons->button(QDialogButtonBox::No);
    auto *defaultButton = defaultYes ? yes : no;
    defaultButton->setObjectName(QStringLiteral("primary"));
    (defaultYes ? no : yes)->setObjectName(QStringLiteral("outlineBtn"));
    defaultButton->setDefault(true);
    defaultButton->setFocus();
    connect(buttons, &QDialogButtonBox::accepted, &dialog, &QDialog::accept);
    connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);
    layout->addWidget(buttons);
    return dialog.exec() == QDialog::Accepted;
}

QString FramelessDialog::chooseDirectory(QWidget *parent, const char *title, const QString &directory) {
    FramelessFileDialog dialog(parent, title, QFileDialog::AcceptOpen);
    dialog.setOption(QFileDialog::ShowDirsOnly);
    dialog.setFileMode(QFileDialog::Directory);
    if (!directory.isEmpty())
        dialog.setDirectory(directory);
    return dialog.pick();
}

QString FramelessDialog::chooseSaveFile(QWidget *parent, const char *title, const QString &path,
                                        const QString &filter) {
    FramelessFileDialog dialog(parent, title, QFileDialog::AcceptSave);
    dialog.setFileMode(QFileDialog::AnyFile);
    dialog.setNameFilter(filter);
    if (!path.isEmpty())
        dialog.selectUrl(QUrl::fromLocalFile(path));
    return dialog.pick();
}
