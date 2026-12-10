#include "appstyle.h"
#include "preferences.h"
#include "debuglog.h"
#include "icons.h"

#include <algorithm>
#include <atomic>

#include <QApplication>
#include <QCheckBox>
#include <QClipboard>
#include <QColor>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QFrame>
#include <QHBoxLayout>
#include <QLabel>
#include <QLineEdit>
#include <QPlainTextEdit>
#include <QPushButton>
#include <QRegularExpression>
#include <QScrollBar>
#include <QStandardPaths>
#include <QTextCursor>
#include <QTextStream>
#include <QVBoxLayout>

#ifdef Q_OS_WIN
// dbghelp.h depends on the Windows base types, so windows.h goes first.
#include <windows.h>
#include <dbghelp.h>
#endif

namespace {

constexpr int kMaxDebugEntries = 4000;
// On-disk logs: rotate at 5 MiB and keep the ten newest files, so the logs
// folder never grows past ~50 MiB even after a crash loop.
constexpr qint64 kMaxLogFileBytes = 5 * 1024 * 1024;
constexpr int kMaxLogFiles = 10;
constexpr int kMaxCrashDumps = 5;
QtMessageHandler g_prevQtHandler = nullptr;

void qtDebugMessageHandler(QtMsgType type, const QMessageLogContext &ctx,
                           const QString &msg) {
    QString level = QStringLiteral("INFO");
    switch (type) {
    case QtDebugMsg: level = QStringLiteral("DEBUG"); break;
    case QtInfoMsg: level = QStringLiteral("INFO"); break;
    case QtWarningMsg: level = QStringLiteral("WARN"); break;
    case QtCriticalMsg:
    case QtFatalMsg: level = QStringLiteral("ERR"); break;
    }
    DebugLog::instance()->append(QStringLiteral("UI"), level, msg);
    if (g_prevQtHandler)
        g_prevQtHandler(type, ctx, msg);
}

QString escapeHtml(const QString &s) {
    QString out = s;
    out.replace(QLatin1Char('&'), QStringLiteral("&amp;"));
    out.replace(QLatin1Char('<'), QStringLiteral("&lt;"));
    out.replace(QLatin1Char('>'), QStringLiteral("&gt;"));
    return out;
}

} // namespace

QString DebugEntry::formatted() const {
    return QStringLiteral("[%1] [%2] [%3] %4").arg(time, source, level, message);
}

DebugLog *DebugLog::instance() {
    static DebugLog *s_instance = new DebugLog();
    return s_instance;
}

void DebugLog::installQtHandler() {
    if (!g_prevQtHandler)
        g_prevQtHandler = qInstallMessageHandler(qtDebugMessageHandler);
}

QString DebugLog::logDirectory() {
    QString base = qEnvironmentVariable("APPDATA");
    if (base.isEmpty())
        base = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);
    if (base.isEmpty())
        base = QDir::homePath();
    return QDir(base).filePath(QStringLiteral("NyaDesk/logs"));
}

#ifdef Q_OS_WIN
namespace {
LONG WINAPI nyadeskCrashHandler(EXCEPTION_POINTERS *info) {
    static std::atomic<bool> handling{false};
    if (handling.exchange(true))
        return EXCEPTION_EXECUTE_HANDLER;
    // Best effort: the process is already going down, but the log file is
    // open and flushed after every line, so this record survives.
    const quintptr address =
        reinterpret_cast<quintptr>(info->ExceptionRecord->ExceptionAddress);
    // Name the faulting module and its offset so a report can be symbolised
    // against the shipped PDB without a debugger attached.
    QString module = QStringLiteral("unknown");
    HMODULE moduleHandle = nullptr;
    if (GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
                               GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
                           reinterpret_cast<LPCWSTR>(address), &moduleHandle) &&
        moduleHandle) {
        wchar_t modulePath[MAX_PATH] = {};
        if (GetModuleFileNameW(moduleHandle, modulePath, MAX_PATH)) {
            module = QString::fromWCharArray(modulePath);
            module += QStringLiteral("+0x%1")
                          .arg(address - reinterpret_cast<quintptr>(moduleHandle), 0, 16);
        }
    }
    // Minidump: enough to identify the crashing stack after the fact.
    const QString dir = DebugLog::logDirectory();
    QDir().mkpath(dir);
    const QString dumpPath =
        QDir(dir).filePath(QStringLiteral("nyadesk-crash-%1.dmp")
                               .arg(QDateTime::currentDateTime().toString(
                                   QStringLiteral("yyyyMMdd-HHmmss"))));
    HANDLE dumpFile = CreateFileW(reinterpret_cast<LPCWSTR>(dumpPath.utf16()),
                                  GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS,
                                  FILE_ATTRIBUTE_NORMAL, nullptr);
    if (dumpFile != INVALID_HANDLE_VALUE) {
        MINIDUMP_EXCEPTION_INFORMATION exceptionInfo{};
        exceptionInfo.ThreadId = GetCurrentThreadId();
        exceptionInfo.ExceptionPointers = info;
        exceptionInfo.ClientPointers = FALSE;
        MiniDumpWriteDump(GetCurrentProcess(), GetCurrentProcessId(), dumpFile,
                          static_cast<MINIDUMP_TYPE>(MiniDumpNormal), &exceptionInfo,
                          nullptr, nullptr);
        CloseHandle(dumpFile);
    }
    const QString message =
        QStringLiteral("Unhandled exception 0x%1 at 0x%2 (%3), dump: %4 (crash, process terminating)")
            .arg(static_cast<qulonglong>(info->ExceptionRecord->ExceptionCode),
                 8, 16, QLatin1Char('0'))
            .arg(address, 0, 16)
            .arg(module, dumpPath);
    DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("ERR"), message);
    return EXCEPTION_EXECUTE_HANDLER;
}
} // namespace
#endif

