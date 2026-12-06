#include <QApplication>
#include <QIcon>

#include "appstyle.h"
#include "mainwindow.h"

int main(int argc, char **argv) {
    QApplication app(argc, argv);
    app.setOrganizationName(QStringLiteral("NyaDesk"));
    app.setApplicationName(QStringLiteral("NyaDesk"));
    app.setApplicationVersion(QStringLiteral("0.1.0"));
    app.setWindowIcon(QIcon(QStringLiteral(":/nyadesk.png")));
    app.setStyleSheet(AppStyle::styleSheet());

    MainWindow window;
    window.show();

    return app.exec();
}
