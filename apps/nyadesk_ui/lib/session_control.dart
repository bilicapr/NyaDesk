import 'package:flutter/material.dart';

import 'strings.dart';

/// What the running shell can actually carry out.
///
/// The control centre is one spec for every shell; a capability that is false
/// removes its entries instead of showing a switch that cannot do anything.
/// Desktop, for example, plays no host audio and cannot create a virtual
/// display, so those groups never appear there.
@immutable
class SessionCapabilities {
  const SessionCapabilities({
    this.quality = false,
    this.screens = false,
    this.monitors = false,
    this.windowLayout = false,
    this.fullscreen = false,
    this.audio = false,
    this.security = false,
    this.privacyScreen = false,
    this.clipboardSync = false,
    this.files = false,
    this.keyboard = false,
    this.touchMode = false,
    this.networkOverlay = false,
    this.floatingBall = false,
    this.refreshVideo = false,
    this.endSession = true,
  });

  /// Encoder controls (`session.control{action:"quality"}`).
  final bool quality;

  /// Switching the captured display by index or by `next`.
  final bool screens;

  /// Listing the host's displays (`action:"list_monitors"`).
  final bool monitors;

  /// Fit / actual-size / small-window layout of the local viewport.
  final bool windowLayout;

  /// Putting the local window full screen.
  final bool fullscreen;

  /// A local audio sink for host audio. Only the phone shells have one.
  final bool audio;

  /// Lock the host when the session ends (`action:"lock_on_disconnect"`).
  final bool security;

  /// Turn the host display off while the picture keeps flowing.
  final bool privacyScreen;

  final bool clipboardSync;
  final bool files;
  final bool keyboard;
  final bool touchMode;

  /// A network read-out drawn over the picture.
  final bool networkOverlay;

  /// Hiding the floating ball while it is not needed.
  final bool floatingBall;

  /// Asking the host for a keyframe.
  final bool refreshVideo;

  /// The menu itself offers "disconnect". The phone turns this off: its red
  /// button in the grid stays the one always-visible way out.
  final bool endSession;

  /// A shell that can only watch must not be offered encoder or input changes:
  /// the host would reject them and the menu would look broken.
  SessionCapabilities onlyViewing() => SessionCapabilities(
    quality: false,
    screens: screens,
    monitors: monitors,
    windowLayout: windowLayout,
    fullscreen: fullscreen,
    audio: audio,
    security: false,
    // monitor_power requires control; a viewer's switch would never apply.
    privacyScreen: false,
    clipboardSync: false,
    files: false,
    keyboard: false,
    touchMode: false,
    networkOverlay: networkOverlay,
    floatingBall: floatingBall,
    refreshVideo: refreshVideo,
    endSession: endSession,
  );
}

/// The eight groups of the control centre, in the order they are drawn.
enum SessionGroup {
  display,
  screen,
  window,
  audio,
  security,
  devices,
  tools,
  more,
}

/// One request the shell translates into its own transport call.
///
/// [kind] is stable across shells so the desktop and the phone send the exact
/// same protocol message; [value] carries the payload the host expects.
@immutable
class SessionCommand {
  const SessionCommand(this.kind, [this.value]);

  final String kind;
  final Object? value;

  @override
  bool operator ==(Object other) =>
      other is SessionCommand &&
      other.kind == kind &&
      _same(other.value, value);

  @override
  int get hashCode => Object.hash(kind, value);

  @override
  String toString() => value == null ? kind : '$kind($value)';

