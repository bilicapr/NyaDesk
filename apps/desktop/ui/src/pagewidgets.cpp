#include "pagewidgets.h"

#include "appstyle.h"
#include "preferences.h"
#include "switchbutton.h"

#include <QComboBox>
#include <QFrame>
#include <QHBoxLayout>
#include <QLabel>
#include <QScrollArea>
#include <QSignalBlocker>
#include <QVBoxLayout>

namespace PageWidgets {
namespace {
QLabel *makePageTitle(const QString &text, QWidget *parent) {
    auto *label = new QLabel(text, parent);
    label->setObjectName(QStringLiteral("pageTitle"));
    return label;
}

QLabel *makeCardTitle(const QString &text, QWidget *parent) {
    auto *label = new QLabel(text, parent);
    label->setObjectName(QStringLiteral("cardTitle"));
    return label;
}

} // namespace

QFrame *makeCard(QWidget *parent) {
    auto *card = new QFrame(parent);
    card->setObjectName(QStringLiteral("card"));
    return card;
}

QLabel *makeHint(const QString &text, QWidget *parent) {
    auto *label = new QLabel(text, parent);
    label->setObjectName(QStringLiteral("hint"));
    label->setWordWrap(true);
    return label;
}

QLabel *makePageTitle(const char *source, QWidget *parent) {
    auto *label = makePageTitle(QString(), parent);
    I18n::bind(label, &QLabel::setText, source);
    return label;
}

QLabel *makeHint(const char *source, QWidget *parent) {
    auto *label = makeHint(QString(), parent);
    I18n::bind(label, &QLabel::setText, source);
    return label;
}

QLabel *makeCardTitle(const char *source, QWidget *parent) {
    auto *label = makeCardTitle(QString(), parent);
    I18n::bind(label, &QLabel::setText, source);
    return label;
}

QFrame *makeSeparator(QWidget *parent) {
    auto *line = new QFrame(parent);
    line->setObjectName(QStringLiteral("line"));
    line->setFrameShape(QFrame::NoFrame);
    return line;
}

QFrame *makeSettingsCard(QWidget *parent) {
    auto *card = new QFrame(parent);
    card->setObjectName(QStringLiteral("settingsCard"));
    return card;
}

QWidget *makeSettingsRow(QWidget *parent, const QString &iconName, const char *title,
                         const char *subtitle, QWidget *rightWidget, bool indentWithoutIcon) {
    auto *row = new QWidget(parent);
    auto *layout = new QHBoxLayout(row);
    layout->setContentsMargins(20, 15, 20, 15);
    layout->setSpacing(14);
    row->setMinimumHeight(subtitle ? 68 : 60);

    if (!iconName.isEmpty()) {
        auto *iconLbl = new QLabel(row);
        iconLbl->setFixedSize(22, 22);
        iconLbl->setAlignment(Qt::AlignCenter);
        iconLbl->setStyleSheet(QStringLiteral("background:transparent;"));
        AppStyle::bindPixmap(iconLbl, iconName, QColor(0x1f, 0x23, 0x29), 20);
        layout->addWidget(iconLbl, 0, Qt::AlignVCenter);
    } else if (indentWithoutIcon) {
        layout->addSpacing(36);
    }

    auto *textCol = new QVBoxLayout();
    textCol->setContentsMargins(0, 0, 0, 0);
    textCol->setSpacing(3);
    auto *titleLbl = I18n::make<QLabel>(title, row);
    titleLbl->setObjectName(QStringLiteral("settingsRowTitle"));
    titleLbl->setWordWrap(true);
    textCol->addWidget(titleLbl);
    if (subtitle) {
        auto *subLbl = I18n::make<QLabel>(subtitle, row);
        subLbl->setObjectName(QStringLiteral("settingsRowSub"));
        subLbl->setWordWrap(true);
        textCol->addWidget(subLbl);
    }
    layout->addLayout(textCol, 1);

    if (rightWidget)
        layout->addWidget(rightWidget, 0, Qt::AlignVCenter);

    return row;
}

void addTranslatedItem(QComboBox *box, const char *source, const QVariant &data) {
    const int index = box->count();
    box->addItem(QString(), data);
    I18n::update(box, [box, index, source] { box->setItemText(index, I18n::tr(source)); });
}

QWidget *makeSwitchControl(QWidget *parent, SwitchButton **outSwitch, bool initialState) {
    auto *box = new QWidget(parent);
    box->setStyleSheet(QStringLiteral("background:transparent;"));
    auto *layout = new QHBoxLayout(box);
    layout->setContentsMargins(0, 0, 0, 0);
    layout->setSpacing(10);

    auto *stateLbl = new QLabel(box);
    stateLbl->setObjectName(QStringLiteral("settingsState"));
    auto *sw = new SwitchButton(box);
    sw->setChecked(initialState);
    sw->setProperty("_stateLabel", QVariant::fromValue<QObject *>(stateLbl));
    I18n::update(stateLbl, [stateLbl, sw] {
        stateLbl->setText(sw->isChecked() ? I18n::tr("开") : I18n::tr("关"));
    });
    QObject::connect(sw, &QAbstractButton::toggled, stateLbl, [stateLbl](bool checked) {
        stateLbl->setText(checked ? I18n::tr("开") : I18n::tr("关"));
    });
    layout->addWidget(stateLbl);
    layout->addWidget(sw);

    if (outSwitch)
        *outSwitch = sw;
    return box;
}

void setSwitchCheckedSilent(SwitchButton *sw, bool checked) {
    if (!sw)
        return;
    {
        const QSignalBlocker block(sw);
        sw->setChecked(checked);
    }
    if (auto *lbl = qobject_cast<QLabel *>(sw->property("_stateLabel").value<QObject *>()))
        lbl->setText(checked ? I18n::tr("开") : I18n::tr("关"));
}

QScrollArea *makeTabScroll(QWidget *parent, QVBoxLayout **outLayout) {
    auto *scroll = new QScrollArea(parent);
    scroll->setObjectName(QStringLiteral("settingsScroll"));
    scroll->setWidgetResizable(true);
    scroll->setFrameShape(QFrame::NoFrame);
    scroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);

    auto *host = new QWidget(scroll);
    auto *layout = new QVBoxLayout(host);
    layout->setContentsMargins(0, 8, 4, 16);
    layout->setSpacing(10);
    scroll->setWidget(host);
    if (outLayout)
        *outLayout = layout;
    return scroll;
}

} // namespace PageWidgets
