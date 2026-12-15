import 'package:flutter/material.dart';

import 'package:nyadesk_ui/strings.dart';

import '../app/app_state.dart';
import '../app/theme.dart';

/// Diagnostics: the filter strip, the tail of the daemon log, and the actions the
/// Qt diagnostics window offers.
class DebugLogPage extends StatefulWidget {
  const DebugLogPage({super.key, required this.controller, this.onBack});

  final AppController controller;
  final VoidCallback? onBack;

  @override
  State<DebugLogPage> createState() => _DebugLogPageState();
}

class _DebugLogPageState extends State<DebugLogPage> {
  static const _filterIds = [
    'all',
    'perf',
    'warn',
    'ipc',
    'window',
    'ui',
    'net',
    'host',
    'remote',
  ];

  String _filter = 'all';

  String _filterLabel(NyaStrings t, String id) => switch (id) {
        'all' => t.pick('All', '全部', '全部', 'すべて'),
        'perf' => t.pick('Performance', '性能诊断', '效能診斷', 'パフォーマンス'),
        'warn' => t.pick('Warnings / errors', '警告 / 错误', '警告 / 錯誤', '警告 / エラー'),
        'ipc' => t.pick('IPC / media', 'IPC/媒体', 'IPC/媒體', 'IPC / メディア'),
        'window' => t.pick('Window', '窗口', '視窗', 'ウィンドウ'),
        'ui' => 'UI',
        'net' => 'NET',
        'host' => t.pick('Local HOST', '本机 HOST', '本機 HOST', 'ローカル HOST'),
        _ => t.pick('Remote HOST', '远端 HOST', '遠端 HOST', 'リモート HOST'),
      };
  String _query = '';
  final _scroll = ScrollController();
  bool _autoScroll = true;
  bool _keyframeBusy = false;

  /// Asks the daemon to force an IDR on the active session.
  ///
  /// `force_idr` is a `session.control` action, not an RPC of its own. The
  /// button is locked while the request is in flight and both success and
  /// failure are surfaced: the old fire-and-forget `session.keyframe` call
  /// ignored its future and could never report anything.
  Future<void> _forceKeyframe() async {
    if (_keyframeBusy) return;
    final controller = widget.controller;
    final id = controller.sessionId;
    final t = context.l10n;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (id == null || !controller.canView) {
      messenger?.showSnackBar(
        SnackBar(
          content: Text(
            t.pick(
              'No viewable session: start or accept a session first.',
              '当前没有可观看的会话，请先发起或接受会话。',
              '目前沒有可觀看的工作階段，請先發起或接受工作階段。',
              '閲覧できるセッションがありません。先にセッションを開始または承認してください。',
            ),
          ),
        ),
      );
      return;
    }
    setState(() => _keyframeBusy = true);
    try {
      await controller.call('session.control', {
        'session_id': id,
        'action': 'force_idr',
      });
      if (messenger != null && messenger.mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              t.pick(
                'Keyframe requested.',
                '已请求刷新关键帧。',
                '已請求重新整理關鍵影格。',
                'キーフレームを要求しました。',
              ),
            ),
          ),
        );
      }
    } on Object catch (error) {
      if (messenger != null && messenger.mounted) {
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              '${t.pick('Could not request a keyframe: ', '刷新关键帧失败：', '重新整理關鍵影格失敗：', 'キーフレームを要求できませんでした: ')}${describeDaemonError(error)}',
            ),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _keyframeBusy = false);
    }
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  List<String> _lines() {
    final all = widget.controller.log.map((entry) => '$entry').toList();
    final query = _query.trim().toLowerCase();
    return all.where((line) {
      if (query.isNotEmpty && !line.toLowerCase().contains(query)) return false;
      return switch (_filter) {
        'all' => true,
        'warn' => line.contains('WARN') || line.contains('ERROR'),
        'net' => line.contains('NET'),
        'ui' => line.contains('UI'),
        _ => true,
      };
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    final lines = _lines();
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 22, 28, 26),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Text(
                context.l10n.pick('Diagnostics and logs', '调试日志与性能诊断', '偵錯記錄與效能診斷', 'ログとパフォーマンス診断'),
                style: context.nya.display,
              ),
              const Spacer(),
              Text('v${widget.controller.version}', style: context.nya.label),
            ],
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (final id in _filterIds)
                _FilterChip(
                  label: _filterLabel(context.l10n, id),
                  active: _filter == id,
                  onTap: () => setState(() => _filter = id),
                ),
              SizedBox(
                width: 200,
                height: 30,
                child: TextField(
                  style: context.nya.body.copyWith(fontSize: 12.5),
                  decoration: InputDecoration(
                    hintText: context.l10n.pick('Filter keywords', '过滤关键字', '過濾關鍵字', 'キーワードで絞り込む'),
                    isDense: true,
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 7),
                  ),
                  onChanged: (value) => setState(() => _query = value),
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Checkbox(
                    value: _autoScroll,
                    onChanged: (value) =>
                        setState(() => _autoScroll = value ?? true),
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  Text(
                    context.l10n.pick('Auto scroll', '自动滚动', '自動捲動', '自動スクロール'),
                    style: context.nya.label,
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 12),
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: context.nya.border),
                color: context.nya.sidebar,
              ),
              child: Scrollbar(
                controller: _scroll,
                child: ListView.builder(
                  controller: _scroll,
                  padding: const EdgeInsets.symmetric(
                      horizontal: 14, vertical: 10),
                  itemCount: lines.length,
                  itemBuilder: (context, index) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 1.5),
                    child: Text(
                      lines[index],
                      style: context.nya.mono.copyWith(
                        fontSize: 11.5,
                        height: 1.45,
                        color: lines[index].contains('WARN') ||
                                lines[index].contains('ERROR')
                            ? context.nya.warning
                            : context.nya.textSoft,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Text(
                context.l10n.pick(
                  'Showing ${lines.length} of ${widget.controller.log.length} entries',
                  '显示 ${lines.length} / 共 ${widget.controller.log.length} 条日志',
                  '顯示 ${lines.length} / 共 ${widget.controller.log.length} 筆記錄',
                  '${lines.length} / ${widget.controller.log.length} 件を表示',
                ),
                style: context.nya.label,
              ),
              const Spacer(),
              TextButton(
                key: const Key('debug-force-keyframe'),
                onPressed: _keyframeBusy ? null : _forceKeyframe,
                child: Text(
                  context.l10n.pick('Force keyframe (IDR)', '强制刷新关键帧 (IDR)', '強制重新整理關鍵影格 (IDR)', 'キーフレームを強制 (IDR)'),
                ),
              ),
              const SizedBox(width: 6),
              OutlinedButton(
                // The shared theme raises outlined buttons to 40px; the page
                // shipped with 34px, so pin the height here.
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                ),
                onPressed: () {},
                child: Text(
                  context.l10n.pick('Export .log file', '导出 .log 文件', '匯出 .log 檔案', '.log ファイルを書き出す'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({
    required this.label,
    required this.active,
    required this.onTap,
  });

  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          height: 30,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          // No `alignment` here: a Container with an alignment grows to fill the
          // constraint it is given, and inside a Wrap that means every chip takes
          // the full row width and the strip collapses into one chip per line.
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(6),
            color: active ? context.nya.primary : Colors.transparent,
            border: Border.all(
              color: active ? context.nya.primary : context.nya.border,
            ),
          ),
          child: Center(
            widthFactor: 1,
            heightFactor: 1,
            child: Text(
              label,
              style: context.nya.body.copyWith(
                fontSize: 12.5,
                color: active ? Colors.white : context.nya.textSoft,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
