#include "appstyle.h"

#include <QAbstractButton>
#include <QAction>
#include <QApplication>
#include <QColor>
#include <QLabel>
#include <QPalette>
#include <QStyle>
#include <QVariant>

#include "icons.h"
#include "preferences.h"

namespace {
bool g_dark = false;

QString styleSheet(bool dark) {
    QString sheet = QStringLiteral(R"(
* {
    font-family: "HarmonyOS Sans SC", "HarmonyOS Sans SC Medium", "Microsoft YaHei UI", "Segoe UI", sans-serif;
    font-size: 13px;
    color: #1f2329;
}
QMainWindow, QDialog, QWidget#contentRoot {
    background: #ffffff;
}
QWidget#sidebar {
    background: #fafafa;
    border-right: 1px solid #ebeef2;
}
QLabel#appTitle {
    font-size: 18px;
    font-weight: 700;
    color: #3370ff;
    padding-left: 6px;
}
QLabel#pageTitle {
    font-size: 22px;
    font-weight: 700;
    color: #111418;
}
QLabel#cardTitle {
    font-size: 15px;
    font-weight: 700;
    color: #111418;
}
QLabel#sectionLabel {
    font-size: 13px;
    font-weight: 400;
    color: #1f2329;
}
QLabel#hint, QLabel#hintSmall {
    color: #7b818c;
    font-size: 12px;
}
QLabel#value {
    color: #3c4048;
}
QLabel#statusGood { color: #1a9c5b; font-size: 12px; }
QLabel#statusBad { color: #d64545; font-size: 12px; }
QLabel#signalingBadge[signalState="online"] { color: #1a9c5b; font-size: 12px; background: transparent; }
QLabel#signalingBadge[signalState="pending"] { color: #9a5b08; font-size: 12px; background: transparent; }
QLabel#signalingBadge[signalState="offline"] { color: #d64545; font-size: 12px; background: transparent; }
QLabel#connectStatus { color: #2b6cf7; font-size: 12px; margin-top: 8px; }
QLabel#connectStatus[error="true"], QLabel#hint[saved="false"] { color: #d64545; font-size: 12px; margin-top: 8px; }
QLabel#hint[saved="true"] { color: #1a9c5b; }
QLabel#errorLabel { color: #d64545; font-size: 12px; }
QLabel#favoriteEmpty { color: #4e5969; font-size: 14px; }
QPushButton#outlineBtn[copied="true"] { color: #1a9c5b; border-color: #1a9c5b; }
QFrame#card {
    background: #ffffff;
    border: 1px solid #e6e8ec;
    border-radius: 10px;
}
QFrame#line {
    background: #ebeef2;
    max-height: 1px;
    min-height: 1px;
    border: none;
}
QWidget#titleBar {
    background: #ffffff;
    border-bottom: 1px solid #ebeef2;
}
QLabel#titleText {
    font-size: 13px;
    color: #3c4048;
}
QPushButton#titleButton {
    background: transparent;
    border: none;
    border-radius: 0;
    padding: 0;
    font-size: 15px;
    color: #3c4048;
}
QPushButton#titleButton:hover {
    background: #f2f4f7;
}
QPushButton#titleButtonClose {
    background: transparent;
    border: none;
    border-radius: 0;
    padding: 0;
    font-size: 14px;
    color: #3c4048;
}
QPushButton#titleButtonClose:hover {
    background: #e81123;
    color: @button-ink@;
}
QPushButton#titleGhost {
    background: transparent;
    border: none;
    border-radius: 8px;
    padding: 0 10px;
    color: #3c4048;
    font-size: 12px;
}
QPushButton#titleGhost:hover {
    background: #f2f4f7;
}
QPushButton#titleGhost:checked {
    background: #e8f0ff;
    color: #2b6cf7;
}
QWidget#titleBar[remote="true"] {
    background: #eef1f5;
    border-bottom: 1px solid #dfe3ea;
}
QLabel#remotePerfPill {
    background: #e4e8f0;
    color: #4e5969;
    border-radius: 10px;
    padding: 2px 8px;
    font-size: 11px;
    font-weight: 500;
}
QLabel#remoteDuration { color: #6e7781; font-size: 12px; background: transparent; }
QLabel#remoteDeviceName {
    background: transparent;
    color: #3c4048;
    padding: 0 5px 0 2px;
    font-size: 12px;
    font-weight: 600;
}
QTabBar#remoteScreenTabs::tab {
    min-height: 26px;
    max-width: 185px;
    padding: 1px 10px;
    margin-right: 3px;
    color: #3c4048;
    background: transparent;
    border: 1px solid transparent;
    border-radius: 7px;
    font-size: 12px;
}
QTabBar#remoteScreenTabs::tab:!selected:hover {
    background: #e3e8ee;
}
QTabBar#remoteScreenTabs::tab:selected {
    background: #ffffff;
    color: #182033;
    border-color: #d8e1f0;
}
QTabBar#remoteScreenTabs::tab:selected:focus {
    border-color: #2b6cf7;
}
QTabBar#remoteScreenTabs::tab:disabled {
    color: #687684;
}
QPushButton#titleIconBtn {
    background: transparent;
    border: none;
    border-radius: 8px;
    padding: 0;
    color: #4e5969;
    font-size: 14px;
}
QPushButton#titleIconBtn:hover {
    background: #e6e9ef;
}
QPushButton#controlCenterBtn {
    background: #eef1f6;
    border: 1px solid #dfe3ea;
    border-radius: 14px;
    padding: 0 12px;
    color: #1f2329;
    font-size: 12px;
    font-weight: 500;
}
QPushButton#controlCenterBtn:hover {
    background: #e3e8f0;
}
QPushButton#controlCenterBtn:checked {
    background: #d9e4fb;
    border-color: #a9c2f7;
    color: #1e5ce0;
}
QFrame#floatingPill {
    background: rgba(20, 24, 32, 215);
    border: 1px solid rgba(255, 255, 255, 0.14);
    border-radius: 17px;
}
QToolBar {
    background: #ffffff;
    border: none;
    border-bottom: 1px solid #ebeef2;
    padding: 4px;
    spacing: 6px;
}
QListWidget#nav {
    background: transparent;
    border: none;
    outline: none;
}
QListWidget#nav::item {
    height: 36px;
    border-radius: 10px;
    margin: 2px 10px;
    padding-left: 12px;
    color: #3c4048;
}
QListWidget#nav::item:hover { background: #f2f4f7; }
QListWidget#nav::item:selected {
    background: #e8f0ff;
    color: #2b6cf7;
}
QListWidget#nav::item:disabled {
    color: #9aa0a8;
    font-size: 12px;
    background: transparent;
}
QPushButton#navButton {
    text-align: left;
    padding-left: 12px;
    background: transparent;
    border-radius: 10px;
    margin-left: 10px;
    margin-right: 10px;
}
QPushButton#navButton:hover { background: #f2f4f7; }
QPushButton#navButton:checked { background: #e8f0ff; color: #2b6cf7; }
QLineEdit, QPlainTextEdit {
    background: #ffffff;
    border: 1px solid #d5d8de;
    border-radius: 8px;
    padding: 7px 10px;
    color: #1f2329;
}
QLineEdit:focus, QPlainTextEdit:focus { border-color: #3370ff; }
QLineEdit#partnerInput {
    background: #ffffff;
    border: 1px solid #d5d8de;
    border-radius: 8px;
    padding: 0 11px;
    font-size: 13px;
    color: #1f2329;
}
QLineEdit#partnerInput:focus { border-color: #3370ff; }
QLineEdit#customCodeInput {
    background: #ffffff;
    border: 1px solid #d5d8de;
    border-radius: 6px;
    padding: 2px 8px;
    font-size: 12px;
    color: #1f2329;
}
QLineEdit#customCodeInput:focus { border-color: #3370ff; }
QPushButton {
    border: none;
    border-radius: 8px;
    padding: 8px 16px;
    background: #f2f4f7;
}
QPushButton:hover { background: #e9edf3; }
QPushButton#primary {
    background: #3370ff;
    color: @button-ink@;
    font-weight: 500;
}
QPushButton#primary:hover { background: #245bdb; }
QPushButton#primary:disabled { background: #c5c7cc; color: @button-ink@; }
QPushButton#connectBtn {
    background: #3370ff;
    color: @button-ink@;
    font-size: 13px;
    font-weight: 400;
    border-radius: 8px;
    padding: 0 16px;
}
QPushButton#connectBtn:hover { background: #245bdb; }
QPushButton#connectBtn:disabled { background: #c5c7cc; color: @button-ink@; }
QPushButton#danger {
    background: #e53935;
    color: @button-ink@;
    font-size: 13px;
    font-weight: 400;
    border-radius: 8px;
    padding: 0 16px;
}
QPushButton#danger:hover { background: #cc2e2a; }
QPushButton#danger:pressed { background: #b32420; }
QPushButton#ghost {
    background: transparent;
    border: 1px solid #dcdfe6;
}
QPushButton#ghost:hover { border-color: #3370ff; color: #3370ff; }
QPushButton#outlineBtn {
    background: #ffffff;
    border: 1px solid #d5d8de;
    border-radius: 8px;
    padding: 0 16px;
    font-size: 13px;
    font-weight: 400;
    color: #1f2329;
}
QPushButton#outlineBtn:hover {
    border-color: #3370ff;
    color: #3370ff;
    background: #f8faff;
}
QPushButton#inlineDropdown {
    background: transparent;
    border: none;
    border-radius: 6px;
    padding: 0 2px;
    font-size: 12px;
    color: #6b7280;
}
QPushButton#inlineDropdown:hover {
    color: #1f2329;
    background: #f2f4f7;
}
QPushButton#iconFlat {
    background: transparent;
    border: none;
    border-radius: 8px;
    padding: 0;
}
QPushButton#iconFlat:hover {
    background: #f2f4f7;
}
QPushButton#textActionBtn {
    background: transparent;
    border: none;
    border-radius: 6px;
    padding: 2px 6px;
    font-size: 12px;
    color: #4e5969;
}
QPushButton#textActionBtn:hover {
    color: #d64545;
    background: #f8f9fb;
}
QPushButton#chip {
    background: #f5f7fa;
    border: 1px solid #e2e6ea;
    border-radius: 13px;
    padding: 4px 12px;
    font-size: 12px;
    color: #3c4048;
}
QPushButton#chip:hover { border-color: #2b6cf7; color: #2b6cf7; }
/* Popup surfaces are drawn by the platform style, so the global text colour
   above lands on a dark Windows menu background and the items become
   unreadable. Paint both the menu and the combo popup explicitly. */
