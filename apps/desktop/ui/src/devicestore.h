#pragma once

#include <QList>
#include <QString>

namespace DeviceStore {
struct FavoriteDevice {
    QString id;
    QString alias;
    QString code;
};

bool isDeviceId(const QString &id);
QString formatDeviceId(const QString &id);
QList<FavoriteDevice> loadFavorites();
void saveFavorites(const QList<FavoriteDevice> &items);
int findFavoriteIndex(const QList<FavoriteDevice> &items, const QString &id);
} // namespace DeviceStore
