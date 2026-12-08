#include "preferences.h"
#include "processmanager.h"

#include <QCoreApplication>
#include <QDir>
#include <QFileInfo>
#include <QProcessEnvironment>

#include "debuglog.h"

#ifdef Q_OS_WIN
#include <windows.h>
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
    // Development layout: prefer release binaries when available, then debug.
    candidates << QDir(appDir).filePath(QStringLiteral("../../../target/release/") + name);
    candidates << QDir(appDir).filePath(QStringLiteral("../../../../target/release/") + name);
    candidates << QDir(appDir).filePath(QStringLiteral("../../../target/debug/") + name);
    candidates << QDir(appDir).filePath(QStringLiteral("../../../../target/debug/") + name);
    for (const QString &candidate : candidates) {
        if (QFileInfo(candidate).isFile())
            return QFileInfo(candidate).absoluteFilePath();
    }
    return {};
}

void ProcessManager::hideConsoleWindow(QProcess::CreateProcessArguments *args) {
#ifdef Q_OS_WIN
    args->flags |= CREATE_NO_WINDOW;
#else
    Q_UNUSED(args);
#endif
}

bool ProcessManager::start(const QString &profile) {
    const QString net = findExecutable(QStringLiteral("nyadesk-net.exe"));
    if (net.isEmpty()) {
        m_lastError = I18n::tr("未找到 nyadesk-net.exe");
        return false;
    }

    // The helper executables live in bin/ while the Qt runtime and FFmpeg
    // DLLs sit at the install root: expose that root on PATH for the loader.
    const QString appDir = QCoreApplication::applicationDirPath();
    QProcessEnvironment environment = QProcessEnvironment::systemEnvironment();
    environment.insert(QStringLiteral("PATH"),
                       appDir + QLatin1Char(';') +
                           environment.value(QStringLiteral("PATH")));

    m_net = new QProcess(this);
    m_net->setProcessChannelMode(QProcess::MergedChannels);
    m_net->setProcessEnvironment(environment);
    m_net->setProgram(net);
    // Full diagnostic logging: the daemon's detailed transport trace is what
    // makes a failed hole punch explainable after the fact.
    m_net->setArguments({QStringLiteral("--profile"), profile, QStringLiteral("--log-level"),
                         QStringLiteral("debug")});
    m_net->setCreateProcessArgumentsModifier(&ProcessManager::hideConsoleWindow);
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

    const QString host = findExecutable(QStringLiteral("nyadesk-host.exe"));
    if (!host.isEmpty()) {
        m_host = new QProcess(this);
        m_host->setProcessChannelMode(QProcess::MergedChannels);
        m_host->setProcessEnvironment(environment);
        m_host->setProgram(host);
        // No --auto-accept / --mode here: the host follows the UI policy
        // forwarded by the daemon (allow remote assistance / keyboard).
        m_host->setArguments({QStringLiteral("--profile"), profile,
                              QStringLiteral("--log-level"), QStringLiteral("debug")});
        m_host->setCreateProcessArgumentsModifier(&ProcessManager::hideConsoleWindow);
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

    if (!m_net->waitForStarted(1500)) {
        m_lastError = I18n::tr("启动 nyadesk-net 失败：%1").arg(m_net->errorString());
        stop();
        return false;
    }
    m_managed = true;
    return true;
}

void ProcessManager::stop() {
    for (QProcess **slot : {&m_host, &m_net}) {
        QProcess *process = *slot;
        if (!process)
            continue;
        process->disconnect(this);
        process->kill();
        process->waitForFinished(2000);
        process->deleteLater();
        *slot = nullptr;
    }
    m_managed = false;
}