void DebugLog::installCrashHandler() {
#ifdef Q_OS_WIN
    SetUnhandledExceptionFilter(nyadeskCrashHandler);
#endif
}

void DebugLog::writeLogFileLocked(const DebugEntry &entry) {
    if (!m_logFile && !openLogFileLocked())
        return;
    const QString stamp =
        QDateTime::currentDateTime().toString(QStringLiteral("yyyy-MM-dd HH:mm:ss.zzz"));
    const QByteArray line =
        QStringLiteral("%1 [%2] [%3] %4\n").arg(stamp, entry.source, entry.level, entry.message).toUtf8();
    if (m_logFile->write(line) < 0)
        return;
    // Flushed per line so a hard crash still leaves the last messages on disk.
    m_logFile->flush();
    m_logFileSize += line.size();
    if (m_logFileSize >= kMaxLogFileBytes)
        openLogFileLocked();
}

bool DebugLog::openLogFileLocked() {
    if (m_logFile) {
        m_logFile->close();
        delete m_logFile;
        m_logFile = nullptr;
    }
    QDir dir(logDirectory());
    if (!dir.exists() && !dir.mkpath(QStringLiteral(".")))
        return false;
    const QString stamp =
        QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd-HHmmss"));
    QString path = dir.filePath(QStringLiteral("nyadesk-%1.log").arg(stamp));
    for (int suffix = 2; QFile::exists(path); ++suffix)
        path = dir.filePath(QStringLiteral("nyadesk-%1-%2.log").arg(stamp).arg(suffix));
    auto *file = new QFile(path);
    if (!file->open(QIODevice::WriteOnly | QIODevice::Append | QIODevice::Text)) {
        delete file;
        return false;
    }
    m_logFile = file;
    m_logFilePath = path;
    m_logFileSize = file->size();
    pruneLogFilesLocked();
    return true;
}

void DebugLog::pruneLogFilesLocked() {
    QDir dir(logDirectory());
    const auto prune = [&dir](const QString &pattern, int keep, const QString &activePath) {
        QFileInfoList files =
            dir.entryInfoList({pattern}, QDir::Files, QDir::NoSort);
        std::sort(files.begin(), files.end(), [](const QFileInfo &a, const QFileInfo &b) {
            return a.lastModified() > b.lastModified();
        });
        for (int i = keep; i < files.size(); ++i) {
            const QString stale = files.at(i).absoluteFilePath();
            if (stale != activePath)
                QFile::remove(stale);
        }
    };
    prune(QStringLiteral("nyadesk-*.log"), kMaxLogFiles, m_logFilePath);
    // Crash dumps are far larger than log lines; keep only a handful.
    prune(QStringLiteral("nyadesk-crash-*.dmp"), kMaxCrashDumps, QString());
}

void DebugLog::showDialog(QWidget *parent, const QString &sessionId) {
    auto *log = instance();
    if (log->m_dialog && log->m_dialog->parentWidget() != parent)
        log->m_dialog->close();
    if (!log->m_dialog || log->m_dialog->parentWidget() != parent) {
        log->m_dialog = new DebugDialog(parent, sessionId);
        log->m_dialog->setAttribute(Qt::WA_DeleteOnClose);
    }
    log->m_dialog->show();
    log->m_dialog->raise();
    log->m_dialog->activateWindow();
}

DebugLog::DebugLog(QObject *parent) : QObject(parent) {
    qRegisterMetaType<DebugEntry>("DebugEntry");
}

QString DebugLog::stripAnsi(const QString &s) {
    static const QRegularExpression kAnsiRe(QStringLiteral("\x1b\\[[0-9;]*[A-Za-z]"));
    QString out = s;
    out.remove(kAnsiRe);
    return out;
}

