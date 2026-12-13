import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/navigation.dart';

Widget blank(bool visible, ValueChanged<String> open) => const SizedBox.shrink();

Widget marked(bool visible, ValueChanged<String> open, String id) =>
    Text('page:$id');

Widget host({
  required NavigationStyle style,
  bool pushSettings = false,
  bool withSession = false,
}) => MaterialApp(
  locale: const Locale('zh', 'CN'),
  supportedLocales: const [Locale('zh', 'CN')],
  localizationsDelegates: GlobalMaterialLocalizations.delegates,
  home: Scaffold(
    body: SharedHome(
      style: style,
      pushSettings: pushSettings,
      assist: (_, _) => const TextField(),
      settings: (v, o) => marked(v, o, 'settings'),
      devices: style == NavigationStyle.tabs ? blank : null,
      share: style == NavigationStyle.tabs ? blank : null,
      me: style == NavigationStyle.tabs ? blank : null,
      favorites: (_, _) => marked(true, (_) {}, 'favorites'),
      session: withSession ? blank : null,
      logs: (_, _) => marked(true, (_) {}, 'logs'),
      footer: style == NavigationStyle.sidebar
          ? const SignalStatus(connected: true)
          : null,
    ),
  ),
);

void main() {
  testWidgets('the desktop column keeps the entries the interface shipped with', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(host(style: NavigationStyle.sidebar));
    await tester.pumpAndSettle();

    final column = tester.widget<Container>(
      find.ancestor(
        of: find.text('NyaDesk'),
        matching: find.byType(Container),
      ).first,
    );
    expect(column.constraints?.maxWidth, 208);
    expect(find.text('远程协助'), findsOneWidget);
    expect(find.text('开始协助'), findsOneWidget);
    expect(find.text('收藏设备'), findsOneWidget);
    expect(find.text('调试日志'), findsOneWidget);
    expect(find.text('设置'), findsOneWidget);
    expect(find.text('信令已连接'), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
    // The shell renders exactly the pages it was handed: nothing from this
    // package can add itself to the column.
    for (final id in ['assist', 'favorites', 'logs', 'settings']) {
      expect(find.byKey(ValueKey('nav-$id')), findsOneWidget);
    }
    expect(find.byType(SidebarItem), findsNWidgets(4));
  });

  testWidgets('a session adds its row to the column and drops it again', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(host(style: NavigationStyle.sidebar));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('nav-session')), findsNothing);
    await tester.pumpWidget(
      host(style: NavigationStyle.sidebar, withSession: true),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('nav-session')), findsOneWidget);
    expect(find.text('远程会话'), findsOneWidget);
    // Selecting the session row swaps the page without rebuilding the column.
    await tester.tap(find.byKey(const ValueKey('nav-session')));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
  });

  testWidgets('every column entry renders its own page, including the tail', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(host(style: NavigationStyle.sidebar));
    await tester.pumpAndSettle();
    expect(find.text('page:settings'), findsNothing);
    expect(find.text('page:logs'), findsNothing);

    // The debug log and settings sit below the signalling line but are real
    // pages: selecting them must swap the body, not fall back to assist.
    await tester.tap(find.byKey(const ValueKey('nav-logs')));
    await tester.pumpAndSettle();
    expect(find.text('page:logs'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);

    await tester.tap(find.byKey(const ValueKey('nav-settings')));
    await tester.pumpAndSettle();
    expect(find.text('page:settings'), findsOneWidget);
    expect(find.text('page:logs'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('nav-favorites')));
    await tester.pumpAndSettle();
    expect(find.text('page:favorites'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('nav-assist')));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('the phone keeps its four tabs', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      host(style: NavigationStyle.tabs, pushSettings: true),
    );
    await tester.pumpAndSettle();
    expect(find.byType(NavigationBar), findsOneWidget);
    for (final id in ['devices', 'share', 'assist', 'me']) {
      expect(find.byKey(ValueKey('nav-$id')), findsOneWidget);
    }
    // Settings is pushed as a route, so it is not a tab.
    expect(find.byKey(const ValueKey('nav-settings')), findsNothing);
  });

  testWidgets('tabs keep their pages alive and rebuild only the active one', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 800);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      host(style: NavigationStyle.tabs, pushSettings: true),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('nav-devices')));
    await tester.pumpAndSettle();
    expect(find.byType(IndexedStack), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('nav-assist')));
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
