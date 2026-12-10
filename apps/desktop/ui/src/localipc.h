#pragma once

#include <QString>

namespace LocalIpc {
QString endpoint(const QString &profile, bool media);
// Named pipes keep their Windows ACLs. Unix sockets must be inside our two
// same-user private directories before either Qt channel connects.
bool hasPrivateDirectory(const QString &endpoint);
}
