#pragma once

#include <QList>
#include <QString>

namespace DeviceStore {
struct FavoriteDevice {
    QString id;
    QString alias;
    QString code;
};

QString formatDeviceId(const QString &id);
QList<FavoriteDevice> loadFavorites();
void saveFavorites(const QList<FavoriteDevice> &items);
int findFavoriteIndex(const QList<FavoriteDevice> &items, const QString &id);
} // namespace DeviceStore
