#include "pages.h"

#include "pagewidgets.h"
#include "preferences.h"
#include "appstyle.h"
#include "devicestore.h"
#include "framelessdialog.h"
#include "icons.h"

#include <QAction>
#include <QFrame>
#include <QHBoxLayout>
#include <QLabel>
#include <QLineEdit>
#include <QMenu>
#include <QPushButton>
#include <QScrollArea>
#include <QSettings>
#include <QVBoxLayout>

using namespace PageWidgets;

using namespace DeviceStore;

FavoritesPage::FavoritesPage(QWidget *parent) : QWidget(parent) {
    auto *root = new QVBoxLayout(this);
    root->setContentsMargins(32, 22, 32, 24);
    root->setSpacing(16);

    auto *headRow = new QHBoxLayout();
    headRow->setContentsMargins(0, 0, 0, 0);
    headRow->addWidget(makePageTitle(QT_TRANSLATE_NOOP("NyaDesk", "收藏设备"), this));
    headRow->addStretch();

    auto *addButton = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "添加收藏设备"), this);
    addButton->setObjectName(QStringLiteral("outlineBtn"));
    addButton->setFixedHeight(34);
    addButton->setMinimumWidth(116);
    addButton->setCursor(Qt::PointingHandCursor);
    connect(addButton, &QPushButton::clicked, this, [this] { openEditor(); });
    headRow->addWidget(addButton);
    root->addLayout(headRow);

    auto *scroll = new QScrollArea(this);
    scroll->setObjectName(QStringLiteral("favScroll"));
    scroll->setWidgetResizable(true);
    scroll->setFrameShape(QFrame::NoFrame);
    scroll->setHorizontalScrollBarPolicy(Qt::ScrollBarAlwaysOff);

    m_listHost = new QWidget(scroll);
    m_listLayout = new QVBoxLayout(m_listHost);
    m_listLayout->setContentsMargins(0, 0, 0, 0);
    m_listLayout->setSpacing(10);
    scroll->setWidget(m_listHost);

    root->addWidget(scroll, 1);

    rebuildList();
}

void FavoritesPage::reload() {
    rebuildList();
}

void FavoritesPage::setBusy(bool busy) {
    if (m_busy == busy)
        return;
    m_busy = busy;
    rebuildList();
}

