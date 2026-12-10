#include "preferences.h"
#include "processmanager.h"

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QProcessEnvironment>

#include "debuglog.h"

namespace {
QString helperName(const QString &base) {
#ifdef Q_OS_WIN
    return base + QStringLiteral(".exe");
#else
    return base;
#endif
}
} // namespace

#ifdef Q_OS_WIN
#include <windows.h>

namespace {
// The create-process modifier below bypasses Qt's own job setup, so Windows
// will not reap the helpers if the UI crashes. Put both in one kill-on-close
// job; the kernel then terminates them when the last handle goes away.
HANDLE killOnCloseJob() {
    static HANDLE job = [] {
        HANDLE handle = CreateJobObjectW(nullptr, nullptr);
        if (!handle)
            return static_cast<HANDLE>(nullptr);
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION info{};
        info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!SetInformationJobObject(handle, JobObjectExtendedLimitInformation, &info,
                                     sizeof(info))) {
            CloseHandle(handle);
            return static_cast<HANDLE>(nullptr);
        }
        return handle;
    }();
    return job;
}

void joinKillJob(QProcess *process) {
    if (!process || process->state() == QProcess::NotRunning)
        return;
    HANDLE job = killOnCloseJob();
    if (!job)
        return;
    HANDLE handle = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE, FALSE,
                                static_cast<DWORD>(process->processId()));
    if (!handle)
        return;
    AssignProcessToJobObject(job, handle);
    CloseHandle(handle);
}
} // namespace
#endif

ProcessManager::ProcessManager(QObject *parent) : QObject(parent) {}
ProcessManager::~ProcessManager() { stop(); }

QString ProcessManager::findExecutable(const QString &name) {
    QStringList candidates;
    const QString override = qEnvironmentVariable("NYADESK_BIN_DIR");
    if (!override.isEmpty())
        candidates << QDir(override).filePath(name);
    const QString appDir = QCoreApplication::applicationDirPath();
    // Installed layout keeps helper executables under bin\ next to the UI.
    candidates << QDir(appDir).filePath(QStringLiteral("bin/") + name);
    candidates << QDir(appDir).filePath(name);
#ifdef Q_OS_WIN
    // Keep the legacy Windows development layout. Unix builds use the sibling
    // bin/ directory or NYADESK_BIN_DIR (also works with out-of-tree builds).
    for (const QString &config : {QStringLiteral("release"), QStringLiteral("debug")}) {
        candidates << QDir(appDir).filePath(QStringLiteral("../../../target/") + config + QLatin1Char('/') + name);
        candidates << QDir(appDir).filePath(QStringLiteral("../../../../target/") + config + QLatin1Char('/') + name);
    }
#endif
    for (const QString &candidate : candidates) {
        const QFileInfo file(candidate);
        if (file.isFile() && file.isExecutable())
            return file.absoluteFilePath();
    }
    return {};
}

#ifdef Q_OS_WIN
void ProcessManager::hideConsoleWindow(QProcess::CreateProcessArguments *args) {
    args->flags |= CREATE_NO_WINDOW;
}
#endif