QMenu#controlCenterMenu::item { min-width: 170px; }
QToolTip { background: #ffffff; color: #1f2329; border: 1px solid #d5d8de; }
QSlider#controlVolumeSlider::groove:horizontal {
    height: 5px; background: #e4e7ed; border-radius: 2px;
}
QSlider#controlVolumeSlider::sub-page:horizontal { background: #3370ff; border-radius: 2px; }
QSlider#controlVolumeSlider::handle:horizontal {
    width: 14px; background: #3370ff; border-radius: 7px; margin: -5px 0;
}
QWidget#controlMenuRow:hover { background: #eef2f7; border-radius: 8px; }
QLabel#controlMenuTitle { background: transparent; color: #1f2329; font-size: 13px; }
QLabel#controlMenuTitle[active="true"] { font-weight: 600; }
QLabel#controlMenuTitle[danger="true"] { color: #d64545; }
QLabel#controlMenuHint { background: transparent; color: #687684; font-size: 11px; }
QLabel#controlMenuHeading { background: transparent; color: #687684; font-size: 12px; font-weight: 600; }
QPushButton#controlMuteButton { background: transparent; border: none; }
QPushButton#controlMuteButton:hover { background: #eef2f7; }
QMenu {
    background: #ffffff;
    border: 1px solid #e4e7ed;
    border-radius: 10px;
    padding: 6px;
}
QMenu::item {
    padding: 7px 28px 7px 12px;
    border-radius: 8px;
    background: transparent;
    color: #1f2329;
}
QMenu::item:selected {
    background: #e8f0ff;
    color: #2b6cf7;
}
QMenu::item:disabled {
    color: #9aa0a8;
}
QMenu::separator {
    height: 1px;
    background: #eef0f4;
    margin: 5px 8px;
}
QComboBox {
    background: #ffffff;
    border: 1px solid #d5d8de;
    border-radius: 8px;
    padding: 4px 24px 4px 10px;
    min-height: 22px;
    color: #1f2329;
}
QComboBox:hover { border-color: #3370ff; }
QComboBox::drop-down {
    subcontrol-origin: padding;
    subcontrol-position: top right;
    border: none;
    width: 22px;
}
QComboBox::down-arrow {
    image: url(:/chevron-down.svg);
    width: 12px;
    height: 12px;
    margin-right: 4px;
}
QComboBox QAbstractItemView {
    background: #ffffff;
    border: 1px solid #e4e7ed;
    border-radius: 10px;
    padding: 4px;
    outline: 0;
    color: #1f2329;
    selection-background-color: #e8f0ff;
    selection-color: #2b6cf7;
}
QFrame#recentChip {
    background: #ffffff;
    border: 1px solid #e5e7eb;
    border-radius: 8px;
    min-height: 32px;
    max-height: 32px;
}
QFrame#recentChip:hover {
    border-color: #c9cfd8;
}
QPushButton#recentStar, QPushButton#recentId, QPushButton#recentRemove {
    background: transparent;
    border: none;
    padding: 0;
    color: #1f2329;
    font-size: 13px;
}
QPushButton#recentId {
    text-align: left;
    padding: 0;
}
QPushButton#recentId:hover { color: #3370ff; }
QPushButton#recentRemove:hover { background: #f2f4f7; border-radius: 5px; }
QScrollArea#favScroll {
    background: transparent;
    border: none;
}
QScrollArea#favScroll > QWidget > QWidget {
    background: transparent;
}
QFrame#favCard {
    background: #ffffff;
    border: 1px solid #e6e8ec;
    border-radius: 10px;
}
QFrame#favCard:hover {
    border-color: #d0d5dd;
}
QLabel#favBadge {
    background: #2e7dff;
    border-radius: 10px;
}
QLabel#favName {
    font-size: 14px;
    font-weight: 400;
    color: #1f2329;
    background: transparent;
}
QDialog[nyadeskDialog="true"] QLabel#hint { color: #687684; }
QDialog[nyadeskDialog="true"] QPushButton:focus {
    border: 1px solid #2b6cf7;
}
QDialog[nyadeskDialog="true"] QPushButton#primary:focus {
    border: 1px solid #182033;
}
QScrollArea#settingsScroll {
    background: transparent;
    border: none;
}
QScrollArea#settingsScroll > QWidget > QWidget {
    background: transparent;
}
QPushButton#settingsTab {
    background: transparent;
    border: none;
    border-radius: 0;
    padding: 4px 0 6px 0;
    font-size: 14px;
    font-weight: 400;
    color: #6b7280;
}
QPushButton#settingsTab:hover {
    color: #111418;
}
QPushButton#settingsTab:checked {
    color: #111418;
    font-weight: 600;
}
QFrame#settingsTabBar {
    background: transparent;
}
QFrame#settingsCard {
    background: #ffffff;
    border: 1px solid #e6e8ec;
    border-radius: 10px;
}
QLabel#settingsRowTitle {
    font-size: 14px;
    font-weight: 400;
    color: #111418;
    background: transparent;
}
QLabel#settingsRowSub {
    font-size: 12px;
    color: #8c939e;
    background: transparent;
}
QLabel#settingsState {
    font-size: 13px;
    color: #1f2329;
    background: transparent;
}
QScrollBar:vertical {
    background: transparent;
    width: 6px;
    margin: 2px 0;
}
QScrollBar::handle:vertical {
    background: #d5d9df;
    border-radius: 3px;
    min-height: 28px;
}
QScrollBar::handle:vertical:hover {
    background: #9aa0a8;
}
QScrollBar::add-line:vertical, QScrollBar::sub-line:vertical,
QScrollBar::add-page:vertical, QScrollBar::sub-page:vertical {
    background: transparent;
    height: 0;
    border: none;
}

