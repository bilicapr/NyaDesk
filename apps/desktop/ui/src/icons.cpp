#include "icons.h"
#include "appstyle.h"

#include <QByteArray>
#include <QGuiApplication>
#include <QHash>
#include <QPainter>
#include <QRectF>
#include <QSvgRenderer>
#include <QtMath>

namespace Icons {

namespace {

qreal effectiveDpr() {
    qreal dpr = qGuiApp ? qGuiApp->devicePixelRatio() : 2.0;
    if (dpr < 2.0)
        dpr = 2.0;
    return dpr;
}

const QHash<QString, const char *> &svgBodies() {
    static const QHash<QString, const char *> kBodies = {
        {QStringLiteral("minimize"),
         "<line x1=\"5\" y1=\"12\" x2=\"19\" y2=\"12\"/>"},

        {QStringLiteral("maximize"),
         "<rect x=\"4\" y=\"4\" width=\"16\" height=\"16\" rx=\"2\"/>"},

        {QStringLiteral("restore"),
         "<rect x=\"4\" y=\"8\" width=\"12\" height=\"12\" rx=\"2\"/>"
         "<path d=\"M8 8V6a2 2 0 0 1 2-2h8a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2h-2\"/>"},

        {QStringLiteral("close"),
         "<line x1=\"6\" y1=\"6\" x2=\"18\" y2=\"18\"/>"
         "<line x1=\"18\" y1=\"6\" x2=\"6\" y2=\"18\"/>"},

        {QStringLiteral("monitor"),
         "<rect x=\"2\" y=\"3\" width=\"20\" height=\"14\" rx=\"2\"/>"
         "<line x1=\"8\" y1=\"21\" x2=\"16\" y2=\"21\"/>"
         "<line x1=\"12\" y1=\"17\" x2=\"12\" y2=\"21\"/>"},

        {QStringLiteral("link"),
         "<path d=\"M10 13a5 5 0 0 0 7.54.54l3-3a5 5 0 0 0-7.07-7.07l-1.72 1.71\"/>"
         "<path d=\"M14 11a5 5 0 0 0-7.54-.54l-3 3a5 5 0 0 0 7.07 7.07l1.71-1.71\"/>"},

        {QStringLiteral("bug"),
         "<path d=\"M8 2l1.88 1.88\"/>"
         "<path d=\"M14.12 3.88L16 2\"/>"
         "<path d=\"M9 7.13v-1a3 3 0 1 1 6 0v1\"/>"
         "<path d=\"M12 20c-3.3 0-6-2.7-6-6v-3a4 4 0 0 1 4-4h4a4 4 0 0 1 4 4v3c0 3.3-2.7 6-6 6\"/>"
         "<path d=\"M12 20v-9\"/>"
         "<path d=\"M6.53 9C4.6 8.8 3 7.1 3 5\"/>"
         "<path d=\"M6 13H2\"/>"
         "<path d=\"M3 21c0-2.1 1.7-3.9 3.8-4\"/>"
         "<path d=\"M20.97 5c0 2.1-1.6 3.8-3.5 4\"/>"
         "<path d=\"M22 13h-4\"/>"
         "<path d=\"M17.2 17c2.1.1 3.8 1.9 3.8 4\"/>"},

        {QStringLiteral("settings"),
         "<circle cx=\"12\" cy=\"12\" r=\"3\"/>"
         "<path d=\"M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06"
         "a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 0 1-4 0v-.09"
         "a1.65 1.65 0 0 0-1-1.51 1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06"
         "a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 0 1 0-4h.09"
         "a1.65 1.65 0 0 0 1.51-1 1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06"
         "a1.65 1.65 0 0 0 1.82.33H9a1.65 1.65 0 0 0 1-1.51V3a2 2 0 0 1 4 0v.09"
         "a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06"
         "a1.65 1.65 0 0 0-.33 1.82V9a1.65 1.65 0 0 0 1.51 1H21a2 2 0 0 1 0 4h-.09"
         "a1.65 1.65 0 0 0-1.51 1z\"/>"},

        {QStringLiteral("copy"),
         "<rect x=\"9\" y=\"9\" width=\"13\" height=\"13\" rx=\"2\"/>"
         "<path d=\"M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1\"/>"},

        {QStringLiteral("check"),
         "<polyline points=\"20 6 9 17 4 12\"/>"},

        {QStringLiteral("refresh"),
         "<path d=\"M21 12a9 9 0 0 0-9-9 9.75 9.75 0 0 0-6.74 2.74L3 8\"/>"
         "<path d=\"M3 3v5h5\"/>"
         "<path d=\"M3 12a9 9 0 0 0 9 9 9.75 9.75 0 0 0 6.74-2.74L21 16\"/>"
         "<path d=\"M16 16h5v5\"/>"},

        {QStringLiteral("shield"),
         "<path d=\"M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z\"/>"},

        {QStringLiteral("shield-alert"),
         "<path d=\"M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z\"/>"
         "<line x1=\"12\" y1=\"8\" x2=\"12\" y2=\"12.5\"/>"
         "<circle cx=\"12\" cy=\"16\" r=\"1\" fill=\"currentColor\" stroke=\"none\"/>"},

        {QStringLiteral("wifi"),
         "<path d=\"M5 12.55a11 11 0 0 1 14.08 0\"/>"
         "<path d=\"M1.42 9a16 16 0 0 1 21.16 0\"/>"
         "<path d=\"M8.53 16.11a6 6 0 0 1 6.95 0\"/>"
         "<circle cx=\"12\" cy=\"20\" r=\"1.1\" fill=\"currentColor\" stroke=\"none\"/>"},

        {QStringLiteral("wifi-off"),
         "<line x1=\"2\" y1=\"2\" x2=\"22\" y2=\"22\"/>"
         "<path d=\"M8.5 16.5a5 5 0 0 1 7 0\"/>"
         "<path d=\"M2 8.82a15 15 0 0 1 4.17-2.65\"/>"
         "<path d=\"M10.66 5c4.01-.36 8.14.9 11.34 3.76\"/>"
         "<path d=\"M16.85 11.25a10 10 0 0 1 2.22 1.68\"/>"
         "<path d=\"M5 13a10 10 0 0 1 5.24-2.76\"/>"
         "<circle cx=\"12\" cy=\"20\" r=\"1.1\" fill=\"currentColor\" stroke=\"none\"/>"},

        {QStringLiteral("loader"),
         "<path d=\"M21 12a9 9 0 1 1-6.219-8.56\"/>"},

        {QStringLiteral("trash"),
         "<polyline points=\"3 6 5 6 21 6\"/>"
         "<path d=\"M19 6l-1 14a2 2 0 0 1-2 2H8a2 2 0 0 1-2-2L5 6\"/>"
         "<path d=\"M10 11v6\"/>"
         "<path d=\"M14 11v6\"/>"
         "<path d=\"M9 6V4a1 1 0 0 1 1-1h4a1 1 0 0 1 1 1v2\"/>"},

        {QStringLiteral("x-circle"),
         "<circle cx=\"12\" cy=\"12\" r=\"10\"/>"
         "<line x1=\"15\" y1=\"9\" x2=\"9\" y2=\"15\"/>"
         "<line x1=\"9\" y1=\"9\" x2=\"15\" y2=\"15\"/>"},

        {QStringLiteral("plus"),
         "<line x1=\"12\" y1=\"5\" x2=\"12\" y2=\"19\"/>"
         "<line x1=\"5\" y1=\"12\" x2=\"19\" y2=\"12\"/>"},

        {QStringLiteral("volume-on"),
         "<polygon points=\"11 5 6 9 2 9 2 15 6 15 11 19 11 5\"/>"
         "<path d=\"M15.54 8.46a5 5 0 0 1 0 7.07\"/>"
         "<path d=\"M19.07 4.93a10 10 0 0 1 0 14.14\"/>"},

        {QStringLiteral("volume-off"),
         "<polygon points=\"11 5 6 9 2 9 2 15 6 15 11 19 11 5\"/>"
         "<line x1=\"22\" y1=\"9\" x2=\"16\" y2=\"15\"/>"
         "<line x1=\"16\" y1=\"9\" x2=\"22\" y2=\"15\"/>"},

        {QStringLiteral("sliders"),
         "<line x1=\"4\" y1=\"21\" x2=\"4\" y2=\"14\"/>"
         "<line x1=\"4\" y1=\"10\" x2=\"4\" y2=\"3\"/>"
         "<line x1=\"12\" y1=\"21\" x2=\"12\" y2=\"12\"/>"
         "<line x1=\"12\" y1=\"8\" x2=\"12\" y2=\"3\"/>"
         "<line x1=\"20\" y1=\"21\" x2=\"20\" y2=\"16\"/>"
         "<line x1=\"20\" y1=\"12\" x2=\"20\" y2=\"3\"/>"
         "<line x1=\"1\" y1=\"14\" x2=\"7\" y2=\"14\"/>"
         "<line x1=\"9\" y1=\"8\" x2=\"15\" y2=\"8\"/>"
         "<line x1=\"17\" y1=\"16\" x2=\"23\" y2=\"16\"/>"},

        {QStringLiteral("sparkles"),
         "<path d=\"M12 3l1.9 5.1L19 10l-5.1 1.9L12 17l-1.9-5.1L5 10l5.1-1.9L12 3z\"/>"
         "<path d=\"M19 15l.9 2.1L22 18l-2.1.9L19 21l-.9-2.1L16 18l2.1-.9L19 15z\"/>"},

        {QStringLiteral("layout"),
         "<rect x=\"3\" y=\"3\" width=\"18\" height=\"18\" rx=\"2\"/>"
         "<line x1=\"3\" y1=\"9\" x2=\"21\" y2=\"9\"/>"
         "<line x1=\"9\" y1=\"21\" x2=\"9\" y2=\"9\"/>"},

        {QStringLiteral("lock"),
         "<rect x=\"3\" y=\"11\" width=\"18\" height=\"11\" rx=\"2\"/>"
         "<path d=\"M7 11V7a5 5 0 0 1 10 0v4\"/>"},

        {QStringLiteral("eye-off"),
         "<path d=\"M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94\"/>"
         "<path d=\"M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19\"/>"
         "<path d=\"M14.12 14.12a3 3 0 1 1-4.24-4.24\"/>"
         "<line x1=\"2\" y1=\"2\" x2=\"22\" y2=\"22\"/>"},

        {QStringLiteral("eye-closed"),
         "<path d=\"M2 10c2.6 4.4 6.1 6.5 10 6.5s7.4-2.1 10-6.5\"/>"
         "<line x1=\"6.2\" y1=\"14.8\" x2=\"4.3\" y2=\"18\"/>"
         "<line x1=\"12\" y1=\"16.5\" x2=\"12\" y2=\"20\"/>"
         "<line x1=\"17.8\" y1=\"14.8\" x2=\"19.7\" y2=\"18\"/>"},

        {QStringLiteral("eye"),
         "<path d=\"M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z\"/>"
         "<circle cx=\"12\" cy=\"12\" r=\"3\"/>"},

        {QStringLiteral("chevron-down"),
         "<polyline points=\"6 9 12 15 18 9\"/>"},

        {QStringLiteral("star"),
         "<polygon points=\"12 2.5 14.95 8.48 21.55 9.44 16.77 14.09 17.9 20.66 12 17.56 6.1 20.66 7.23 14.09 2.45 9.44 9.05 8.48 12 2.5\"/>"},

        {QStringLiteral("star-filled"),
         "<polygon fill=\"currentColor\" points=\"12 2.5 14.95 8.48 21.55 9.44 16.77 14.09 17.9 20.66 12 17.56 6.1 20.66 7.23 14.09 2.45 9.44 9.05 8.48 12 2.5\"/>"},

        {QStringLiteral("bookmark-star"),
         "<path d=\"M5 3.5A1.5 1.5 0 0 1 6.5 2h11A1.5 1.5 0 0 1 19 3.5V21l-7-4-7 4V3.5z\"/>"
         "<polygon fill=\"currentColor\" stroke=\"none\" points=\"12 6.4 13.3 9.1 16.2 9.5 14.1 11.5 14.6 14.4 12 13 9.4 14.4 9.9 11.5 7.8 9.5 10.7 9.1 12 6.4\"/>"},

        {QStringLiteral("edit"),
         "<path d=\"M12 20h9\"/>"
         "<path d=\"M16.5 3.5a2.12 2.12 0 1 1 3 3L7 19l-4 1 1-4Z\"/>"},

        {QStringLiteral("win-grid"),
         "<rect x=\"3\" y=\"3\" width=\"8\" height=\"8\" rx=\"1.2\" fill=\"currentColor\" stroke=\"none\"/>"
         "<rect x=\"13\" y=\"3\" width=\"8\" height=\"8\" rx=\"1.2\" fill=\"currentColor\" stroke=\"none\"/>"
         "<rect x=\"3\" y=\"13\" width=\"8\" height=\"8\" rx=\"1.2\" fill=\"currentColor\" stroke=\"none\"/>"
         "<rect x=\"13\" y=\"13\" width=\"8\" height=\"8\" rx=\"1.2\" fill=\"currentColor\" stroke=\"none\"/>"},

        {QStringLiteral("monitor-check"),
         "<rect x=\"2.5\" y=\"3.5\" width=\"17\" height=\"13\" rx=\"2\"/>"
         "<line x1=\"7.5\" y1=\"20\" x2=\"14.5\" y2=\"20\"/>"
         "<line x1=\"11\" y1=\"16.5\" x2=\"11\" y2=\"20\"/>"
         "<circle cx=\"18\" cy=\"15\" r=\"4.2\" fill=\"#ffffff\" stroke=\"none\"/>"
         "<circle cx=\"18\" cy=\"15\" r=\"3.6\" fill=\"currentColor\" stroke=\"none\"/>"
         "<polyline points=\"16.3 15 17.5 16.2 19.8 13.8\" stroke=\"#ffffff\" stroke-width=\"1.8\"/>"},

        {QStringLiteral("monitor-sun"),
         "<rect x=\"2.5\" y=\"3.5\" width=\"17\" height=\"13\" rx=\"2\"/>"
         "<line x1=\"7.5\" y1=\"20\" x2=\"14.5\" y2=\"20\"/>"
         "<line x1=\"11\" y1=\"16.5\" x2=\"11\" y2=\"20\"/>"
         "<circle cx=\"18\" cy=\"14.8\" r=\"4.3\" fill=\"#ffffff\" stroke=\"none\"/>"
         "<circle cx=\"18\" cy=\"14.8\" r=\"2\" fill=\"currentColor\" stroke=\"none\"/>"
         "<line x1=\"18\" y1=\"10.8\" x2=\"18\" y2=\"11.6\" stroke-width=\"1.6\"/>"
         "<line x1=\"18\" y1=\"18\" x2=\"18\" y2=\"18.8\" stroke-width=\"1.6\"/>"
         "<line x1=\"14\" y1=\"14.8\" x2=\"14.8\" y2=\"14.8\" stroke-width=\"1.6\"/>"
         "<line x1=\"21.2\" y1=\"14.8\" x2=\"22\" y2=\"14.8\" stroke-width=\"1.6\"/>"},

        {QStringLiteral("folder-down"),
         "<path d=\"M22 12.5V8a2 2 0 0 0-2-2h-7.9a2 2 0 0 1-1.69-.9L9.6 3.9A2 2 0 0 0 7.93 3H4a2 2 0 0 0-2 2v13a2 2 0 0 0 2 2h7.5\"/>"
         "<circle cx=\"18\" cy=\"17.5\" r=\"4.2\" fill=\"#ffffff\" stroke=\"none\"/>"
         "<circle cx=\"18\" cy=\"17.5\" r=\"3.6\" fill=\"currentColor\" stroke=\"none\"/>"
         "<line x1=\"18\" y1=\"15.4\" x2=\"18\" y2=\"19.2\" stroke=\"#ffffff\" stroke-width=\"1.7\"/>"
         "<polyline points=\"16.4 17.8 18 19.4 19.6 17.8\" stroke=\"#ffffff\" stroke-width=\"1.7\"/>"},

        {QStringLiteral("folder"),
         "<path d=\"M22 19a2 2 0 0 1-2 2H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h5l2 3h9a2 2 0 0 1 2 2z\"/>"},

        {QStringLiteral("globe"),
         "<circle cx=\"12\" cy=\"12\" r=\"9.5\"/>"
         "<line x1=\"2.5\" y1=\"12\" x2=\"21.5\" y2=\"12\"/>"
         "<path d=\"M12 2.5a14.5 14.5 0 0 1 4 9.5 14.5 14.5 0 0 1-4 9.5 14.5 14.5 0 0 1-4-9.5 14.5 14.5 0 0 1 4-9.5z\"/>"},

        {QStringLiteral("keyboard"),
         "<rect x=\"2\" y=\"4\" width=\"20\" height=\"16\" rx=\"2\"/>"
         "<circle cx=\"6.5\" cy=\"8.5\" r=\"1\" fill=\"currentColor\" stroke=\"none\"/>"
         "<circle cx=\"10.2\" cy=\"8.5\" r=\"1\" fill=\"currentColor\" stroke=\"none\"/>"
         "<circle cx=\"13.8\" cy=\"8.5\" r=\"1\" fill=\"currentColor\" stroke=\"none\"/>"
         "<circle cx=\"17.5\" cy=\"8.5\" r=\"1\" fill=\"currentColor\" stroke=\"none\"/>"
         "<circle cx=\"6.5\" cy=\"12.2\" r=\"1\" fill=\"currentColor\" stroke=\"none\"/>"
         "<circle cx=\"10.2\" cy=\"12.2\" r=\"1\" fill=\"currentColor\" stroke=\"none\"/>"
         "<circle cx=\"13.8\" cy=\"12.2\" r=\"1\" fill=\"currentColor\" stroke=\"none\"/>"
         "<circle cx=\"17.5\" cy=\"12.2\" r=\"1\" fill=\"currentColor\" stroke=\"none\"/>"
         "<line x1=\"7\" y1=\"16\" x2=\"17\" y2=\"16\"/>"},

        {QStringLiteral("mouse"),
         "<rect x=\"6\" y=\"3\" width=\"12\" height=\"18\" rx=\"6\"/>"
         "<line x1=\"12\" y1=\"7\" x2=\"12\" y2=\"11\"/>"},

        {QStringLiteral("wrench"),
         "<path d=\"M14.7 6.3a1 1 0 0 0 0 1.4l1.6 1.6a1 1 0 0 0 1.4 0l3.77-3.77"
         "a6 6 0 0 1-7.94 7.94l-6.91 6.91a2.12 2.12 0 0 1-3-3l6.91-6.91"
         "a6 6 0 0 1 7.94-7.94l-3.76 3.76z\"/>"},

        {QStringLiteral("camera"),
         "<path d=\"M23 19a2 2 0 0 1-2 2H3a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h4l2-3h6l2 3h4a2 2 0 0 1 2 2z\"/>"
         "<circle cx=\"12\" cy=\"13\" r=\"4\"/>"},

        {QStringLiteral("more"),
         "<circle cx=\"5\" cy=\"12\" r=\"1.6\" fill=\"currentColor\" stroke=\"none\"/>"
         "<circle cx=\"12\" cy=\"12\" r=\"1.6\" fill=\"currentColor\" stroke=\"none\"/>"
         "<circle cx=\"19\" cy=\"12\" r=\"1.6\" fill=\"currentColor\" stroke=\"none\"/>"},

        {QStringLiteral("fullscreen"),
         "<polyline points=\"15 3 21 3 21 9\"/>"
         "<polyline points=\"9 21 3 21 3 15\"/>"
         "<line x1=\"21\" y1=\"3\" x2=\"14\" y2=\"10\"/>"
         "<line x1=\"3\" y1=\"21\" x2=\"10\" y2=\"14\"/>"},

        {QStringLiteral("exit-fullscreen"),
         "<polyline points=\"4 14 10 14 10 20\"/>"
         "<polyline points=\"20 10 14 10 14 4\"/>"
         "<line x1=\"14\" y1=\"10\" x2=\"21\" y2=\"3\"/>"
         "<line x1=\"3\" y1=\"21\" x2=\"10\" y2=\"14\"/>"},

        {QStringLiteral("log-out"),
         "<path d=\"M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4\"/>"
         "<polyline points=\"16 17 21 12 16 7\"/>"
         "<line x1=\"21\" y1=\"12\" x2=\"9\" y2=\"12\"/>"},

        {QStringLiteral("chevron-right"),
         "<polyline points=\"9 18 15 12 9 6\"/>"},

        {QStringLiteral("chevron-left"),
         "<polyline points=\"15 18 9 12 15 6\"/>"},

        {QStringLiteral("arrow-left"),
         "<line x1=\"19\" y1=\"12\" x2=\"5\" y2=\"12\"/>"
         "<polyline points=\"12 19 5 12 12 5\"/>"},

        {QStringLiteral("home"),
         "<path d=\"M3 10.5L12 3l9 7.5\"/>"
         "<path d=\"M5 9.5V21h14V9.5\"/>"
         "<path d=\"M10 21v-6h4v6\"/>"},

        {QStringLiteral("recents"),
         "<rect x=\"4\" y=\"5\" width=\"16\" height=\"14\" rx=\"2\"/>"
         "<rect x=\"7\" y=\"8\" width=\"5\" height=\"8\" rx=\"1\"/>"},

        {QStringLiteral("dot"),
         "<circle cx=\"12\" cy=\"12\" r=\"5\" fill=\"currentColor\" stroke=\"none\"/>"},

        {QStringLiteral("clipboard"),
         "<rect x=\"8\" y=\"2\" width=\"8\" height=\"4\" rx=\"1\"/>"
         "<path d=\"M16 4h2a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2h2\"/>"},

        {QStringLiteral("zap"),
         "<polygon points=\"13 2 3 14 12 14 11 22 21 10 12 10 13 2\"/>"},

        {QStringLiteral("download"),
         "<path d=\"M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4\"/>"
         "<polyline points=\"7 10 12 15 17 10\"/>"
         "<line x1=\"12\" y1=\"15\" x2=\"12\" y2=\"3\"/>"},

        {QStringLiteral("terminal"),
         "<polyline points=\"4 17 10 11 4 5\"/>"
         "<line x1=\"12\" y1=\"19\" x2=\"20\" y2=\"19\"/>"},

        {QStringLiteral("stop"),
         "<rect x=\"5\" y=\"5\" width=\"14\" height=\"14\" rx=\"2\"/>"},

        {QStringLiteral("play"),
         "<polygon points=\"6 4 20 12 6 20 6 4\"/>"},
    };
    return kBodies;
}

QHash<QString, QPixmap> &pixmapCache() {
    static QHash<QString, QPixmap> s_cache;
    return s_cache;
}

} // namespace

QPixmap pixmap(const QString &name, const QColor &requestedColor, int sizePx) {
    QColor color = requestedColor;
    if (AppStyle::dark()) {
        if (color.lightness() < 132 && color.saturation() < 85)
            color = QColor(0xcc, 0xd6, 0xe8);
        else if (color == QColor(0x2b, 0x6c, 0xf7))
            color = QColor(0x81, 0xad, 0xff);
        else if (color == QColor(0x1a, 0x9c, 0x5b))
            color = QColor(0x55, 0xd4, 0x98);
        else if (color == QColor(0xd6, 0x45, 0x45) || color == QColor(0xe5, 0x39, 0x35))
            color = QColor(0xff, 0x8e, 0x8c);
    }
    const int sz = sizePx > 0 ? sizePx : 16;
    const qreal dpr = effectiveDpr();
    const QString key = QStringLiteral("%1|%2|%3|%4")
                            .arg(name)
                            .arg(static_cast<quint32>(color.rgba()), 8, 16, QLatin1Char('0'))
                            .arg(sz)
                            .arg(qRound(dpr * 100.0));
    auto &cache = pixmapCache();
    auto it = cache.constFind(key);
    if (it != cache.constEnd())
        return it.value();

    const auto &bodies = svgBodies();
    const char *body = bodies.value(name, "<circle cx=\"12\" cy=\"12\" r=\"8\"/>");

    QByteArray svg;
    svg.reserve(512);
    svg.append("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\" "
               "fill=\"none\" stroke=\"currentColor\" stroke-width=\"2\" "
               "stroke-linecap=\"round\" stroke-linejoin=\"round\">");
    svg.append(body);
    svg.append("</svg>");
    svg.replace("currentColor", color.name(QColor::HexRgb).toLatin1());

    const int px = qMax(1, qRound(sz * dpr));
    QPixmap pm(px, px);
    pm.fill(Qt::transparent);

    QSvgRenderer renderer(svg);
    if (renderer.isValid()) {
        QPainter painter(&pm);
        painter.setRenderHint(QPainter::Antialiasing, true);
        painter.setRenderHint(QPainter::SmoothPixmapTransform, true);
        if (color.alpha() < 255)
            painter.setOpacity(color.alphaF());
        renderer.render(&painter, QRectF(0.0, 0.0, px, px));
    }
    pm.setDevicePixelRatio(dpr);
    cache.insert(key, pm);
    return pm;
}

QIcon icon(const QString &name, const QColor &color, int sizePx) {
    return QIcon(pixmap(name, color, sizePx));
}

QPixmap signalPixmap(int level, const QColor &color, int sizePx) {
    const int clamped = qBound(0, level, 4);
    const int sz = sizePx > 0 ? sizePx : 16;
    const qreal dpr = effectiveDpr();
    const QString key = QStringLiteral("__sig:%1|%2|%3|%4")
                            .arg(clamped)
                            .arg(static_cast<quint32>(color.rgba()), 8, 16, QLatin1Char('0'))
                            .arg(sz)
                            .arg(qRound(dpr * 100.0));
    auto &cache = pixmapCache();
    auto it = cache.constFind(key);
    if (it != cache.constEnd())
        return it.value();

    const int px = qMax(1, qRound(sz * dpr));
    QPixmap pm(px, px);
    pm.fill(Qt::transparent);

    QPainter painter(&pm);
    painter.setRenderHint(QPainter::Antialiasing, true);
    painter.scale(dpr, dpr);
    painter.setPen(Qt::NoPen);

    const qreal padX = sz * 0.08;
    const qreal padY = sz * 0.12;
    const qreal availW = sz - 2.0 * padX;
    const qreal availH = sz - 2.0 * padY;
    const qreal gap = availW * 0.11;
    const qreal barW = (availW - 3.0 * gap) / 4.0;
    const qreal radius = barW * 0.45;
    const QColor inactiveColor(0x9a, 0xa3, 0xb2, 95);

    constexpr qreal kHeights[4] = {0.30, 0.52, 0.74, 0.96};
    for (int i = 0; i < 4; ++i) {
        const qreal barH = availH * kHeights[i];
        const qreal x = padX + i * (barW + gap);
        const qreal y = sz - padY - barH;
        painter.setBrush(i < clamped ? color : inactiveColor);
        painter.drawRoundedRect(QRectF(x, y, barW, barH), radius, radius);
    }

    pm.setDevicePixelRatio(dpr);
    cache.insert(key, pm);
    return pm;
}

} // namespace Icons