void FavoritesPage::openEditor(const QString &existingId) {
    QList<FavoriteDevice> favs = loadFavorites();
    const int existingIdx = existingId.isEmpty() ? -1 : findFavoriteIndex(favs, existingId);
    const bool isEdit = existingIdx >= 0;

    FramelessDialog dialog(this);
    I18n::bind(&dialog, &QWidget::setWindowTitle,
               isEdit ? QT_TRANSLATE_NOOP("NyaDesk", "编辑收藏设备")
                      : QT_TRANSLATE_NOOP("NyaDesk", "添加收藏设备"));
    dialog.setModal(true);
    dialog.setFixedWidth(380);

    auto *layout = dialog.bodyLayout();
    layout->setContentsMargins(24, 20, 24, 20);
    layout->setSpacing(10);

    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "设备ID"), &dialog));
    auto *idEdit = new QLineEdit(&dialog);
    I18n::bind(idEdit, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "请输入 9 位设备ID"));
    idEdit->setFixedHeight(34);
    if (isEdit)
        idEdit->setText(favs.at(existingIdx).id);
    layout->addWidget(idEdit);

    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "备注名称（选填）"), &dialog));
    auto *aliasEdit = new QLineEdit(&dialog);
    I18n::bind(aliasEdit, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "留空则直接显示设备ID"));
    aliasEdit->setFixedHeight(34);
    if (isEdit)
        aliasEdit->setText(favs.at(existingIdx).alias);
    layout->addWidget(aliasEdit);

    layout->addWidget(makeHint(QT_TRANSLATE_NOOP("NyaDesk", "设备验证码（选填，填写后可一键免确认直连）"), &dialog));
    auto *codeEdit = new QLineEdit(&dialog);
    I18n::bind(codeEdit, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "6 位设备验证码（选填）"));
    codeEdit->setMaxLength(6);
    codeEdit->setFixedHeight(34);
    codeEdit->setEchoMode(QLineEdit::Password);
    if (isEdit)
        codeEdit->setText(favs.at(existingIdx).code);
    layout->addWidget(codeEdit);

    auto *errorLabel = new QLabel(&dialog);
    errorLabel->setObjectName(QStringLiteral("errorLabel"));
    errorLabel->setWordWrap(true);
    errorLabel->hide();
    layout->addWidget(errorLabel);

    layout->addSpacing(8);
    auto *btnRow = new QHBoxLayout();
    btnRow->setSpacing(10);
    btnRow->addStretch();
    auto *cancelBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "取消"), &dialog);
    cancelBtn->setObjectName(QStringLiteral("outlineBtn"));
    cancelBtn->setMinimumSize(80, 32);
    cancelBtn->setCursor(Qt::PointingHandCursor);
    connect(cancelBtn, &QPushButton::clicked, &dialog, &QDialog::reject);
    btnRow->addWidget(cancelBtn);

    auto *saveBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "保存"), &dialog);
    saveBtn->setObjectName(QStringLiteral("primary"));
    saveBtn->setMinimumSize(80, 32);
    saveBtn->setCursor(Qt::PointingHandCursor);
    saveBtn->setDefault(true);
    connect(saveBtn, &QPushButton::clicked, &dialog, [&] {
        QString cleanId = idEdit->text().simplified();
        cleanId.remove(QLatin1Char(' '));
        if (cleanId.isEmpty()) {
            errorLabel->setText(I18n::tr("请输入设备ID"));
            errorLabel->show();
            idEdit->setFocus();
            return;
        }
        const QString alias = aliasEdit->text().trimmed();
        const QString code = codeEdit->text().trimmed();

        QList<FavoriteDevice> next = loadFavorites();
        const int dupIdx = findFavoriteIndex(next, cleanId);
        if (isEdit) {
            const int curIdx = findFavoriteIndex(next, existingId);
            if (curIdx >= 0) {
                if (dupIdx >= 0 && dupIdx != curIdx)
                    next.removeAt(dupIdx);
                const int targetIdx = findFavoriteIndex(next, existingId);
                if (targetIdx >= 0)
                    next[targetIdx] = {cleanId, alias, code};
            }
        } else {
            if (dupIdx >= 0) {
                next[dupIdx] = {cleanId, alias, code};
            } else {
                next.prepend({cleanId, alias, code});
            }
        }
        saveFavorites(next);
        dialog.accept();
    });
    btnRow->addWidget(saveBtn);
    layout->addLayout(btnRow);

    if (dialog.exec() == QDialog::Accepted) {
        rebuildList();
        emit favoritesChanged();
    }
}