QFrame#approvalCard {
    background: #ffffff;
    border: 1px solid #dce1e8;
    border-radius: 14px;
    font-family: "HarmonyOS Sans SC", "HarmonyOS Sans SC Medium", "Microsoft YaHei UI", "Segoe UI", sans-serif;
}
QFrame#approvalInfoBox {
    background: #f7f8fa;
    border: 1px solid #eceff4;
    border-radius: 10px;
}
QLabel#approvalTitle {
    color: #1f2329;
    font-size: 15px;
    font-weight: 700;
    background: transparent;
}
QLabel#approvalKey {
    color: #6b7280;
    font-size: 12px;
    background: transparent;
}
QLabel#approvalVal {
    color: #1f2329;
    font-size: 13px;
    font-weight: 600;
    background: transparent;
}
QLabel#approvalMuted {
    color: #8a919c;
    font-size: 12px;
    background: transparent;
}
QPushButton#approvalAccept {
    background: #137849;
    color: @button-ink@;
    border: none;
    border-radius: 8px;
    padding: 8px 12px;
    font-size: 13px;
    font-weight: 600;
}
QPushButton#approvalAccept:hover { background: #15844c; }
QPushButton#approvalAccept:pressed { background: #116d3e; }
QPushButton#approvalViewOnly {
    background: #f2f4f7;
    color: #1f2329;
    border: 1px solid #dcdfe6;
    border-radius: 8px;
    padding: 8px 12px;
    font-size: 13px;
    font-weight: 500;
}
QPushButton#approvalViewOnly:hover { background: #e6ebf2; border-color: #c8cfd9; }
QPushButton#approvalViewOnly:pressed { background: #dce2ec; }
QPushButton#approvalReject {
    background: #e53935;
    color: @button-ink@;
    border: none;
    border-radius: 8px;
    padding: 8px 12px;
    font-size: 13px;
    font-weight: 600;
}
QPushButton#approvalReject:hover { background: #cc2e2a; }
QPushButton#approvalReject:pressed { background: #b32420; }