QString DebugLog::detectLevel(const QString &line) {
    // An explicit level field wins: slog "level=INFO" and tracing " INFO "
    // already carry the real severity, so keywords like "dropped" in the
    // message text must not reclassify the line.
    static const QRegularExpression kLevelRe(
        QStringLiteral("\\blevel=(TRACE|DEBUG|INFO|WARN|WARNING|ERROR)\\b"));
    const QRegularExpressionMatch levelMatch = kLevelRe.match(line);
    if (levelMatch.hasMatch()) {
        const QString level = levelMatch.captured(1).toUpper();
        if (level == QLatin1String("TRACE") || level == QLatin1String("DEBUG"))
            return QStringLiteral("DEBUG");
        if (level == QLatin1String("INFO"))
            return QStringLiteral("INFO");
        if (level == QLatin1String("WARN") || level == QLatin1String("WARNING"))
            return QStringLiteral("WARN");
        return QStringLiteral("ERR");
    }
    // tracing_subscriber pads the level with spaces: " INFO ", " WARN " ...
    if (line.contains(QStringLiteral(" ERROR ")))
        return QStringLiteral("ERR");
    if (line.contains(QStringLiteral(" WARN ")))
        return QStringLiteral("WARN");
    if (line.contains(QStringLiteral(" DEBUG ")) || line.contains(QStringLiteral(" TRACE ")))
        return QStringLiteral("DEBUG");
    if (line.contains(QStringLiteral(" INFO ")))
        return QStringLiteral("INFO");
    // Expected fallbacks (no NVENC on this box) are not errors.
    if (line.contains(QStringLiteral("unavailable"), Qt::CaseInsensitive) ||
        line.contains(QStringLiteral("falling back"), Qt::CaseInsensitive))
        return QStringLiteral("WARN");
    if (line.contains(QStringLiteral("failed"), Qt::CaseInsensitive) ||
        line.contains(QStringLiteral("error"), Qt::CaseInsensitive))
        return QStringLiteral("ERR");
    if (line.contains(QStringLiteral("dropped"), Qt::CaseInsensitive) ||
        line.contains(QStringLiteral("expired"), Qt::CaseInsensitive))
        return QStringLiteral("WARN");
    return QStringLiteral("INFO");
}

void DebugLog::append(const QString &source, const QString &level, const QString &message) {
    const QString cleaned = stripAnsi(message).trimmed();
    if (cleaned.isEmpty())
        return;

    DebugEntry entry;
    entry.time = QDateTime::currentDateTime().toString(QStringLiteral("HH:mm:ss.zzz"));
    entry.source = source;
    entry.level = level;
    entry.message = cleaned;

    {
        QMutexLocker lock(&m_mutex);
        while (static_cast<int>(m_entries.size()) >= kMaxDebugEntries)
            m_entries.pop_front();
        m_entries.push_back(entry);
        writeLogFileLocked(entry);
    }
    emit entryAdded(entry);
}

void DebugLog::appendProcessOutput(const QString &source, const QByteArray &chunk) {
    if (chunk.isEmpty())
        return;
    QStringList completedLines;
    {
        QMutexLocker lock(&m_mutex);
        QString &buf = m_lineBuffers[source];
        buf.append(QString::fromUtf8(chunk));
        buf.replace(QStringLiteral("\r\n"), QStringLiteral("\n"));
        buf.replace(QLatin1Char('\r'), QLatin1Char('\n'));
        int nl = -1;
        while ((nl = buf.indexOf(QLatin1Char('\n'))) >= 0) {
            completedLines.append(buf.left(nl));
            buf.remove(0, nl + 1);
        }
        if (buf.size() > 8192) {
            completedLines.append(buf);
            buf.clear();
        }
    }
    for (const QString &raw : completedLines) {
        const QString line = stripAnsi(raw).trimmed();
        if (line.isEmpty())
            continue;
        const QString src = line.contains(QStringLiteral("-PERF]")) ? QStringLiteral("PERF") : source;
        append(src, detectLevel(line), line);
    }
}

void DebugLog::updateUiPerf(const QString &sessionId, const UiPerfSnapshot &snap) {
    {
        QMutexLocker lock(&m_mutex);
        auto &stats = m_uiPerf[sessionId];
        stats = snap;
        stats.valid = true;
        m_recentPerfSession = sessionId;
    }
    const QString line = QStringLiteral(
        "[UI-PERF] rx=%1fps dec=%2fps loss=%3% (lost=%4/%5) idr=%6 rate=%7kbps avg=%8KB "
        "rtt=%9ms dec=%10/%11ms fail=%12 q=%13 drop(kf=%14,ovf=%15,idr=%16) %17 %18 %19%20")
        .arg(snap.rxFps, 0, 'f', 1)
        .arg(snap.decFps, 0, 'f', 1)
        .arg(snap.lossPct, 0, 'f', 1)
        .arg(snap.lostFrames)
        .arg(snap.rxFrames + snap.lostFrames)
        .arg(snap.idrCount)
        .arg(qRound(snap.kbps))
        .arg(snap.avgFrameKb, 0, 'f', 1)
        .arg(snap.rttMs >= 0.0 ? QString::number(qRound(snap.rttMs)) : QStringLiteral("--"))
        .arg(snap.decAvgMs, 0, 'f', 1)
        .arg(snap.decMaxMs, 0, 'f', 1)
        .arg(snap.decFailCount)
        .arg(snap.queueLen)
        .arg(snap.dropKfCount)
        .arg(snap.dropOvfCount)
        .arg(snap.dropIdrCount)
        .arg(snap.hwDecode ? QStringLiteral("HW") : QStringLiteral("SW"),
             snap.codec,
             snap.resolution,
             snap.remoteAddr.isEmpty() ? QString()
                                       : QStringLiteral(" addr=%1").arg(snap.remoteAddr));
    const QString lvl = (snap.lossPct > 1.0 || snap.decFailCount > 0 || snap.dropOvfCount > 0)
                            ? QStringLiteral("WARN")
                            : QStringLiteral("INFO");
    append(QStringLiteral("PERF"), lvl, QStringLiteral("session=%1 %2").arg(sessionId, line));
    emit perfUpdated();
}

