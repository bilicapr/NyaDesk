#include "devicestore.h"

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QRegularExpression>
#include <QSettings>
#include <QStringList>

namespace DeviceStore {
bool isDeviceId(const QString &id) {
    static const QRegularExpression pattern(QStringLiteral("\\A[23456789A-HJ-NP-Za-hj-np-z]{9}\\z"));
    return pattern.match(id).hasMatch();
}

QString formatDeviceId(const QString &id) {
    if (id.size() != 9)
        return id;
    return id.left(3) + QLatin1Char(' ') + id.mid(3, 3) + QLatin1Char(' ') + id.right(3);
}

QList<FavoriteDevice> loadFavorites() {
    QSettings store;
    QList<FavoriteDevice> items;
    const QByteArray raw = store.value(QStringLiteral("favorites/items")).toByteArray();
    if (!raw.isEmpty()) {
        const QJsonDocument doc = QJsonDocument::fromJson(raw);
        if (doc.isArray()) {
            for (const QJsonValue &val : doc.array()) {
                const QJsonObject obj = val.toObject();
                const QString id = obj.value(QStringLiteral("id")).toString().trimmed();
                if (id.isEmpty())
                    continue;
                items.append({
                    id,
                    obj.value(QStringLiteral("alias")).toString().trimmed(),
                    obj.value(QStringLiteral("code")).toString().trimmed(),
                });
            }
        }
    }
    // 兼容已有置顶记录：将 recent/pinned 中尚未落入 favorites/items 的设备自动同步进来。
    const QStringList pinned = store.value(QStringLiteral("recent/pinned")).toStringList();
    bool migrated = false;
    for (const QString &pinId : pinned) {
        const QString clean = pinId.trimmed();
        if (clean.isEmpty())
            continue;
        bool exists = false;
        for (const auto &it : items) {
            if (it.id.compare(clean, Qt::CaseInsensitive) == 0) {
                exists = true;
                break;
            }
        }
        if (!exists) {
            items.append({clean, QString(), QString()});
            migrated = true;
        }
    }
    if (migrated) {
        QJsonArray arr;
        for (const auto &it : items) {
            arr.append(QJsonObject{
                {QStringLiteral("id"), it.id},
                {QStringLiteral("alias"), it.alias},
                {QStringLiteral("code"), it.code},
            });
        }
        store.setValue(QStringLiteral("favorites/items"),
                       QJsonDocument(arr).toJson(QJsonDocument::Compact));
    }
    return items;
}

void saveFavorites(const QList<FavoriteDevice> &items) {
    QJsonArray arr;
    QStringList pinned;
    for (const auto &it : items) {
        const QString id = it.id.trimmed();
        if (id.isEmpty())
            continue;
        arr.append(QJsonObject{
            {QStringLiteral("id"), id},
            {QStringLiteral("alias"), it.alias.trimmed()},
            {QStringLiteral("code"), it.code.trimmed()},
        });
        pinned.append(id);
    }
    QSettings store;
    store.setValue(QStringLiteral("favorites/items"),
                   QJsonDocument(arr).toJson(QJsonDocument::Compact));
    store.setValue(QStringLiteral("recent/pinned"), pinned);
}

int findFavoriteIndex(const QList<FavoriteDevice> &items, const QString &id) {
    for (int i = 0; i < items.size(); ++i) {
        if (items.at(i).id.compare(id, Qt::CaseInsensitive) == 0)
            return i;
    }
    return -1;
}

} // namespace DeviceStore
