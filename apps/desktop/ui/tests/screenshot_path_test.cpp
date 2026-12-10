#include "screenshot_path.h"

#include <QColor>
#include <QFileInfo>
#include <QImage>
#include <QTemporaryDir>
#include <QtTest>

#include <future>

class ScreenshotPathTest : public QObject {
    Q_OBJECT

private slots:
    void concurrentAllocationsKeepBothImages() {
        QTemporaryDir directory;
        QVERIFY(directory.isValid());

        const QDateTime timestamp =
            QDateTime::fromString(QStringLiteral("20261209_123456"),
                                  QStringLiteral("yyyyMMdd_HHmmss"));
        QVERIFY(timestamp.isValid());

        auto allocatePath = [&directory, &timestamp] {
            return allocateScreenshotPath(directory.path(), timestamp);
        };
        auto firstAllocation = std::async(std::launch::async, allocatePath);
        auto secondAllocation = std::async(std::launch::async, allocatePath);
        const QString firstPath = firstAllocation.get();
        const QString secondPath = secondAllocation.get();

        QVERIFY(firstPath != secondPath);
        QVERIFY(firstPath.contains(QStringLiteral("NyaDesk_20261209_123456_")));
        QVERIFY(secondPath.contains(QStringLiteral("NyaDesk_20261209_123456_")));
        QVERIFY(!QFileInfo::exists(firstPath));
        QVERIFY(!QFileInfo::exists(secondPath));

        QImage firstImage(8, 8, QImage::Format_ARGB32);
        firstImage.fill(Qt::red);
        QImage secondImage(8, 8, QImage::Format_ARGB32);
        secondImage.fill(Qt::blue);
        QVERIFY(firstImage.save(firstPath));
        QVERIFY(secondImage.save(secondPath));

        const QImage reopenedFirst(firstPath);
        const QImage reopenedSecond(secondPath);
        QVERIFY(!reopenedFirst.isNull());
        QVERIFY(!reopenedSecond.isNull());
        QCOMPARE(reopenedFirst.pixelColor(0, 0), QColor(Qt::red));
        QCOMPARE(reopenedSecond.pixelColor(0, 0), QColor(Qt::blue));
    }
};

QTEST_APPLESS_MAIN(ScreenshotPathTest)
#include "screenshot_path_test.moc"