bool ProcessManager::start(const QString &profile) {
    const QString netName = helperName(QStringLiteral("nyadesk-net"));
    const QString net = findExecutable(netName);
    if (net.isEmpty()) {
        m_lastError = I18n::tr("未找到 %1").arg(netName);
        return false;
    }

    QProcessEnvironment environment = QProcessEnvironment::systemEnvironment();
    // The daemon verifies local IPC peers by image path; tell it exactly which
    // UI executable spawned it so development layouts (build/ui/<config> vs
    // target/<profile>) authenticate as well as the installed layout.
    environment.insert(QStringLiteral("NYADESK_UI_EXE"),
                       QFileInfo(QCoreApplication::applicationFilePath()).canonicalFilePath());
#ifdef Q_OS_WIN
    // Helpers live in bin/ while the app-local FFmpeg DLLs sit at the install root.
    environment.insert(QStringLiteral("PATH"),
                       QCoreApplication::applicationDirPath() + QDir::listSeparator() +
                           environment.value(QStringLiteral("PATH")));
#endif

    m_net = new QProcess(this);
    m_net->setProcessChannelMode(QProcess::MergedChannels);
    m_net->setProcessEnvironment(environment);
    m_net->setProgram(net);
    // Full diagnostic logging: the daemon's detailed transport trace is what
    // makes a failed hole punch explainable after the fact.
    m_net->setArguments({QStringLiteral("--profile"), profile, QStringLiteral("--log-level"),
                         QStringLiteral("debug")});
#ifdef Q_OS_WIN
    m_net->setCreateProcessArgumentsModifier(&ProcessManager::hideConsoleWindow);
#endif
    connect(m_net, &QProcess::readyReadStandardOutput, this, [this] {
        if (m_net)
            DebugLog::instance()->appendProcessOutput(QStringLiteral("NET"), m_net->readAllStandardOutput());
    });
    connect(m_net, qOverload<int, QProcess::ExitStatus>(&QProcess::finished), this,
            [](int code, QProcess::ExitStatus status) {
                DebugLog::instance()->append(
                    QStringLiteral("NET"), QStringLiteral("WARN"),
                    QStringLiteral("nyadesk-net exited (code=%1, status=%2)").arg(code).arg(int(status)));
            });
    DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                                 QStringLiteral("Starting nyadesk-net: %1").arg(net));
    m_net->start();

#if defined(Q_OS_WIN) || defined(Q_OS_LINUX) || defined(Q_OS_MACOS)
    // Development builds can omit the helper and remain controller-only.
    const QString host = findExecutable(helperName(QStringLiteral("nyadesk-host")));
    if (!host.isEmpty()) {
        m_host = new QProcess(this);
        m_host->setProcessChannelMode(QProcess::MergedChannels);
        m_host->setProcessEnvironment(environment);
        m_host->setProgram(host);
        // No --auto-accept / --mode here: the host follows the UI policy
        // forwarded by the daemon (allow remote assistance / keyboard).
        m_host->setArguments({QStringLiteral("--profile"), profile,
                              QStringLiteral("--log-level"), QStringLiteral("debug")});
#ifdef Q_OS_WIN
        m_host->setCreateProcessArgumentsModifier(&ProcessManager::hideConsoleWindow);
#endif
        connect(m_host, &QProcess::readyReadStandardOutput, this, [this] {
            if (m_host)
                DebugLog::instance()->appendProcessOutput(QStringLiteral("HOST"), m_host->readAllStandardOutput());
        });
        connect(m_host, qOverload<int, QProcess::ExitStatus>(&QProcess::finished), this,
                [](int code, QProcess::ExitStatus status) {
                    DebugLog::instance()->append(
                        QStringLiteral("HOST"), QStringLiteral("WARN"),
                        QStringLiteral("nyadesk-host exited (code=%1, status=%2)").arg(code).arg(int(status)));
                });
        DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                                     QStringLiteral("Starting nyadesk-host: %1").arg(host));
        m_host->start();
    }
#endif

    if (!m_net->waitForStarted(1500)) {
        m_lastError = I18n::tr("启动 nyadesk-net 失败：%1").arg(m_net->errorString());
        stop();
        return false;
    }
#ifdef Q_OS_WIN
    joinKillJob(m_net);
    if (m_host && m_host->waitForStarted(1500))
        joinKillJob(m_host);
#endif
    m_managed = true;
    return true;
}

void ProcessManager::stop() {
    for (QProcess **slot : {&m_host, &m_net}) {
        QProcess *process = *slot;
        if (!process)
            continue;
        process->disconnect(this);
#ifndef Q_OS_WIN
        if (process->state() != QProcess::NotRunning)
            process->terminate(); // Let the daemon unlink its Unix sockets.
        if (process->state() != QProcess::NotRunning && !process->waitForFinished(1500)) {
            process->kill();
            process->waitForFinished(2000);
        }
#else
        process->kill();
        // TerminateProcess is immediate; a long wait only delays app exit when
        // a helper is wedged. The quit watchdog covers the rest.
        process->waitForFinished(1000);
#endif
        process->deleteLater();
        *slot = nullptr;
    }
    m_managed = false;
}
