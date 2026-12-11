#pragma once

#include "framelessdialog.h"

#include <atomic>
#include <condition_variable>
#include <deque>
#include <mutex>
#include <thread>

#include <QDateTime>
#include <QJsonObject>
#include <QMutex>
#include <QObject>
#include <QPointer>
#include <QString>
#include <QVector>

class QCheckBox;
class QFile;
class QLabel;
class QLineEdit;
class QPlainTextEdit;
class QPushButton;

struct DebugEntry {
    QString time;
    QString source; // "UI", "NET", "HOST", "REMOTE", "PERF"
    QString level;  // "DEBUG", "INFO", "WARN", "ERR"
    QString message;

    QString formatted() const;
};

struct UiPerfSnapshot {
    bool valid = false;
    double rxFps = 0.0;
    double decFps = 0.0;
    double lossPct = 0.0;
    quint64 lostFrames = 0;
    quint64 rxFrames = 0;
    quint64 idrCount = 0;
    double kbps = 0.0;
    double avgFrameKb = 0.0;
    double rttMs = -1.0;
    double decAvgMs = 0.0;
    double decMaxMs = 0.0;
    quint64 decFailCount = 0;
    int queueLen = 0;
    quint64 dropKfCount = 0;
    quint64 dropOvfCount = 0;
    quint64 dropIdrCount = 0; // 等 IDR 期间丢弃（参考链已断，非真实溢出）
    bool hwDecode = false;
    QString codec;
    QString resolution;
    QString remoteAddr;
};

struct HostPerfSnapshot {
    bool valid = false;
    double capFps = 0.0;
    quint64 capIdle = 0;
    double capAvgMs = 0.0;
    double capMaxMs = 0.0;
    double encFps = 0.0;
    quint64 encSkip = 0;
    quint64 encIdr = 0;
    double encAvgMs = 0.0;
    double encMaxMs = 0.0;
    bool encHw = false;
    QString encCodec;
    int width = 0;
    int height = 0;
    int targetFps = 0;
    int targetKbps = 0;
    int abrKbps = 0;
    double txFps = 0.0;
    double txKbps = 0.0;
    quint64 qWaitMs = 0;
    quint64 qWaitTimeout = 0;
    quint64 qDrop = 0;
    quint64 qDropFull = 0;
    quint64 qDropAge = 0;
    quint64 qDropIdr = 0;
    int qPending = 0;
    double ipcAvgMs = 0.0;
    double ipcMaxMs = 0.0;
    quint64 lastSeq = 0;
};

class DebugLog : public QObject {
    Q_OBJECT

public:
    static DebugLog *instance();
    static void installQtHandler();
    static void installCrashHandler();
    // %APPDATA%\NyaDesk\logs on Windows, the same folder the daemons use
    // for settings.json / device.json.
    static QString logDirectory();
    static void showDialog(QWidget *parent = nullptr, const QString &sessionId = {});

    // Crash black box. A crash is a single instant: by the time the process is
    // gone the QMessageHandler path may never run, and a kill from outside (GPU
    // driver reset, OOM, TerminateProcess) skips the SEH handler entirely. So a
    // background thread keeps rewriting heartbeat.txt with the log tail and the
    // process health every couple of seconds; startCrashBlackBox() reports a
    // previous run that never reached markCleanExit().
    void startCrashBlackBox();
    void markCleanExit();
    static QString heartbeatPath();
    static QString crashReportPath(const QString &suffix = {});

    void append(const QString &source, const QString &level, const QString &message);
    void appendProcessOutput(const QString &source, const QByteArray &chunk);
    void updateUiPerf(const QString &sessionId, const UiPerfSnapshot &snap);
    void updateHostPerf(const QString &sessionId, const QJsonObject &data);
    void removeSessionPerf(const QString &sessionId);

    QVector<DebugEntry> entries() const;
    int entryCount() const;
    UiPerfSnapshot uiPerf(const QString &sessionId) const;
    HostPerfSnapshot hostPerf(const QString &sessionId) const;
    QString dumpAllText() const;
    void clear();

signals:
    void entryAdded(const DebugEntry &entry);
    void cleared();
    void perfUpdated();
    void forceIdrRequested(QWidget *owner);

private:
    explicit DebugLog(QObject *parent = nullptr);
    static QString stripAnsi(const QString &s);
    static QString detectLevel(const QString &line);
    // The *Locked helpers are called with m_mutex held. Logs rotate at 5 MiB
    // and only the ten newest files are kept.
    void writeLogFileLocked(const DebugEntry &entry);
    bool openLogFileLocked();
    void pruneLogFilesLocked();
    // Called with m_mutex held: renders the tail of the log plus the live
    // counters a crash report needs.
    QString heartbeatTextLocked() const;
    void runBlackBox();
    static void writeHeartbeatFile(const QString &text);

    mutable QMutex m_mutex;
    std::deque<DebugEntry> m_entries;
    QHash<QString, QString> m_lineBuffers;
    QHash<QString, UiPerfSnapshot> m_uiPerf;
    QHash<QString, HostPerfSnapshot> m_hostPerf;
    QString m_recentPerfSession;
    QPointer<class DebugDialog> m_dialog;
    QFile *m_logFile = nullptr;
    QString m_logFilePath;
    qint64 m_logFileSize = 0;
    QString m_sessionStartStamp;
    std::thread m_blackBoxThread;
    std::atomic<bool> m_blackBoxStop{false};
    bool m_blackBoxStarted = false;
    std::mutex m_blackBoxWaitMutex;
    std::condition_variable m_blackBoxWait;
};

class DebugDialog : public FramelessDialog {
    Q_OBJECT

public:
    explicit DebugDialog(QWidget *parent, const QString &sessionId);

private:
    void rebuildLogView();
    void appendSingleEntry(const DebugEntry &entry);
    bool matchesFilter(const DebugEntry &entry) const;
    void refreshPerfCards();
    void copyAllLogs();
    void exportLogs();
    QString formatEntryHtml(const DebugEntry &entry) const;

    QLabel *m_uiCard = nullptr;
    QLabel *m_hostCard = nullptr;
    QLineEdit *m_searchEdit = nullptr;
    QCheckBox *m_autoScroll = nullptr;
    QPlainTextEdit *m_view = nullptr;
    QLabel *m_statusLabel = nullptr;
    QVector<QPushButton *> m_filterButtons;
    QString m_sessionId;
    QString m_activeFilter = QStringLiteral("ALL");
    int m_displayedCount = 0;
};
