#include "preferences.h"

#include <QApplication>
#include <QEvent>
#include <QLibraryInfo>
#include <QLocale>
#include <QPalette>
#include <QSettings>
#include <QStyleHints>
#include <QTimer>

#include "appstyle.h"

namespace {
QString languageChoice(const QString &value) {
    return value == QLatin1String("zh_CN") || value == QLatin1String("zh_TW") ||
                   value == QLatin1String("en") || value == QLatin1String("ja")
               ? value : QStringLiteral("system");
}

QString themeChoice(const QString &value) {
    return value == QLatin1String("light") || value == QLatin1String("dark")
               ? value : QStringLiteral("system");
}

QString systemLanguage() {
    for (const auto &tag : QLocale::system().uiLanguages()) {
        const QLocale locale(tag);
        switch (locale.language()) {
        case QLocale::Chinese:
            return locale.script() == QLocale::TraditionalHanScript ? QStringLiteral("zh_TW")
                                                                    : QStringLiteral("zh_CN");
        case QLocale::Japanese:
            return QStringLiteral("ja");
        case QLocale::English:
            return QStringLiteral("en");
        default:
            break;
        }
    }
    return QStringLiteral("en");
}
}

Preferences *Preferences::instance() {
    static auto *prefs = new Preferences(qApp);
    return prefs;
}

Preferences::Preferences(QObject *parent) : QObject(parent) {
    const QSettings settings;
    m_language = languageChoice(settings.value(QStringLiteral("settings/language")).toString());
    m_theme = themeChoice(settings.value(QStringLiteral("settings/theme")).toString());
    qApp->installEventFilter(this);
#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
    // Qt updates the system palette after emitting this signal.
    connect(qApp->styleHints(), &QStyleHints::colorSchemeChanged, this, [this] {
        QTimer::singleShot(0, this, &Preferences::applyTheme);
    });
#endif
    applyLanguage();
    applyTheme();
}

void Preferences::setLanguage(const QString &language) {
    const auto choice = languageChoice(language);
    if (choice == m_language)
        return;
    m_language = choice;
    QSettings().setValue(QStringLiteral("settings/language"), choice);
    applyLanguage();
}

void Preferences::setTheme(const QString &theme) {
    const auto choice = themeChoice(theme);
    if (choice == m_theme)
        return;
    m_theme = choice;
    QSettings().setValue(QStringLiteral("settings/theme"), choice);
    applyTheme();
}

void Preferences::applyLanguage() {
    const auto language = m_language == QLatin1String("system") ? systemLanguage() : m_language;
    if (language == m_activeLanguage)
        return;
    m_activeLanguage = language;
    qApp->removeTranslator(&m_translator);
    qApp->removeTranslator(&m_qtTranslator);
    if (language != QLatin1String("en")) {
        const auto qtCatalog = QStringLiteral("qtbase_%1.qm").arg(language);
        if (m_qtTranslator.load(qtCatalog, QStringLiteral(":/i18n")) ||
            m_qtTranslator.load(qtCatalog, QLibraryInfo::path(QLibraryInfo::TranslationsPath)))
            qApp->installTranslator(&m_qtTranslator);
    }
    if (language != QLatin1String("zh_CN") &&
        m_translator.load(QStringLiteral(":/i18n/nyadesk_%1.qm").arg(language)))
        qApp->installTranslator(&m_translator);
    emit languageChanged();
}

void Preferences::applyTheme() {
    bool systemDark = qApp->palette().color(QPalette::Window).lightness() < 128;
#if QT_VERSION >= QT_VERSION_CHECK(6, 5, 0)
    const auto scheme = qApp->styleHints()->colorScheme();
    if (scheme != Qt::ColorScheme::Unknown)
        systemDark = scheme == Qt::ColorScheme::Dark;
#endif
    const bool dark = m_theme == QLatin1String("dark") ||
                      (m_theme == QLatin1String("system") && systemDark);
    if (m_themeApplied && m_dark == dark)
        return;
    m_dark = dark;
    m_themeApplied = true;
    AppStyle::apply(dark);
    emit themeChanged();
}

bool Preferences::eventFilter(QObject *object, QEvent *event) {
    if (event->type() == QEvent::LocaleChange && m_language == QLatin1String("system"))
        QTimer::singleShot(0, this, &Preferences::applyLanguage);
    return QObject::eventFilter(object, event);
}
