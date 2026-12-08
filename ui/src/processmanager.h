#pragma once

#include <QObject>
#include <QProcess>
#include <QString>

// Owns the nyadesk-net (and nyadesk-host) child processes so the installed
// app is usable without a terminal: the UI starts them before connecting and
// stops them on exit. If a daemon is already running (developer workflow or
// externally managed install), the UI attaches to it instead.
class ProcessManager : public QObject {
    Q_OBJECT

public:
    explicit ProcessManager(QObject *parent = nullptr);
    ~ProcessManager() override;

    // Starts the daemon and, on Windows, the desktop host if available.
    // Returns false when nyadesk-net is missing from the install layout.
    bool start(const QString &profile);
    void stop();
    bool managed() const { return m_managed; }

    QString lastError() const { return m_lastError; }

private:
    static QString findExecutable(const QString &name);
#ifdef Q_OS_WIN
    static void hideConsoleWindow(QProcess::CreateProcessArguments *args);
#endif

    QProcess *m_net = nullptr;
    QProcess *m_host = nullptr;
    bool m_managed = false;
    QString m_lastError;
};
