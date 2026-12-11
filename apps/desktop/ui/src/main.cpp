#include <QApplication>
#include <QDir>
#include <QFont>
#include <QFontDatabase>
#include <QIcon>
#include <QSurfaceFormat>
#include <QSysInfo>

#include "debuglog.h"
#include "mainwindow.h"
#include "preferences.h"

namespace {

void loadBundledFonts() {
    const QString appDir = QCoreApplication::applicationDirPath();
    const QStringList searchDirs{
        QDir(appDir).filePath(QStringLiteral("fonts")),
        // A macOS bundle cannot keep fonts beside the executable: every file in
        // Contents/MacOS is a nested code object to codesign, which refuses to
        // seal a .ttf there. The packager therefore installs them as resources.
        QDir(appDir).filePath(QStringLiteral("../Resources/fonts")),
        QDir(appDir).filePath(QStringLiteral("../../../ui/assets/fonts")),
    };
    QString primaryFamily;
    for (const QString &dirPath : searchDirs) {
        QDir dir(dirPath);
        if (!dir.exists())
            continue;
        const QStringList files = dir.entryList({QStringLiteral("*.ttf"), QStringLiteral("*.otf")},
                                                QDir::Files, QDir::Name);
        for (const QString &file : files) {
            const int id = QFontDatabase::addApplicationFont(dir.filePath(file));
            if (id >= 0 && primaryFamily.isEmpty()) {
                const QStringList families = QFontDatabase::applicationFontFamilies(id);
                if (!families.isEmpty())
                    primaryFamily = families.first();
            }
        }
        if (!primaryFamily.isEmpty())
            break;
    }
    if (!primaryFamily.isEmpty()) {
        QFont font(primaryFamily);
        font.setPixelSize(13);
        font.setStyleStrategy(QFont::PreferAntialias);
        QApplication::setFont(font);
    }
}

} // namespace

int main(int argc, char **argv) {
    DebugLog::installQtHandler();
    DebugLog::installCrashHandler();
    // Default swapInterval=0 unlocks 90/144fps rendering and eliminates +1 frame
    // VSync display latency; users can toggle VSync dynamically in ControlCenter.
    QSurfaceFormat glFmt = QSurfaceFormat::defaultFormat();
    glFmt.setSwapInterval(0);
    QSurfaceFormat::setDefaultFormat(glFmt);
    QApplication app(argc, argv);
    app.setQuitOnLastWindowClosed(false); // Main window can be hidden in the tray.
    app.setOrganizationName(QStringLiteral("NyaDesk"));
    app.setApplicationName(QStringLiteral("NyaDesk"));
    app.setApplicationVersion(QStringLiteral(NYADESK_VERSION));
    DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                                 QStringLiteral("NyaDesk v%1 started").arg(QStringLiteral(NYADESK_VERSION)));
    DebugLog::instance()->append(QStringLiteral("UI"), QStringLiteral("INFO"),
                                 QStringLiteral("Logs: %1").arg(DebugLog::logDirectory()));
    // Starts the heartbeat thread and reports a previous run that never shut
    // down. Must run after the first lines are logged so the very first
    // heartbeat already carries the startup context.
    DebugLog::instance()->startCrashBlackBox();
    DebugLog::instance()->append(
        QStringLiteral("UI"), QStringLiteral("INFO"),
        QStringLiteral("System: %1 (%2), exe: %3")
            .arg(QSysInfo::prettyProductName(), QSysInfo::currentCpuArchitecture(),
                 QCoreApplication::applicationFilePath()));
    loadBundledFonts();
    app.setWindowIcon(QIcon(QStringLiteral(":/nyadesk.png")));
    Preferences::instance();

    MainWindow window;
    window.show();

    return app.exec();
}
