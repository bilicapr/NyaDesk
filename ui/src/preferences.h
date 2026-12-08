#pragma once

#include <QCoreApplication>
#include <QObject>
#include <QString>
#include <QTranslator>

#include <utility>

class QWidget;

class Preferences final : public QObject {
    Q_OBJECT

public:
    static Preferences *instance();

    QString language() const { return m_language; }
    QString theme() const { return m_theme; }
    bool dark() const { return m_dark; }
    void setLanguage(const QString &language);
    void setTheme(const QString &theme);

signals:
    void languageChanged();
    void themeChanged();

protected:
    bool eventFilter(QObject *object, QEvent *event) override;

private:
    explicit Preferences(QObject *parent);
    void applyLanguage();
    void applyTheme();

    QTranslator m_translator;
    QTranslator m_qtTranslator;
    QString m_language;
    QString m_activeLanguage;
    QString m_theme;
    bool m_dark = false;
    bool m_themeApplied = false;
};

// A single catalog context for shared UI strings. Qt's lupdate recognizes this.
struct I18n {
    Q_DECLARE_TR_FUNCTIONS(NyaDesk)

public:

// Bind a static caption without rebuilding a window or discarding edited values.
// Use text() for dynamic messages, or update() to recompute a stateful caption.
template <typename Fn>
static void update(QObject *owner, Fn fn) {
    fn();
    QObject::connect(Preferences::instance(), &Preferences::languageChanged, owner, std::move(fn));
}

template <typename T, typename Base>
static void bind(T *widget, void (Base::*setter)(const QString &), const char *source) {
    update(widget, [widget, setter, source] { (widget->*setter)(tr(source)); });
}

template <typename T, typename Parent>
static T *make(const char *source, Parent *parent) {
    auto *widget = new T(parent);
    bind(widget, &T::setText, source);
    return widget;
}
};
