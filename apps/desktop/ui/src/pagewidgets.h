#pragma once

#include <QString>
#include <QVariant>

class QComboBox;
class QFrame;
class QLabel;
class QScrollArea;
class QVBoxLayout;
class QWidget;
class SwitchButton;

namespace PageWidgets {
QFrame *makeCard(QWidget *parent);
QLabel *makePageTitle(const char *source, QWidget *parent);
QLabel *makeHint(const QString &text, QWidget *parent);
QLabel *makeHint(const char *source, QWidget *parent);
QLabel *makeCardTitle(const char *source, QWidget *parent);
QFrame *makeSeparator(QWidget *parent);
QFrame *makeSettingsCard(QWidget *parent);
QWidget *makeSettingsRow(QWidget *parent, const QString &iconName, const char *title,
                         const char *subtitle, QWidget *rightWidget, bool indentWithoutIcon = false);
void addTranslatedItem(QComboBox *box, const char *source, const QVariant &data = {});
QWidget *makeSwitchControl(QWidget *parent, SwitchButton **outSwitch, bool initialState);
void setSwitchCheckedSilent(SwitchButton *sw, bool checked);
QScrollArea *makeTabScroll(QWidget *parent, QVBoxLayout **outLayout);
} // namespace PageWidgets
