#pragma once

#include <QString>

class AssistPage;

namespace AssistPairing {
QString setCode(AssistPage &page, const QString &code, qint64 expiresAtMs);
bool clearIfExpired(AssistPage &page);
}
