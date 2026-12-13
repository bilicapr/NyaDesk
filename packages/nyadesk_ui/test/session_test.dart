import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/session.dart';
import 'package:nyadesk_ui/strings.dart';

void main() {
  test(
    'connection phases take precedence over stale video and permissions',
    () {
      for (final (phase, expected) in [
        ('connecting', SessionStage.connecting),
        ('unknown', SessionStage.connecting),
        ('authorizing', SessionStage.authorizing),
        ('failed', SessionStage.failed),
        ('closed', SessionStage.closed),
        ('ended', SessionStage.closed),
      ]) {
        final state = SessionConnectionState(
          phase: phase,
          connected: true,
          canView: true,
          videoReady: true,
          hasControl: true,
          latency: 23,
        );
        expect(state.stage, expected, reason: phase);
        expect(state.stage.showingVideo, isFalse);
        expect(
          state.stage.terminal,
          {'closed', 'ended', 'failed'}.contains(phase),
        );
        expect(state.measuredLatency, isNull);
      }
    },
  );

  test('screen permission and first frame precede control mode', () {
    SessionStage stage(bool view, bool frame, bool control) =>
        SessionStage.resolve(
          phase: 'connected',
          canView: view,
          videoReady: frame,
          hasControl: control,
        );
    expect(stage(false, true, true), SessionStage.waitingPermission);
    expect(stage(false, false, false), SessionStage.waitingPermission);
    expect(stage(true, false, true), SessionStage.waitingVideo);
    expect(stage(true, true, false), SessionStage.viewing);
    expect(stage(true, true, true), SessionStage.controlling);
    expect(SessionStage.waitingVideo.showingVideo, isFalse);
    expect(SessionStage.viewing.showingVideo, isTrue);
    expect(SessionStage.controlling.showingVideo, isTrue);
  });

  test(
    'desktop reports connection and frames without inventing access rights',
    () {
      const waiting = SessionConnectionState(
        phase: 'connected',
        connected: true,
      );
      const ready = SessionConnectionState(
        phase: 'connected',
        connected: true,
        videoReady: true,
        latency: 18.5,
      );
      const offline = SessionConnectionState(
        phase: 'connected',
        connected: false,
        videoReady: true,
        latency: 18.5,
      );
      expect(waiting.stage, SessionStage.waitingVideo);
      expect(ready.stage, SessionStage.streaming);
      expect(ready.stage.showingVideo, isTrue);
      expect(ready.measuredLatency, 18.5);
      expect(offline.stage, SessionStage.connecting);
      expect(offline.measuredLatency, isNull);
    },
  );

  test('metrics accept only positive finite measurements', () {
    for (final value in [
      null,
      '8',
      false,
      0,
      -1,
      double.nan,
      double.infinity,
      double.negativeInfinity,
    ]) {
      expect(sessionMetric(value), isNull, reason: '$value');
    }
    expect(sessionMetric(30), 30);
    expect(sessionMetric(0.25), 0.25);
  });

  test('all shared session stages have localized labels', () {
    for (final locale in NyaStrings.supported) {
      final t = NyaStrings(locale);
      for (final stage in SessionStage.values) {
        expect(
          t.text(stage.label),
          isNot(stage.label),
          reason: '$locale $stage',
        );
      }
    }
  });

  testWidgets(
    'a floating toolbar and first-frame notice never resize or replace the viewport',
    (tester) async {
      const viewport = ValueKey('viewport');
      const panel = ValueKey('overlay');
      var taps = 0;
      Widget page({required bool ready, required bool chrome}) => MaterialApp(
        home: SessionLayout(
          viewport: const SizedBox.expand(key: viewport),
          notice: ready ? null : const Center(child: Text('Waiting')),
          toolbar: chrome
              ? const SizedBox(height: 60, child: Text('Toolbar'))
              : null,
          overlays: [
            if (chrome)
              Positioned(
                top: 0,
                right: 0,
                child: IconButton(
                  key: panel,
                  onPressed: () => taps++,
                  icon: const Icon(Icons.more_vert),
                ),
              ),
          ],
        ),
      );
      await tester.pumpWidget(page(ready: false, chrome: true));
      final view = find.byKey(viewport);
      final element = tester.element(view);
      final rect = tester.getRect(find.byType(SessionLayout));
      expect(tester.getRect(view), rect);
      expect(find.text('Waiting'), findsOneWidget);
      await tester.tap(find.byKey(panel));
      expect(taps, 1);
      await tester.pumpWidget(page(ready: true, chrome: false));
      expect(find.text('Waiting'), findsNothing);
      expect(find.text('Toolbar'), findsNothing);
      expect(find.byKey(panel), findsNothing);
      expect(tester.element(view), same(element));
      expect(tester.getRect(view), rect);
    },
  );

  testWidgets(
    'docked toolbar reserves space and keeps disconnect reachable while metrics scroll',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(375, 680);
      addTearDown(tester.view.reset);
      var disconnected = false;
      const viewport = ValueKey('viewport');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SessionLayout(
              docked: true,
              gap: 14,
              toolbar: SessionToolbar(
                status: const Text('Connected'),
                metrics: const [
                  SizedBox(width: 720, child: Text('Decoded frames 120')),
                ],
                actions: [
                  TextButton(
                    onPressed: () => disconnected = true,
                    child: const Text('Disconnect'),
                  ),
                ],
              ),
              viewport: const SizedBox.expand(key: viewport),
              notice: const Center(child: Text('Waiting')),
            ),
          ),
        ),
      );
      final view = find.byKey(viewport);
      final action = find.text('Disconnect');
      expect(
        tester.getTopLeft(view).dy,
        tester.getBottomLeft(find.byType(SessionToolbar)).dy + 14,
      );
      expect(tester.getCenter(find.text('Waiting')), tester.getCenter(view));
      final position = tester.getCenter(action);
      await tester.drag(
        find.byType(SingleChildScrollView),
        const Offset(-160, 0),
      );
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('Connected')).dx, lessThan(0));
      expect(tester.getCenter(action), position);
      await tester.tap(action);
      expect(disconnected, isTrue);
      tester.view.physicalSize = const Size(1280, 680);
      await tester.pumpAndSettle();
      expect(tester.getSize(view).width, 1280);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'compact status keeps controls accessible with a long name and large text',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 680);
      addTearDown(tester.view.reset);
      final actions = <String>[];
      Widget page(SessionStage stage, {bool large = false}) => MaterialApp(
        theme: large ? ThemeData.dark() : ThemeData.light(),
        home: MediaQuery(
          data: MediaQueryData(textScaler: TextScaler.linear(large ? 2 : 1)),
          child: SessionLayout(
            viewport: null,
            toolbar: SessionStatusBar(
              device: 'A long computer name which will not fit the screen',
              stage: stage,
              latency: stage.terminal ? null : 23.8,
              onExit: () => actions.add('exit'),
              onDetails: () => actions.add('details'),
              onHide: stage.showingVideo ? () => actions.add('hide') : null,
            ),
          ),
        ),
      );
      await tester.pumpWidget(page(SessionStage.viewing));
      expect(find.text('View only'), findsOneWidget);
      expect(find.text('24 ms'), findsOneWidget);
      await tester.pumpWidget(page(SessionStage.controlling, large: true));
      expect(find.text('24 ms'), findsNothing);
      expect(find.text('Full control'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('remote-connection-details')));
      await tester.tap(find.byTooltip('Full screen'));
      await tester.tap(find.byTooltip('Back'));
      expect(actions, ['details', 'hide', 'exit']);
      await tester.pumpWidget(page(SessionStage.failed));
      expect(find.text('Connection failed'), findsOneWidget);
      expect(find.byTooltip('Full screen'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
