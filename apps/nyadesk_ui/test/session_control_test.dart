import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nyadesk_ui/session_control.dart';
import 'package:nyadesk_ui/strings.dart';

/// The control centre is one spec for both shells; these tests pin the rule that
/// decides what each shell is allowed to offer. A capability that is false must
/// remove the entry rather than show a control that cannot do anything.
void main() {
  const t = NyaStrings(Locale('en'));

  List<SessionGroupSpec> groupsFor(
    SessionCapabilities caps, {
    SessionSnapshot snapshot = const SessionSnapshot(),
  }) => buildSessionGroups(capabilities: caps, snapshot: snapshot, t: t);

  List<String> labelsOf(List<SessionGroupSpec> groups) => [
    for (final group in groups)
      for (final item in group.items) ...[
        item.label,
        for (final child in item.children) child.label,
      ],
  ];

  test('a shell that can do nothing still offers a way out', () {
    final groups = groupsFor(const SessionCapabilities());
    expect(groups.map((g) => g.group), [SessionGroup.more]);
    expect(labelsOf(groups), contains(t.text('disconnect')));
  });

  test('hidden capabilities remove their groups entirely', () {
    final groups = groupsFor(const SessionCapabilities());
    final kinds = groups.map((g) => g.group).toSet();
    expect(kinds, isNot(contains(SessionGroup.display)));
    expect(kinds, isNot(contains(SessionGroup.screen)));
    expect(kinds, isNot(contains(SessionGroup.window)));
    expect(kinds, isNot(contains(SessionGroup.audio)));
    expect(kinds, isNot(contains(SessionGroup.security)));
    expect(kinds, isNot(contains(SessionGroup.devices)));
    expect(kinds, isNot(contains(SessionGroup.tools)));
  });

  test('the desktop set covers every group it claims', () {
    final groups = groupsFor(
      const SessionCapabilities(
        quality: true,
        screens: true,
        monitors: true,
        windowLayout: true,
        fullscreen: true,
        security: true,
        privacyScreen: true,
        clipboardSync: true,
        keyboard: true,
        networkOverlay: true,
        floatingBall: true,
        refreshVideo: true,
      ),
      snapshot: const SessionSnapshot(
        monitors: [SessionMonitor(index: 0, name: 'Display 1', width: 1920, height: 1080, primary: true)],
      ),
    );
    expect(groups.map((g) => g.group), [
      SessionGroup.display,
      SessionGroup.screen,
      SessionGroup.window,
      SessionGroup.security,
      SessionGroup.devices,
      SessionGroup.tools,
      SessionGroup.more,
    ]);
    expect(
      groups
          .expand((g) => g.items)
          .map((item) => item.shortcut)
          .whereType<String>(),
      contains('Ctrl+Alt+F'),
    );
  });

  test('monitors are only listed when the host reported some', () {
    const caps = SessionCapabilities(screens: true, monitors: true);
    expect(labelsOf(groupsFor(caps)), isNot(contains('Select display')));
    final withMonitor = groupsFor(
      caps,
      snapshot: const SessionSnapshot(
        monitors: [SessionMonitor(index: 1, name: 'Second', width: 2560, height: 1440)],
      ),
    );
    expect(labelsOf(withMonitor), contains('Select display'));
  });

  test('a watched session drops every control that changes the host', () {
    const caps = SessionCapabilities(
      quality: true,
      security: true,
      privacyScreen: true,
      clipboardSync: true,
      files: true,
      keyboard: true,
      touchMode: true,
    );
    final viewing = groupsFor(caps, snapshot: const SessionSnapshot(canControl: false));
    final labels = labelsOf(viewing);
    expect(labels, isNot(contains(t.text('sendFile'))));
    expect(labels, isNot(contains(t.text('clipboardSync'))));
    expect(labels, isNot(contains(t.text('keyboard'))));
    expect(groupsFor(caps, snapshot: const SessionSnapshot()).length, greaterThan(viewing.length));
  });

  test('commands carry the protocol payload the host expects', () {
    const command = SessionCommand('quality', {'fps': 60});
    expect(command, const SessionCommand('quality', {'fps': 60}));
    expect(command, isNot(const SessionCommand('quality', {'fps': 30})));
    expect(SessionCommand.sendFile, const SessionCommand('file.send'));
  });

  test('the phone leaves the way out to its own grid button', () {
    final groups = groupsFor(const SessionCapabilities(endSession: false));
    expect(labelsOf(groups), isNot(contains(t.text('disconnect'))));
    expect(groups, isEmpty);
  });

  test('switch rows report the value that replaces what they show', () {
    SessionItem? rowFor(SessionToggle toggle, {bool floatingBall = true}) {
      final groups = groupsFor(
        const SessionCapabilities(privacyScreen: true, floatingBall: true),
        snapshot: SessionSnapshot(privacyScreen: true, floatingBall: floatingBall),
      );
      for (final group in groups) {
        for (final item in group.items) {
          if (item.toggle == toggle) return item;
        }
      }
      return null;
    }

    final privacy = rowFor(SessionToggle.privacyScreen)!;
    expect(privacy.checked, isTrue);
    expect(privacy.nextToggleValue, isFalse);

    // The floating-ball row shows what it hides, but the session stores whether
    // the ball is allowed, so the reported value is the next allowed flag.
    final allowed = rowFor(SessionToggle.floatingBall, floatingBall: true)!;
    expect(allowed.checked, isFalse);
    expect(allowed.nextToggleValue, isFalse);

    final hidden = rowFor(SessionToggle.floatingBall, floatingBall: false)!;
    expect(hidden.checked, isTrue);
    expect(hidden.nextToggleValue, isTrue);
  });

  test('every label the shared spec uses is translated in each locale', () {
    const keys = <String>[
      'bitrate',
      'codec',
      'disconnect',
      'fpsSuffix',
      'fullscreen',
      'keyboard',
      'muteAudio',
      'native',
      'privacyScreen',
      'refreshVideo',
      'resolution',
      'sendFile',
      'trackpad',
      'unmuteAudio',
    ];
    const expected = <String, List<String>>{
      'en': [
        'Bitrate',
        'Codec',
        'Disconnect',
        '30 fps',
        'Full screen',
        'Keyboard',
        'Mute audio',
        'Native',
        'Privacy screen',
        'Refresh video',
        'Resolution',
        'Send file',
        'Trackpad',
        'Unmute audio',
      ],
      'zh-Hans': [
        '码率',
        '编码',
        '断开连接',
        '30 帧/秒',
        '全屏',
        '键盘',
        '静音',
        '原始分辨率',
        '隐私屏',
        '刷新画面',
        '分辨率',
        '发送文件',
        '触控板',
        '取消静音',
      ],
      'zh-Hant': [
        '位元率',
        '編碼',
        '中斷連線',
        '30 影格/秒',
        '全螢幕',
        '鍵盤',
        '靜音',
        '原始解析度',
        '隱私螢幕',
        '重新整理畫面',
        '解析度',
        '傳送檔案',
        '觸控板',
        '取消靜音',
      ],
      'ja': [
        'ビットレート',
        'コーデック',
        '切断',
        '30 fps',
        '全画面',
        'キーボード',
        'ミュート',
        '元の解像度',
        'プライバシー画面',
        '画面を更新',
        '解像度',
        'ファイルを送信',
        'トラックパッド',
        'ミュート解除',
      ],
    };

    for (final locale in NyaStrings.supported) {
      final strings = NyaStrings(locale);
      final values = expected[strings.language];
      expect(values, isNotNull, reason: 'no expected labels for ${strings.language}');
      for (var i = 0; i < keys.length; i += 1) {
        expect(
          strings.text(keys[i], const {'count': 30}),
          values![i],
          reason: '${strings.language} is missing ${keys[i]}',
        );
      }
    }
  });
}