void FavoritesPage::rebuildList() {
    if (!m_listLayout || !m_listHost)
        return;
    while (QLayoutItem *item = m_listLayout->takeAt(0)) {
        if (QWidget *w = item->widget())
            w->deleteLater();
        delete item;
    }

    const QList<FavoriteDevice> favs = loadFavorites();
    if (favs.isEmpty()) {
        auto *emptyCard = makeCard(m_listHost);
        auto *emptyLayout = new QVBoxLayout(emptyCard);
        emptyLayout->setContentsMargins(24, 40, 24, 40);
        emptyLayout->setSpacing(8);
        auto *title = I18n::make<QLabel>(QT_TRANSLATE_NOOP("NyaDesk", "暂无收藏设备"), emptyCard);
        title->setAlignment(Qt::AlignCenter);
        title->setObjectName(QStringLiteral("favoriteEmpty"));
        auto *hint = makeHint(QT_TRANSLATE_NOOP("NyaDesk", "点击右上角「添加收藏设备」，或在「开始协助」的最近连接中点亮星标收藏"),
            emptyCard);
        hint->setAlignment(Qt::AlignCenter);
        emptyLayout->addWidget(title);
        emptyLayout->addWidget(hint);
        m_listLayout->addWidget(emptyCard);
        m_listLayout->addStretch();
        return;
    }

    for (const FavoriteDevice &fav : favs) {
        auto *card = new QFrame(m_listHost);
        card->setObjectName(QStringLiteral("favCard"));
        card->setFixedHeight(66);

        auto *row = new QHBoxLayout(card);
        row->setContentsMargins(18, 0, 16, 0);
        row->setSpacing(14);

        auto *badge = new QLabel(card);
        badge->setObjectName(QStringLiteral("favBadge"));
        badge->setFixedSize(34, 34);
        badge->setAlignment(Qt::AlignCenter);
        AppStyle::bindPixmap(badge, QStringLiteral("win-grid"), QColor(0xff, 0xff, 0xff), 18);
        row->addWidget(badge);

        const QString labelText = fav.alias.isEmpty() ? fav.id : fav.alias;
        auto *nameLabel = new QLabel(labelText, card);
        nameLabel->setObjectName(QStringLiteral("favName"));
        if (!fav.alias.isEmpty())
            nameLabel->setToolTip(I18n::tr("设备ID：%1").arg(fav.id));
        row->addWidget(nameLabel);
        row->addStretch();

        auto *connectBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "连接"), card);
        connectBtn->setObjectName(QStringLiteral("outlineBtn"));
        connectBtn->setFixedSize(72, 30);
        connectBtn->setCursor(Qt::PointingHandCursor);
        connectBtn->setEnabled(!m_busy);
        const QString devId = fav.id;
        const QString devCode = fav.code;
        connect(connectBtn, &QPushButton::clicked, this, [this, devId, devCode] {
            // 同步写入最近连接，保持两侧记录一致。
            QSettings store;
            QStringList recents = store.value(QStringLiteral("recent/devices")).toStringList();
            recents.removeAll(devId);
            recents.prepend(devId);
            while (recents.size() > 8)
                recents.removeLast();
            store.setValue(QStringLiteral("recent/devices"), recents);
            emit favoritesChanged();
            emit connectRequested(devId, devCode);
        });
        row->addWidget(connectBtn);

        auto *moreBtn = new QPushButton(card);
        moreBtn->setObjectName(QStringLiteral("iconFlat"));
        AppStyle::bindColorIcon(moreBtn, QStringLiteral("more"), QColor(0x26, 0x2a, 0x30), 16);
        moreBtn->setIconSize(QSize(16, 16));
        moreBtn->setFixedSize(28, 28);
        moreBtn->setCursor(Qt::PointingHandCursor);
        I18n::bind(moreBtn, &QWidget::setToolTip, QT_TRANSLATE_NOOP("NyaDesk", "更多操作"));
        connect(moreBtn, &QPushButton::clicked, this, [this, moreBtn, devId] {
            QMenu menu(this);
            QAction *editAct = menu.addAction(
                Icons::icon(QStringLiteral("edit"), QColor(0x3c, 0x40, 0x48), 14),
                I18n::tr("编辑"));
            QAction *delAct = menu.addAction(
                Icons::icon(QStringLiteral("trash"), QColor(0x3c, 0x40, 0x48), 14),
                I18n::tr("删除设备"));
            QAction *chosen = menu.exec(
                moreBtn->mapToGlobal(QPoint(0, moreBtn->height() + 4)));
            if (chosen == editAct) {
                openEditor(devId);
            } else if (chosen == delAct) {
                QList<FavoriteDevice> next = loadFavorites();
                const int idx = findFavoriteIndex(next, devId);
                if (idx >= 0) {
                    next.removeAt(idx);
                    saveFavorites(next);
                    rebuildList();
                    emit favoritesChanged();
                }
            }
        });
        row->addWidget(moreBtn);

        m_listLayout->addWidget(card);
    }
    m_listLayout->addStretch();
}
