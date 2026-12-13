import 'package:flutter/material.dart';

import '../app/app_state.dart';
import '../app/theme.dart';

/// 调试日志: the filter strip, the tail of the daemon log, and the actions the
/// Qt diagnostics window offers.
class DebugLogPage extends StatefulWidget {
  const DebugLogPage({super.key, required this.controller, this.onBack});

  final AppController controller;
  final VoidCallback? onBack;

  @override
  State<DebugLogPage> createState() => _DebugLogPageState();
}

class _DebugLogPageState extends State<DebugLogPage> {
  static const _filters = [
    '全部',
    '性能诊断',
    '警告 / 错误',
    'IPC/媒体',
    '窗口',
    'UI',
    'NET',
    '本机 HOST',
    '远端 HOST',
  ];

  String _filter = '全部';
  String _query = '';
  final _scroll = ScrollController();
  bool _autoScroll = true;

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
        '全部' => true,
        '警告 / 错误' => line.contains('WARN') || line.contains('ERROR'),
        'NET' => line.contains('NET'),
        'UI' => line.contains('UI'),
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
              Text('调试日志与性能诊断', style: context.nya.display),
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
              for (final name in _filters)
                _FilterChip(
                  label: name,
                  active: _filter == name,
                  onTap: () => setState(() => _filter = name),
                ),
              SizedBox(
                width: 200,
                height: 30,
                child: TextField(
                  style: context.nya.body.copyWith(fontSize: 12.5),
                  decoration: const InputDecoration(
                    hintText: '过滤关键字',
                    isDense: true,
                    contentPadding:
                        EdgeInsets.symmetric(horizontal: 10, vertical: 7),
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
                  Text('自动滚动', style: context.nya.label),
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
              Text('显示 ${lines.length} / 共 ${widget.controller.log.length} 条日志',
                  style: context.nya.label),
              const Spacer(),
              TextButton(
                onPressed: () => widget.controller.call('session.keyframe'),
                child: const Text('强制刷新关键帧 (IDR)'),
              ),
              const SizedBox(width: 6),
              OutlinedButton(
                onPressed: () {},
                child: const Text('导出 .log 文件'),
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