void DebugLog::updateHostPerf(const QString &sessionId, const QJsonObject &data) {
    HostPerfSnapshot s;
    s.valid = true;
    s.capFps = data.value(QStringLiteral("cap_fps")).toDouble();
    s.capIdle = static_cast<quint64>(data.value(QStringLiteral("cap_idle")).toInteger());
    s.capAvgMs = data.value(QStringLiteral("cap_ms_avg")).toDouble();
    s.capMaxMs = data.value(QStringLiteral("cap_ms_max")).toDouble();
    s.encFps = data.value(QStringLiteral("enc_fps")).toDouble();
    s.encSkip = static_cast<quint64>(data.value(QStringLiteral("enc_skip")).toInteger());
    s.encIdr = static_cast<quint64>(data.value(QStringLiteral("enc_idr")).toInteger());
    s.encAvgMs = data.value(QStringLiteral("enc_ms_avg")).toDouble();
    s.encMaxMs = data.value(QStringLiteral("enc_ms_max")).toDouble();
    s.encHw = data.value(QStringLiteral("enc_hw")).toBool();
    s.encCodec = data.value(QStringLiteral("enc_codec")).toString();
    s.width = data.value(QStringLiteral("width")).toInt();
    s.height = data.value(QStringLiteral("height")).toInt();
    s.targetFps = data.value(QStringLiteral("target_fps")).toInt();
    s.targetKbps = data.value(QStringLiteral("target_kbps")).toInt();
    const int abrRaw = data.value(QStringLiteral("abr_kbps")).toInt(0);
    s.abrKbps = abrRaw > 0 ? abrRaw : s.targetKbps;
    s.txFps = data.value(QStringLiteral("tx_fps")).toDouble();
    s.txKbps = data.value(QStringLiteral("tx_kbps")).toDouble();
    s.qWaitMs = static_cast<quint64>(data.value(QStringLiteral("q_wait_ms")).toInteger());
    s.qWaitTimeout = static_cast<quint64>(data.value(QStringLiteral("q_wait_timeout")).toInteger());
    s.qDrop = static_cast<quint64>(data.value(QStringLiteral("q_drop")).toInteger());
    s.qDropFull = static_cast<quint64>(data.value(QStringLiteral("q_drop_full")).toInteger());
    s.qDropAge = static_cast<quint64>(data.value(QStringLiteral("q_drop_age")).toInteger());
    s.qDropIdr = static_cast<quint64>(data.value(QStringLiteral("q_drop_idr")).toInteger());
    s.qPending = data.value(QStringLiteral("q_pending")).toInt();
    s.ipcAvgMs = data.value(QStringLiteral("ipc_ms_avg")).toDouble();
    s.ipcMaxMs = data.value(QStringLiteral("ipc_ms_max")).toDouble();
    s.lastSeq = static_cast<quint64>(data.value(QStringLiteral("last_seq")).toInteger());

    {
        QMutexLocker lock(&m_mutex);
        m_hostPerf.insert(sessionId, s);
        m_recentPerfSession = sessionId;
    }

    const QString abrSuffix =
        (s.abrKbps > 0 && s.abrKbps != s.targetKbps)
            ? QStringLiteral(" abr=%1kbps").arg(s.abrKbps)
            : QString();
    const QString line = QStringLiteral(
        "[REMOTE-HOST] cap=%1fps(idle=%2,ms=%3/%4) enc=%5fps(skip=%6,idr=%7,ms=%8/%9,%10,%11,%12x%13) "
        "tx=%14fps(%15kbps%26) q(wait=%16ms,to=%17,drop=%18[full=%19,age=%20,idr=%21],pend=%22) ipc=%23/%24ms seq=%25")
        .arg(s.capFps, 0, 'f', 1)
        .arg(s.capIdle)
        .arg(s.capAvgMs, 0, 'f', 1)
        .arg(s.capMaxMs, 0, 'f', 1)
        .arg(s.encFps, 0, 'f', 1)
        .arg(s.encSkip)
        .arg(s.encIdr)
        .arg(s.encAvgMs, 0, 'f', 1)
        .arg(s.encMaxMs, 0, 'f', 1)
        .arg(s.encHw ? QStringLiteral("HW") : QStringLiteral("SW"), s.encCodec)
        .arg(s.width)
        .arg(s.height)
        .arg(s.txFps, 0, 'f', 1)
        .arg(qRound(s.txKbps))
        .arg(s.qWaitMs)
        .arg(s.qWaitTimeout)
        .arg(s.qDrop)
        .arg(s.qDropFull)
        .arg(s.qDropAge)
        .arg(s.qDropIdr)
        .arg(s.qPending)
        .arg(s.ipcAvgMs, 0, 'f', 1)
        .arg(s.ipcMaxMs, 0, 'f', 1)
        .arg(s.lastSeq)
        .arg(abrSuffix);
    const QString lvl = (s.qDrop > 0 || s.encSkip > 0 || s.qWaitTimeout > 2)
                            ? QStringLiteral("WARN")
                            : QStringLiteral("INFO");
    append(QStringLiteral("REMOTE"), lvl, QStringLiteral("session=%1 %2").arg(sessionId, line));
    emit perfUpdated();
}

