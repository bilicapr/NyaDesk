import 'package:flutter/material.dart';

import '../../native/nya_app.dart';
import 'package:nyadesk_ui/strings.dart';

class SessionQuality {
  String? resolution;
  String? codec;
  int? fps;
  int? bitrate;
}

class SessionDisplayControls extends StatefulWidget {
  const SessionDisplayControls({
    super.key,
    required this.app,
    required this.quality,
    required this.onRotate,
  });

  final NyaApp app;
  final SessionQuality quality;
  final VoidCallback? onRotate;

  @override
  State<SessionDisplayControls> createState() => _SessionDisplayControlsState();
}

class _SessionDisplayControlsState extends State<SessionDisplayControls> {
  bool _updating = false;

  Future<void> _request(
    Future<bool> Function() send,
    VoidCallback select,
  ) async {
    if (_updating) return;
    setState(() => _updating = true);
    final applied = await send();
    if (applied) select();
    if (mounted) setState(() => _updating = false);
  }

  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final app = widget.app;
    final quality = widget.quality;
    final portrait = MediaQuery.orientationOf(context) == Orientation.portrait;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            if (widget.onRotate != null)
              OutlinedButton.icon(
                onPressed: widget.onRotate,
                icon: Icon(
                  portrait
                      ? Icons.stay_current_landscape
                      : Icons.stay_current_portrait,
                ),
                label: Text(
                  t.text(portrait ? 'switchLandscape' : 'switchPortrait'),
                ),
              ),
            if (!app.isIOS)
              OutlinedButton.icon(
                onPressed: app.resetZoom,
                icon: const Icon(Icons.fit_screen_outlined),
                label: Text(t.text('resetZoom')),
              ),
            OutlinedButton.icon(
              onPressed: app.keyframe,
              icon: const Icon(Icons.refresh),
              label: Text(t.text('refreshVideo')),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          t.text('sessionQuality'),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        _QualityChoices<String>(
          label: t.text('resolution'),
          choices: {
            'auto': t.text('auto'),
            'native': t.text('native'),
            '1080p': '1080p',
            '720p': '720p',
            '540p': '540p',
          },
          selected: quality.resolution,
          onChanged: _updating
              ? null
              : (value) => _request(
                  () => app.quality(resolution: value),
                  () => quality.resolution = value,
                ),
        ),
        if (!app.isIOS)
          _QualityChoices<String>(
            label: t.text('codec'),
            choices: const {'h264': 'H.264', 'hevc': 'H.265'},
            selected: quality.codec,
            onChanged: _updating
                ? null
                : (value) => _request(
                    () => app.quality(codec: value),
                    () => quality.codec = value,
                  ),
          ),
        _QualityChoices<int>(
          label: t.text('fps'),
          choices: {
            for (final fps in [30, 60, 90, 120])
              fps: t.text('fpsSuffix', {'count': fps}),
          },
          selected: quality.fps,
          onChanged: _updating
              ? null
              : (value) => _request(
                  () => app.quality(fps: value),
                  () => quality.fps = value,
                ),
        ),
        _QualityChoices<int>(
          label: t.text('bitrate'),
          choices: const {
            4000: '4 Mbps',
            8000: '8 Mbps',
            14000: '14 Mbps',
            20000: '20 Mbps',
          },
          selected: quality.bitrate,
          onChanged: _updating
              ? null
              : (value) => _request(
                  () => app.quality(bitrateKbps: value),
                  () => quality.bitrate = value,
                ),
        ),
      ],
    );
  }
}

class _QualityChoices<T> extends StatelessWidget {
  const _QualityChoices({
    required this.label,
    required this.choices,
    required this.selected,
    required this.onChanged,
  });

  final String label;
  final Map<T, String> choices;
  final T? selected;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 10),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final entry in choices.entries)
              ChoiceChip(
                label: Text(entry.value),
                selected: selected == entry.key,
                onSelected: onChanged == null
                    ? null
                    : (chosen) {
                        if (chosen) onChanged!(entry.key);
                      },
              ),
          ],
        ),
      ],
    ),
  );
}