QDialog#debugDialog QLabel#perfCard {
    background: #f5f7fa;
    border: 1px solid #e4e7ed;
    border-radius: 10px;
    padding: 10px 12px;
    font-size: 12px;
}
QDialog#debugDialog QPushButton { padding: 5px 10px; font-size: 12px; }
QDialog#debugDialog QPushButton#titleButtonClose { padding: 0; font-size: 14px; }
QDialog#debugDialog QPushButton:checked, QDialog#debugDialog QPushButton#accentBtn {
    background: #3370ff;
    color: @button-ink@;
}
QDialog#debugDialog QPlainTextEdit { font-family: 'Cascadia Mono', 'Consolas', monospace; font-size: 12px; }
)");
    if (!dark)
        return sheet.replace(QLatin1String("@button-ink@"), QLatin1String("#ffffff"));
    // Light surfaces and foregrounds share the same selectors and metrics.
    // The button foreground is intentionally not part of the surface palette.
    static constexpr const char *colors[][2] = {
        {"#ffffff", "#20242e"},
        {"#fafafa", "#191d26"},
        {"#f8f9fb", "#282e3a"},
        {"#f8faff", "#29354a"},
        {"#f7f8fa", "#252b36"},
        {"#f5f7fa", "#252b36"},
        {"#f2f4f7", "#2c3442"},
        {"#eef0f4", "#303746"},
        {"#eef1f5", "#1a1e27"},
        {"#eef1f6", "#29313f"},
        {"#eef2f7", "#323b4c"},
        {"#e8f0ff", "#293d5e"},
        {"#e9edf3", "#374152"},
        {"#e3e8ee", "#333d4e"},
        {"#e3e8f0", "#354254"},
        {"#e4e8f0", "#303a49"},
        {"#d9e4fb", "#31496b"},
        {"#a9c2f7", "#5376ab"},
        {"#d8e1f0", "#45536a"},
        {"#ebeef2", "#343b4b"},
        {"#dfe3ea", "#374050"},
        {"#e2e6ea", "#3a4354"},
        {"#e4e7ed", "#384253"},
        {"#e6e8ec", "#384253"},
        {"#e6e9ef", "#333e4e"},
        {"#e5e7eb", "#384253"},
        {"#eceff4", "#374050"},
        {"#dce1e8", "#414b5a"},
        {"#dcdfe6", "#414b5a"},
        {"#d5d8de", "#4b5567"},
        {"#d0d5dd", "#485264"},
        {"#d5d9df", "#505c70"},
        {"#c8cfd9", "#667287"},
        {"#c9cfd8", "#657185"},
        {"#c5c7cc", "#50596b"},
        {"#e6ebf2", "#374254"},
        {"#dce2ec", "#3b4658"},
        {"#111418", "#f2f5fb"},
        {"#182033", "#f2f5fb"},
        {"#1f2329", "#e5eaf2"},
        {"#3c4048", "#d3dbea"},
        {"#4e5969", "#bac7db"},
        {"#687684", "#a1afc4"},
        {"#6b7280", "#adb9cc"},
        {"#6e7781", "#a8b6cb"},
        {"#7b818c", "#a4b0c4"},
        {"#8c939e", "#a3b0c5"},
        {"#8a919c", "#a3b0c5"},
        {"#9aa0a8", "#8996aa"},
        {"#1a9c5b", "#55d498"},
        {"#d64545", "#ff8e8c"},
        {"#9a5b08", "#efb55d"},
        {"#2b6cf7", "#81adff"},
        {"#1e5ce0", "#a4c4ff"}
    };
    for (const auto &color : colors)
        sheet.replace(QLatin1String(color[0]), QLatin1String(color[1]));
    sheet.replace(QLatin1String("@button-ink@"), QLatin1String("#ffffff"));
    sheet.replace(QLatin1String(":/chevron-down.svg"), QLatin1String(":/chevron-down-dark.svg"));
    return sheet;
}
} // namespace