void DebugLog::removeSessionPerf(const QString &sessionId) {
    {
        QMutexLocker lock(&m_mutex);
        m_uiPerf.remove(sessionId);
        m_hostPerf.remove(sessionId);
        if (m_recentPerfSession == sessionId) {
            if (!m_uiPerf.isEmpty())
                m_recentPerfSession = m_uiPerf.constBegin().key();
            else if (!m_hostPerf.isEmpty())
                m_recentPerfSession = m_hostPerf.constBegin().key();
            else
                m_recentPerfSession.clear();
        }
    }
    emit perfUpdated();
}

QVector<DebugEntry> DebugLog::entries() const {
    QMutexLocker lock(&m_mutex);
    QVector<DebugEntry> out;
    out.reserve(static_cast<qsizetype>(m_entries.size()));
    for (const DebugEntry &e : m_entries)
        out.push_back(e);
    return out;
}

int DebugLog::entryCount() const {
    QMutexLocker lock(&m_mutex);
    return static_cast<int>(m_entries.size());
}

UiPerfSnapshot DebugLog::uiPerf(const QString &sessionId) const {
    QMutexLocker lock(&m_mutex);
    return m_uiPerf.value(sessionId.isEmpty() ? m_recentPerfSession : sessionId);
}

HostPerfSnapshot DebugLog::hostPerf(const QString &sessionId) const {
    QMutexLocker lock(&m_mutex);
    return m_hostPerf.value(sessionId.isEmpty() ? m_recentPerfSession : sessionId);
}

QString DebugLog::dumpAllText() const {
    QMutexLocker lock(&m_mutex);
    QString out;
    out.reserve(static_cast<qsizetype>(m_entries.size()) * 96);
    out += QStringLiteral("=== NyaDesk Debug Log (%1) ===\n")
               .arg(QDateTime::currentDateTime().toString(Qt::ISODate));
    for (const DebugEntry &e : m_entries) {
        out += e.formatted();
        out += QLatin1Char('\n');
    }
    return out;
}

void DebugLog::clear() {
    {
        QMutexLocker lock(&m_mutex);
        m_entries.clear();
    }
    emit cleared();
}

// ============================================================================
// DebugDialog
// ============================================================================

