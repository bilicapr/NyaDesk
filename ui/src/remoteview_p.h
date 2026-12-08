#pragma once

#include <chrono>

#include <QString>
#include <QtGlobal>

#include "nyadesk_core.h"

namespace RemoteViewDetail {

inline qint64 steadyNowUs() {
    return std::chrono::duration_cast<std::chrono::microseconds>(
               std::chrono::steady_clock::now().time_since_epoch())
        .count();
}

inline QString codecLabel(int codecId) {
    switch (codecId) {
    case NYADESK_CODEC_HEVC: return QStringLiteral("H.265");
    case NYADESK_CODEC_AV1: return QStringLiteral("AV1");
    default: return QStringLiteral("H.264");
    }
}

} // namespace RemoteViewDetail
