#include "appstyle.h"

QString AppStyle::styleSheet() {
    return QStringLiteral(R"(
* {
    font-family: "HarmonyOS Sans SC", "HarmonyOS Sans SC Medium", "Microsoft YaHei UI", "Segoe UI", sans-serif;
    font-size: 13px;
    color: #1f2329;
}
QMainWindow, QWidget#contentRoot {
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
    color: #ffffff;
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
QFrame#remoteTab {
    background: #ffffff;
    border: 1px solid #e4e7ed;
    border-bottom: none;
    border-top-left-radius: 10px;
    border-top-right-radius: 10px;
}
QPushButton#tabCloseBtn {
    background: transparent;
    border: none;
    border-radius: 9px;
    padding: 0;
    color: #8a919c;
    font-size: 11px;
}
QPushButton#tabCloseBtn:hover {
    background: #ebedf0;
    color: #1f2329;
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
    color: #ffffff;
    font-weight: 500;
}
QPushButton#primary:hover { background: #245bdb; }
QPushButton#primary:disabled { background: #c5c7cc; color: #ffffff; }
QPushButton#connectBtn {
    background: #3370ff;
    color: #ffffff;
    font-size: 13px;
    font-weight: 400;
    border-radius: 8px;
    padding: 0 16px;
}
QPushButton#connectBtn:hover { background: #245bdb; }
QPushButton#connectBtn:disabled { background: #c5c7cc; color: #ffffff; }
QPushButton#danger {
    background: #e53935;
    color: #ffffff;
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
QDialog#favDialog {
    background: #ffffff;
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
)");
}