DebugDialog::DebugDialog(QWidget *parent, const QString &sessionId)
    : FramelessDialog(parent, Frame::Resizable), m_sessionId(sessionId) {
    I18n::bind(this, &QWidget::setWindowTitle, QT_TRANSLATE_NOOP("NyaDesk", "NyaDesk 调试日志与性能诊断"));
    resize(980, 660);
    setObjectName(QStringLiteral("debugDialog"));

    auto *root = bodyLayout();
    root->setContentsMargins(14, 12, 14, 12);
    root->setSpacing(10);

    // --- Top Live Pipeline Diagnostic Cards ---
    auto *cardsRow = new QHBoxLayout();
    cardsRow->setSpacing(10);

    m_uiCard = new QLabel(this);
    m_uiCard->setObjectName(QStringLiteral("perfCard"));
    m_uiCard->setTextFormat(Qt::RichText);
    m_uiCard->setWordWrap(true);
    m_uiCard->setAlignment(Qt::AlignLeft | Qt::AlignTop);
    cardsRow->addWidget(m_uiCard, 1);

    m_hostCard = new QLabel(this);
    m_hostCard->setObjectName(QStringLiteral("perfCard"));
    m_hostCard->setTextFormat(Qt::RichText);
    m_hostCard->setWordWrap(true);
    m_hostCard->setAlignment(Qt::AlignLeft | Qt::AlignTop);
    cardsRow->addWidget(m_hostCard, 1);

    root->addLayout(cardsRow);

    // --- Filter & Search Bar ---
    auto *filterRow = new QHBoxLayout();
    filterRow->setSpacing(6);

    struct FilterDef {
        const char *id;
        const char *label;
    };
    const FilterDef filters[] = {
        {"ALL", QT_TRANSLATE_NOOP("NyaDesk", "全部")},
        {"PERF", QT_TRANSLATE_NOOP("NyaDesk", "性能诊断")},
        {"WARN", QT_TRANSLATE_NOOP("NyaDesk", "警告 / 错误")},
        {"IPC", QT_TRANSLATE_NOOP("NyaDesk", "IPC/媒体")},
        {"WIN", QT_TRANSLATE_NOOP("NyaDesk", "窗口")},
        {"UI", "UI"},
        {"NET", "NET"},
        {"HOST", QT_TRANSLATE_NOOP("NyaDesk", "本机 HOST")},
        {"REMOTE", QT_TRANSLATE_NOOP("NyaDesk", "远端 HOST")},
    };
    for (const auto &f : filters) {
        auto *btn = I18n::make<QPushButton>(f.label, this);
        btn->setCheckable(true);
        btn->setChecked(QString::fromLatin1(f.id) == m_activeFilter);
        btn->setCursor(Qt::PointingHandCursor);
        btn->setProperty("filterId", QString::fromLatin1(f.id));
        connect(btn, &QPushButton::clicked, this, [this, btn] {
            m_activeFilter = btn->property("filterId").toString();
            for (QPushButton *other : m_filterButtons)
                other->setChecked(other == btn);
            rebuildLogView();
        });
        m_filterButtons.push_back(btn);
        filterRow->addWidget(btn);
    }

    m_searchEdit = new QLineEdit(this);
    I18n::bind(m_searchEdit, &QLineEdit::setPlaceholderText, QT_TRANSLATE_NOOP("NyaDesk", "过滤关键字（如 loss / drop / NVENC / DXGI / QUIC）…"));
    m_searchEdit->setClearButtonEnabled(true);
    connect(m_searchEdit, &QLineEdit::textChanged, this, [this] { rebuildLogView(); });
    filterRow->addWidget(m_searchEdit, 1);

    m_autoScroll = I18n::make<QCheckBox>(QT_TRANSLATE_NOOP("NyaDesk", "自动滚动"), this);
    m_autoScroll->setChecked(true);
    filterRow->addWidget(m_autoScroll);

    root->addLayout(filterRow);

    // --- Log Console ---
    m_view = new QPlainTextEdit(this);
    m_view->setReadOnly(true);
    m_view->setMaximumBlockCount(kMaxDebugEntries);
    m_view->setLineWrapMode(QPlainTextEdit::NoWrap);
    root->addWidget(m_view, 1);

    // --- Bottom Action Bar ---
    auto *bottomRow = new QHBoxLayout();
    bottomRow->setSpacing(8);

    m_statusLabel = new QLabel(this);
    m_statusLabel->setObjectName(QStringLiteral("hint"));
    bottomRow->addWidget(m_statusLabel, 1);

    auto *idrBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "强制刷新关键帧 (IDR)"), this);
    AppStyle::bindColorIcon(idrBtn, QStringLiteral("zap"), QColor(0xfb, 0xbf, 0x24), 14);
    idrBtn->setIconSize(QSize(14, 14));
    idrBtn->setCursor(Qt::PointingHandCursor);
    connect(idrBtn, &QPushButton::clicked, this, [this] {
        emit DebugLog::instance()->forceIdrRequested(parentWidget());
        DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                                     I18n::tr("手动请求刷新远端关键帧 (force_idr)"));
    });
    bottomRow->addWidget(idrBtn);

    auto *copyBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "复制全部日志"), this);
    copyBtn->setObjectName(QStringLiteral("accentBtn"));
    AppStyle::bindColorIcon(copyBtn, QStringLiteral("copy"), QColor(0xff, 0xff, 0xff), 14);
    copyBtn->setIconSize(QSize(14, 14));
    copyBtn->setCursor(Qt::PointingHandCursor);
    connect(copyBtn, &QPushButton::clicked, this, &DebugDialog::copyAllLogs);
    bottomRow->addWidget(copyBtn);

    auto *exportBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "导出 .log 文件"), this);
    AppStyle::bindColorIcon(exportBtn, QStringLiteral("download"), QColor(0x4e, 0x59, 0x69), 14);
    exportBtn->setIconSize(QSize(14, 14));
    exportBtn->setCursor(Qt::PointingHandCursor);
    connect(exportBtn, &QPushButton::clicked, this, &DebugDialog::exportLogs);
    bottomRow->addWidget(exportBtn);

    auto *clearBtn = I18n::make<QPushButton>(QT_TRANSLATE_NOOP("NyaDesk", "清空"), this);
    AppStyle::bindColorIcon(clearBtn, QStringLiteral("trash"), QColor(0xf8, 0x71, 0x71), 14);
    clearBtn->setIconSize(QSize(14, 14));
    clearBtn->setCursor(Qt::PointingHandCursor);
    connect(clearBtn, &QPushButton::clicked, this, [] { DebugLog::instance()->clear(); });
    bottomRow->addWidget(clearBtn);

    root->addLayout(bottomRow);

    auto *log = DebugLog::instance();
    connect(log, &DebugLog::entryAdded, this, &DebugDialog::appendSingleEntry, Qt::QueuedConnection);
    connect(log, &DebugLog::cleared, this, &DebugDialog::rebuildLogView, Qt::QueuedConnection);
    connect(log, &DebugLog::perfUpdated, this, &DebugDialog::refreshPerfCards, Qt::QueuedConnection);

    I18n::update(this, [this] {
        refreshPerfCards();
        rebuildLogView();
    });
    connect(Preferences::instance(), &Preferences::themeChanged, this, &DebugDialog::refreshPerfCards);
}