bool AppStyle::dark() { return g_dark; }

void AppStyle::setState(QWidget *widget, const char *name, const QVariant &value) {
    if (widget->property(name) == value)
        return;
    widget->setProperty(name, value);
    widget->style()->unpolish(widget);
    widget->style()->polish(widget);
    widget->update();
}

void AppStyle::apply(bool dark) {
    g_dark = dark;
    QPalette palette;
    const auto set = [&](QPalette::ColorRole role, const char *light, const char *night) {
        palette.setColor(role, QColor(QLatin1String(dark ? night : light)));
    };
    set(QPalette::Window, "#ffffff", "#20242e");
    set(QPalette::WindowText, "#1f2329", "#e5eaf2");
    set(QPalette::Base, "#ffffff", "#20242e");
    set(QPalette::AlternateBase, "#fafafa", "#252b36");
    set(QPalette::Text, "#1f2329", "#e5eaf2");
    set(QPalette::PlaceholderText, "#687684", "#9daac0");
    set(QPalette::Button, "#f2f4f7", "#2c3442");
    set(QPalette::ButtonText, "#1f2329", "#e5eaf2");
    set(QPalette::Highlight, "#3370ff", "#386de0");
    set(QPalette::HighlightedText, "#ffffff", "#ffffff");
    set(QPalette::ToolTipBase, "#ffffff", "#29313f");
    set(QPalette::ToolTipText, "#1f2329", "#e5eaf2");
    set(QPalette::Link, "#2b6cf7", "#81adff");
    palette.setColor(QPalette::Disabled, QPalette::Text, QColor(dark ? "#8996aa" : "#7b818c"));
    palette.setColor(QPalette::Disabled, QPalette::ButtonText, palette.color(QPalette::Disabled, QPalette::Text));
    palette.setColor(QPalette::Disabled, QPalette::WindowText, palette.color(QPalette::Disabled, QPalette::Text));
    set(QPalette::Mid, "#c5c9d1", "#5e6879");
    qApp->setPalette(palette);
    qApp->setStyleSheet(styleSheet(dark));
}

namespace {
template <typename Widget>
void bindIcon(Widget *widget, const QString &name, const QColor &color, int size) {
    const auto update = [widget, name, color, size] { widget->setIcon(Icons::icon(name, color, size)); };
    update();
    QObject::connect(Preferences::instance(), &Preferences::themeChanged, widget, update);
}
} // namespace

void AppStyle::bindColorIcon(QAbstractButton *button, const QString &name, const QColor &color, int size) {
    bindIcon(button, name, color, size);
}
void AppStyle::bindColorIcon(QAction *action, const QString &name, const QColor &color, int size) {
    bindIcon(action, name, color, size);
}
void AppStyle::bindPixmap(QLabel *label, const QString &name, const QColor &color, int size) {
    const auto update = [label, name, color, size] { label->setPixmap(Icons::pixmap(name, color, size)); };
    update();
    QObject::connect(Preferences::instance(), &Preferences::themeChanged, label, update);
}