  static bool _same(Object? a, Object? b) {
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final key in a.keys) {
        if (!b.containsKey(key) || !_same(a[key], b[key])) return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i += 1) {
        if (!_same(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  static const SessionCommand fitWindow = SessionCommand('window.fit');
  static const SessionCommand actualSize = SessionCommand('window.actual');
  static const SessionCommand toggleFullscreen = SessionCommand(
    'window.fullscreen',
  );
  static const SessionCommand nextScreen = SessionCommand('screen.next');
  static const SessionCommand refreshVideo = SessionCommand('video.keyframe');
  static const SessionCommand endSession = SessionCommand('session.end');
  static const SessionCommand sendFile = SessionCommand('file.send');
  static const SessionCommand keyboard = SessionCommand('input.keyboard');
}

/// Which command a switch reflects.
enum SessionToggle {
  lockOnDisconnect,
  privacyScreen,
  clipboardSync,
  touchMode,
  audioMuted,
  networkOverlay,
  floatingBall,
}

/// One row of a group: either a command, a switch, or a parent of a submenu.
@immutable
class SessionItem {
  const SessionItem.command({
    required this.label,
    required this.command,
    this.icon,
    this.shortcut,
    this.danger = false,
    this.detail,
  }) : toggle = null,
       checked = false,
       enabled = true,
       children = const [];

  const SessionItem.toggle({
    required this.label,
    required SessionToggle this.toggle,
    required this.checked,
    this.icon,
    this.enabled = true,
    this.danger = false,
    this.detail,
  }) : command = null,
       children = const [],
       shortcut = null;

  const SessionItem.choice({
    required this.label,
    required this.command,
    required this.checked,
    this.detail,
    this.shortcut,
  }) : toggle = null,
       icon = null,
       danger = false,
       enabled = true,
       children = const [];

  const SessionItem.submenu({
    required this.label,
    required this.children,
    this.icon,
  }) : command = null,
       toggle = null,
       checked = false,
       enabled = true,
       shortcut = null,
       danger = false,
       detail = null;

  final String label;
  final IconData? icon;
  final SessionCommand? command;
  final SessionToggle? toggle;
  final bool checked;
  final bool enabled;
  final bool danger;
  final String? shortcut;
  final String? detail;
  final List<SessionItem> children;

  bool get isSubmenu => children.isNotEmpty;

  /// The value a switch row reports when the user flips it.
  ///
  /// Most rows store exactly what their switch shows. The floating ball is the
  /// exception: its row is checked by what it hides (`!floatingBall`) while
  /// the session stores whether the ball is allowed, so flipping that row
  /// reports the new allowed flag instead of the new checked state.
  bool get nextToggleValue =>
      toggle == SessionToggle.floatingBall ? checked : !checked;
}

/// A titled group of rows.
@immutable
class SessionGroupSpec {
  const SessionGroupSpec(this.group, this.label, this.icon, this.items);

  final SessionGroup group;
  final String label;
  final IconData icon;
  final List<SessionItem> items;
}

/// Everything the menu needs to reflect the current session.
@immutable
class SessionSnapshot {
  const SessionSnapshot({
    this.fps,
    this.bitrateKbps,
    this.resolution,
    this.codec,
    this.monitors = const [],
    this.currentMonitor = 0,
    this.fitWindow = true,
    this.fullscreen = false,
    this.lockOnDisconnect = false,
    this.privacyScreen = false,
    this.clipboardSync = false,
    this.touchMode = false,
    this.audioMuted = false,
    this.networkOverlay = true,
    this.floatingBall = true,
    this.canControl = true,
    this.transferLabel,
  });

  final int? fps;
  final int? bitrateKbps;
  final String? resolution;
  final String? codec;
  final List<SessionMonitor> monitors;
  final int currentMonitor;
  final bool fitWindow;
  final bool fullscreen;
  final bool lockOnDisconnect;
  final bool privacyScreen;
  final bool clipboardSync;
  final bool touchMode;
  final bool audioMuted;
  final bool networkOverlay;
  final bool floatingBall;
  final bool canControl;

  /// Progress line shown while a file transfer is in flight.
  final String? transferLabel;

  SessionSnapshot copyWith({
    int? fps,
    int? bitrateKbps,
    String? resolution,
    String? codec,
    List<SessionMonitor>? monitors,
    int? currentMonitor,
    bool? fitWindow,
    bool? fullscreen,
    bool? lockOnDisconnect,
    bool? privacyScreen,
    bool? clipboardSync,
    bool? touchMode,
    bool? audioMuted,
    bool? networkOverlay,
    bool? floatingBall,
    bool? canControl,
    String? transferLabel,
  }) => SessionSnapshot(
    fps: fps ?? this.fps,
    bitrateKbps: bitrateKbps ?? this.bitrateKbps,
    resolution: resolution ?? this.resolution,
    codec: codec ?? this.codec,
    monitors: monitors ?? this.monitors,
    currentMonitor: currentMonitor ?? this.currentMonitor,
    fitWindow: fitWindow ?? this.fitWindow,
    fullscreen: fullscreen ?? this.fullscreen,
    lockOnDisconnect: lockOnDisconnect ?? this.lockOnDisconnect,
    privacyScreen: privacyScreen ?? this.privacyScreen,
    clipboardSync: clipboardSync ?? this.clipboardSync,
    touchMode: touchMode ?? this.touchMode,
    audioMuted: audioMuted ?? this.audioMuted,
    networkOverlay: networkOverlay ?? this.networkOverlay,
    floatingBall: floatingBall ?? this.floatingBall,
    canControl: canControl ?? this.canControl,
    transferLabel: transferLabel ?? this.transferLabel,
  );
}

/// One host display, as reported by `session.control{action:"monitors"}`.
@immutable
class SessionMonitor {
  const SessionMonitor({
    required this.index,
    required this.name,
    this.width = 0,
    this.height = 0,
    this.primary = false,
  });

  factory SessionMonitor.fromJson(Map<String, dynamic> json) => SessionMonitor(
    index: sessionInt(json['index']) ?? 0,
    name: '${json['name'] ?? ''}',
    width: sessionInt(json['width']) ?? 0,
    height: sessionInt(json['height']) ?? 0,
    primary: json['primary'] == true,
  );

  final int index;
  final String name;
  final int width;
  final int height;
  final bool primary;

  String get sizeLabel => width > 0 && height > 0 ? '$width×$height' : '';
}

int? sessionInt(Object? value) => switch (value) {
  final int number => number,
  final num number when number.isFinite => number.round(),
  final String text => int.tryParse(text.trim()),
  _ => null,
};

bool? sessionBool(Object? value) => switch (value) {
  final bool flag => flag,
  'true' || '1' => true,
  'false' || '0' => false,
  _ => null,
};

/// Frame rates the host accepts, capped at what the encoder is asked for.
const List<int> sessionFrameRates = [30, 60, 90, 120];

/// Bitrates in kbps; each is well inside the host's 200..500000 clamp.
const List<int> sessionBitrates = [4000, 8000, 14000, 20000, 30000];

const List<String> sessionResolutions = [
  'native',
  '2160p',
  '1440p',
  '1080p',
  '720p',
  '540p',
];

/// Builds the control-centre groups for the capabilities the shell has.
///
/// Pure: the same snapshot and capabilities always give the same menu, which is
/// what keeps the desktop and the phone honest about what they offer.
List<SessionGroupSpec> buildSessionGroups({
  required SessionCapabilities capabilities,
  required SessionSnapshot snapshot,
  required NyaStrings t,
}) {
  final caps = snapshot.canControl ? capabilities : capabilities.onlyViewing();
  final groups = <SessionGroupSpec>[];

  if (caps.quality) {
    groups.add(
      SessionGroupSpec(
        SessionGroup.display,
        _label(t, SessionGroup.display),
        _icon(SessionGroup.display),
        [
          SessionItem.submenu(
            label: t.pick('Frame rate', '帧率', '影格率', 'フレームレート'),
            icon: _rowIcon(0),
            children: [
              for (final fps in sessionFrameRates)
                SessionItem.choice(
                  label: t.text('fpsSuffix', {'count': fps}),
                  command: SessionCommand('quality', {'fps': fps}),
                  checked: snapshot.fps == fps,
                ),
            ],
          ),
          SessionItem.submenu(
            label: t.text('bitrate'),
            icon: _rowIcon(1),
            children: [
              for (final kbps in sessionBitrates)
                SessionItem.choice(
                  label: kbps >= 1000
                      ? '${(kbps / 1000).toStringAsFixed(0)} Mbps'
                      : '$kbps kbps',
                  command: SessionCommand('quality', {'bitrate_kbps': kbps}),
                  checked: snapshot.bitrateKbps == kbps,
                ),
            ],
          ),
          SessionItem.submenu(
            label: t.text('resolution'),
            icon: _rowIcon(2),
            children: [
              for (final resolution in sessionResolutions)
                SessionItem.choice(
                  label: resolution == 'native' ? t.text('native') : resolution,
                  command: SessionCommand('quality', {
                    'resolution': resolution,
                  }),
                  checked: snapshot.resolution == resolution,
                ),
            ],
          ),
          SessionItem.submenu(
            label: t.text('codec'),
            icon: _rowIcon(3),
            children: [
              SessionItem.choice(
                label: 'H.264',
                command: const SessionCommand('quality', {'codec': 'h264'}),
                checked: snapshot.codec == 'h264',
              ),
              SessionItem.choice(
                label: 'H.265',
                command: const SessionCommand('quality', {'codec': 'hevc'}),
                checked: snapshot.codec == 'hevc',
              ),
            ],
          ),
          if (caps.refreshVideo)
            SessionItem.command(
              label: t.text('refreshVideo'),
              icon: _rowIcon(4),
              command: SessionCommand.refreshVideo,
            ),
        ],
      ),
    );
  }

  if (caps.screens) {
    final items = <SessionItem>[
      SessionItem.command(
        label: t.pick('Next display', '切换下一个屏幕', '切換下一個螢幕', '次の画面へ'),
        icon: _rowIcon(0),
        shortcut: 'Ctrl+Alt+→',
        command: SessionCommand.nextScreen,
      ),
    ];
    if (caps.monitors && snapshot.monitors.isNotEmpty) {
      items.add(
        SessionItem.submenu(
          label: t.pick('Select display', '选择屏幕', '選擇螢幕', '画面を選択'),
          icon: _rowIcon(1),
          children: [
            for (final monitor in snapshot.monitors)
              SessionItem.choice(
                label: monitor.name.isEmpty
                    ? 'Display ${monitor.index + 1}'
                    : monitor.name,
                detail: [
                  if (monitor.primary) t.pick('Primary', '主屏', '主螢幕', 'メイン'),
                  if (monitor.sizeLabel.isNotEmpty) monitor.sizeLabel,
                ].join(' · '),
                command: SessionCommand('screen.index', monitor.index),
                checked: snapshot.currentMonitor == monitor.index,
              ),
          ],
        ),
      );
    }
    groups.add(
      SessionGroupSpec(
        SessionGroup.screen,
        _label(t, SessionGroup.screen),
        _icon(SessionGroup.screen),
        items,
      ),
    );
  }

  if (caps.windowLayout || caps.fullscreen) {
    groups.add(
      SessionGroupSpec(
        SessionGroup.window,
        _label(t, SessionGroup.window),
        _icon(SessionGroup.window),
        [
          if (caps.windowLayout) ...[
            SessionItem.choice(
              label: t.pick('Fit to window', '自适应', '自適應', 'ウィンドウに合わせる'),
              command: SessionCommand.fitWindow,
              checked: snapshot.fitWindow,
            ),
            SessionItem.choice(
              label: t.pick(
                'Actual size 1:1',
                '实际大小 1:1',
                '實際大小 1:1',
                '実寸 1:1',
              ),
              command: SessionCommand.actualSize,
              checked: !snapshot.fitWindow,
            ),
          ],
          if (caps.fullscreen)
            SessionItem.choice(
              label: t.text('fullscreen'),
              command: SessionCommand.toggleFullscreen,
              shortcut: 'Ctrl+Alt+F',
              checked: snapshot.fullscreen,
            ),
        ],
      ),
    );
  }

  if (caps.audio) {
    groups.add(
      SessionGroupSpec(
        SessionGroup.audio,
        _label(t, SessionGroup.audio),
        _icon(SessionGroup.audio),
        [
          SessionItem.toggle(
            label: snapshot.audioMuted
                ? t.text('unmuteAudio')
                : t.text('muteAudio'),
            icon: snapshot.audioMuted ? Icons.volume_off : Icons.volume_up,
            toggle: SessionToggle.audioMuted,
            checked: snapshot.audioMuted,
          ),
        ],
      ),
    );
  }

  if (caps.security || caps.privacyScreen) {
    groups.add(
      SessionGroupSpec(
        SessionGroup.security,
        _label(t, SessionGroup.security),
        _icon(SessionGroup.security),
        [
          if (caps.security)
            SessionItem.toggle(
              label: t.pick(
                'Lock the remote device when the session ends',
                '结束后自动锁屏',
                '結束後自動鎖定螢幕',
                '終了時に遠端をロック',
              ),
              toggle: SessionToggle.lockOnDisconnect,
              checked: snapshot.lockOnDisconnect,
            ),
          if (caps.privacyScreen)
            SessionItem.toggle(
              label: t.text('privacyScreen'),
              detail: snapshot.privacyScreen
                  ? t.pick(
                      'Remote display is off',
                      '远端屏幕已关闭',
                      '遠端螢幕已關閉',
                      '遠端画面はオフ',
                    )
                  : null,
              icon: Icons.visibility_off_outlined,
              toggle: SessionToggle.privacyScreen,
              checked: snapshot.privacyScreen,
            ),
        ],
      ),
    );
  }

  final deviceItems = <SessionItem>[
    if (caps.clipboardSync)
      SessionItem.toggle(
        label: t.pick('Clipboard sync', '剪贴板同步', '剪貼簿同步', 'クリップボード同期'),
        toggle: SessionToggle.clipboardSync,
        checked: snapshot.clipboardSync,
      ),
    if (caps.touchMode)
      SessionItem.toggle(
        label: t.text('trackpad'),
        toggle: SessionToggle.touchMode,
        checked: snapshot.touchMode,
      ),
  ];
  if (deviceItems.isNotEmpty) {
    groups.add(
      SessionGroupSpec(
        SessionGroup.devices,
        _label(t, SessionGroup.devices),
        _icon(SessionGroup.devices),
        deviceItems,
      ),
    );
  }

  final toolItems = <SessionItem>[
    if (caps.files)
      SessionItem.command(
        label: t.text('sendFile'),
        icon: Icons.upload_file,
        detail: snapshot.transferLabel,
        command: SessionCommand.sendFile,
      ),
    if (caps.keyboard)
      SessionItem.command(
        label: t.text('keyboard'),
        icon: Icons.keyboard_alt_outlined,
        command: SessionCommand.keyboard,
      ),
  ];
  if (toolItems.isNotEmpty) {
    groups.add(
      SessionGroupSpec(
        SessionGroup.tools,
        _label(t, SessionGroup.tools),
        _icon(SessionGroup.tools),
        toolItems,
      ),
    );
  }

  final moreItems = <SessionItem>[
    if (caps.networkOverlay)
      SessionItem.toggle(
        label: t.pick('Show network status', '显示网络状态', '顯示網路狀態', 'ネットワーク状態を表示'),
        detail: _networkDetail(snapshot, t),
        toggle: SessionToggle.networkOverlay,
        checked: snapshot.networkOverlay,
      ),
    if (caps.floatingBall)
      SessionItem.toggle(
        label: t.pick(
          'Hide the floating ball in full screen',
          '全屏状态隐藏悬浮球',
          '全螢幕狀態隱藏懸浮球',
          '全画面でフローティングボールを隠す',
        ),
        toggle: SessionToggle.floatingBall,
        checked: !snapshot.floatingBall,
      ),
    if (caps.endSession)
      SessionItem.command(
        label: t.text('disconnect'),
        icon: Icons.power_settings_new,
        danger: true,
        command: SessionCommand.endSession,
      ),
  ];
  if (moreItems.isNotEmpty) {
    groups.add(
      SessionGroupSpec(
        SessionGroup.more,
        _label(t, SessionGroup.more),
        _icon(SessionGroup.more),
        moreItems,
      ),
    );
  }

  return groups;
}

String? _networkDetail(SessionSnapshot snapshot, NyaStrings t) {
  final parts = <String>[];
  if (snapshot.fps != null) parts.add('${snapshot.fps} fps');
  if (snapshot.bitrateKbps != null) {
    parts.add('${(snapshot.bitrateKbps! / 1000).toStringAsFixed(1)} Mbps');
  }
  return parts.isEmpty ? null : parts.join(' · ');
}

String _label(NyaStrings t, SessionGroup group) => switch (group) {
  SessionGroup.display => t.pick('Quality', '画质', '畫質', '画質'),
  SessionGroup.screen => t.pick('Display', '屏幕', '螢幕', '画面'),
  SessionGroup.window => t.pick('Window', '窗口', '視窗', 'ウィンドウ'),
  SessionGroup.audio => t.pick('Sound', '声音', '音效', 'サウンド'),
  SessionGroup.security => t.pick('Security', '安全', '安全', 'セキュリティ'),
  SessionGroup.devices => t.pick('Devices', '外设', '外接裝置', 'デバイス'),
  SessionGroup.tools => t.pick('Tools', '工具', '工具', 'ツール'),
  SessionGroup.more => t.pick('More', '更多', '更多', 'その他'),
};

IconData _icon(SessionGroup group) => switch (group) {
  SessionGroup.display => Icons.tune,
  SessionGroup.screen => Icons.monitor_outlined,
  SessionGroup.window => Icons.open_in_full,
  SessionGroup.audio => Icons.volume_up_outlined,
  SessionGroup.security => Icons.shield_outlined,
  SessionGroup.devices => Icons.mouse_outlined,
  SessionGroup.tools => Icons.handyman_outlined,
  SessionGroup.more => Icons.more_horiz,
};

IconData _rowIcon(int slot) => const [
  Icons.speed,
  Icons.network_ping,
  Icons.aspect_ratio,
  Icons.movie_filter_outlined,
  Icons.restart_alt,
][slot];