bool DebugDialog::matchesFilter(const DebugEntry &entry) const {
    if (m_activeFilter == QStringLiteral("PERF")) {
        if (entry.source != QStringLiteral("PERF") && entry.source != QStringLiteral("REMOTE"))
            return false;
    } else if (m_activeFilter == QStringLiteral("WARN")) {
        if (entry.level != QStringLiteral("WARN") && entry.level != QStringLiteral("ERR"))
            return false;
    } else if (m_activeFilter == QStringLiteral("IPC")) {
        // The IPC trace shares the UI source, so filter it by its own prefix.
        if (!entry.message.contains(QStringLiteral("[net-ipc]")) &&
            !entry.message.contains(QStringLiteral("[net-media]")))
            return false;
    } else if (m_activeFilter == QStringLiteral("WIN")) {
        if (!entry.message.contains(QStringLiteral("[win]")) &&
            !entry.message.contains(QStringLiteral("[dwm]")))
            return false;
    } else if (m_activeFilter != QStringLiteral("ALL")) {
        if (entry.source != m_activeFilter)
            return false;
    }

    const QString needle = m_searchEdit ? m_searchEdit->text().trimmed() : QString();
    if (!needle.isEmpty()) {
        if (!entry.message.contains(needle, Qt::CaseInsensitive) &&
            !entry.source.contains(needle, Qt::CaseInsensitive) &&
            !entry.level.contains(needle, Qt::CaseInsensitive))
            return false;
    }
    return true;
}

QString DebugDialog::formatEntryHtml(const DebugEntry &entry) const {
    QString color = QStringLiteral("#c9d4e3");
    if (entry.level == QStringLiteral("ERR"))
        color = QStringLiteral("#f87171");
    else if (entry.level == QStringLiteral("WARN"))
        color = QStringLiteral("#fbbf24");
    else if (entry.source == QStringLiteral("PERF"))
        color = QStringLiteral("#38bdf8");
    else if (entry.source == QStringLiteral("REMOTE"))
        color = QStringLiteral("#4ade80");
    else if (entry.source == QStringLiteral("NET"))
        color = QStringLiteral("#93c5fd");
    else if (entry.source == QStringLiteral("HOST"))
        color = QStringLiteral("#c4b5fd");

    return QStringLiteral("<span style='color:#64748b'>%1</span> "
                          "<span style='color:%2;font-weight:600'>[%3/%4]</span> "
                          "<span style='color:%2'>%5</span>")
        .arg(escapeHtml(entry.time), color, escapeHtml(entry.source),
             escapeHtml(entry.level), escapeHtml(entry.message));
}

void DebugDialog::rebuildLogView() {
    m_view->clear();
    m_displayedCount = 0;
    const auto all = DebugLog::instance()->entries();
    for (const DebugEntry &e : all) {
        if (matchesFilter(e)) {
            m_view->appendHtml(formatEntryHtml(e));
            ++m_displayedCount;
        }
    }
    if (m_autoScroll->isChecked()) {
        auto *bar = m_view->verticalScrollBar();
        bar->setValue(bar->maximum());
    }
    m_statusLabel->setText(I18n::tr("显示 %1 / 共 %2 条日志")
                               .arg(m_displayedCount)
                               .arg(all.size()));
}

void DebugDialog::appendSingleEntry(const DebugEntry &entry) {
    if (!matchesFilter(entry))
        return;
    const bool atBottom =
        m_view->verticalScrollBar()->value() >= m_view->verticalScrollBar()->maximum() - 4;
    m_view->appendHtml(formatEntryHtml(entry));
    ++m_displayedCount;
    if (m_autoScroll->isChecked() && atBottom) {
        auto *bar = m_view->verticalScrollBar();
        bar->setValue(bar->maximum());
    }
    m_statusLabel->setText(I18n::tr("显示 %1 / 共 %2 条日志")
                               .arg(m_displayedCount)
                               .arg(DebugLog::instance()->entryCount()));
}

void DebugDialog::refreshPerfCards() {
    const auto ui = DebugLog::instance()->uiPerf(m_sessionId);
    if (!ui.valid) {
        m_uiCard->setText(I18n::tr("<b style='color:#38bdf8'>主控端 (接收 / 解码 / 渲染)</b><br>"
            "<span style='color:#64748b'>尚未建立远控画面连接</span>"));
    } else {
        const QString lossColor = ui.lossPct > 1.0 ? QStringLiteral("#f87171") : QStringLiteral("#4ade80");
        const QString fpsColor = ui.decFps < 15.0 ? QStringLiteral("#fbbf24") : QStringLiteral("#4ade80");
        const QString decColor = ui.decAvgMs > 12.0 ? QStringLiteral("#fbbf24") : QStringLiteral("#cbd5e1");
        m_uiCard->setText(I18n::tr("<b style='color:#38bdf8'>主控端 (接收 / 解码)</b> &nbsp; "
            "<span style='color:#94a3b8'>%1 · %2 · %3</span><br>"
            "接收/解码：<b style='color:%4'>%5 / %6 fps</b> &nbsp;|&nbsp; "
            "丢帧率：<b style='color:%7'>%8%</b> (缺序 %9 帧)<br>"
            "码率：%10 kbps (均帧 %11 KB, IDR=%12) &nbsp;|&nbsp; RTT：%13 ms<br>"
            "解码耗时：<span style='color:%14'>%15 / %16 ms</span> (失败=%17) &nbsp;|&nbsp; "
            "队列=%18 丢弃(KF=%19, 溢出=%20, 待IDR=%21)")
            .arg(ui.resolution.isEmpty() ? QStringLiteral("--") : ui.resolution,
                 ui.hwDecode ? I18n::tr("硬解") : I18n::tr("软解"),
                 ui.codec.isEmpty() ? QStringLiteral("--") : ui.codec,
                 fpsColor)
            .arg(ui.rxFps, 0, 'f', 1)
            .arg(ui.decFps, 0, 'f', 1)
            .arg(lossColor)
            .arg(ui.lossPct, 0, 'f', 1)
            .arg(ui.lostFrames)
            .arg(qRound(ui.kbps))
            .arg(ui.avgFrameKb, 0, 'f', 1)
            .arg(ui.idrCount)
            .arg(ui.rttMs >= 0.0 ? QString::number(qRound(ui.rttMs)) : QStringLiteral("--"))
            .arg(decColor)
            .arg(ui.decAvgMs, 0, 'f', 1)
            .arg(ui.decMaxMs, 0, 'f', 1)
            .arg(ui.decFailCount)
            .arg(ui.queueLen)
            .arg(ui.dropKfCount)
            .arg(ui.dropOvfCount)
            .arg(ui.dropIdrCount));
    }

    const auto host = DebugLog::instance()->hostPerf(m_sessionId);
    if (!host.valid) {
        m_hostCard->setText(I18n::tr("<b style='color:#4ade80'>被控端 (DXGI 采集 / 编码 / 队列)</b><br>"
            "<span style='color:#64748b'>等待被控端回报性能数据（若被控端为旧版本，升级至最新版安装包后自动显示）</span>"));
    } else {
        const QString dropColor = (host.qDrop > 0 || host.encSkip > 0)
                                      ? QStringLiteral("#f87171")
                                      : QStringLiteral("#4ade80");
        const QString hwColor = host.encHw ? QStringLiteral("#4ade80") : QStringLiteral("#fbbf24");
        const QString bitrateInfo =
            (host.abrKbps > 0 && host.abrKbps != host.targetKbps)
                ? I18n::tr("ABR %1 / 目标 %2 kbps").arg(host.abrKbps).arg(host.targetKbps)
                : QStringLiteral("%1kbps").arg(host.targetKbps);
        m_hostCard->setText(I18n::tr("<b style='color:#4ade80'>被控端 (采集 / 编码 / 发送)</b> &nbsp; "
            "<span style='color:%1'>%2</span> · %3 · %4x%5 (目标 %6fps, %7)<br>"
            "采集：<b>%8 fps</b> (静帧=%9, 耗时 %10/%11 ms) &nbsp;|&nbsp; "
            "编码：<b>%12 fps</b> (耗时 %13/%14 ms, IDR=%15)<br>"
            "发送：<b>%16 fps</b> (%17 kbps, IPC写 %18/%19 ms)<br>"
            "背压等待：%20 ms (超时 %21 次) &nbsp;|&nbsp; "
            "<b style='color:%22'>被控端丢帧=%23</b> (满=%24, 超时=%25, 等IDR=%26, 编码跳过=%27)")
            .arg(hwColor,
                 host.encHw ? I18n::tr("硬编") : I18n::tr("软编(CPU)"),
                 host.encCodec)
            .arg(host.width)
            .arg(host.height)
            .arg(host.targetFps)
            .arg(bitrateInfo)
            .arg(host.capFps, 0, 'f', 1)
            .arg(host.capIdle)
            .arg(host.capAvgMs, 0, 'f', 1)
            .arg(host.capMaxMs, 0, 'f', 1)
            .arg(host.encFps, 0, 'f', 1)
            .arg(host.encAvgMs, 0, 'f', 1)
            .arg(host.encMaxMs, 0, 'f', 1)
            .arg(host.encIdr)
            .arg(host.txFps, 0, 'f', 1)
            .arg(qRound(host.txKbps))
            .arg(host.ipcAvgMs, 0, 'f', 1)
            .arg(host.ipcMaxMs, 0, 'f', 1)
            .arg(host.qWaitMs)
            .arg(host.qWaitTimeout)
            .arg(dropColor)
            .arg(host.qDrop)
            .arg(host.qDropFull)
            .arg(host.qDropAge)
            .arg(host.qDropIdr)
            .arg(host.encSkip));
    }
}

void DebugDialog::copyAllLogs() {
    QApplication::clipboard()->setText(DebugLog::instance()->dumpAllText());
    m_statusLabel->setText(I18n::tr("已复制全部日志到剪贴板（%1 条）")
                               .arg(DebugLog::instance()->entryCount()));
}

void DebugDialog::exportLogs() {
    QString dir = QStandardPaths::writableLocation(QStandardPaths::DesktopLocation);
    if (dir.isEmpty())
        dir = QDir::homePath();
    const QString defaultPath =
        QDir(dir).filePath(QStringLiteral("NyaDesk_debug_%1.log")
                               .arg(QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd_HHmmss"))));
    const QString path = FramelessDialog::chooseSaveFile(
        this, QT_TRANSLATE_NOOP("NyaDesk", "导出调试日志"), defaultPath,
        QStringLiteral("Log Files (*.log *.txt)"));
    if (path.isEmpty())
        return;
    QFile file(path);
    if (file.open(QIODevice::WriteOnly | QIODevice::Truncate | QIODevice::Text)) {
        QTextStream out(&file);
        out << DebugLog::instance()->dumpAllText();
        m_statusLabel->setText(I18n::tr("日志已导出：%1").arg(path));
    } else {
        m_statusLabel->setText(I18n::tr("导出失败：%1").arg(file.errorString()));
    }
}
