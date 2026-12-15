import 'package:flutter/material.dart';
import 'package:nyadesk_ui/strings.dart';

/// Palette and shared decoration for the NyaDesk shell.
///
/// Matches the look the Qt build shipped: charcoal work area, a darker sidebar
/// strip, hairline card borders, and one electric-blue accent.
abstract final class NyaColors {
  static const Color background = Color(0xFF20242E);
  static const Color sidebar = Color(0xFF191D26);
  static const Color surface = Color(0xFF20242E);
  static const Color surfaceRaised = Color(0xFF262B36);
  static const Color surfaceHover = Color(0xFF2C3340);
  static const Color selected = Color(0xFF293D5E);
  static const Color border = Color(0xFF343B4B);
  static const Color borderStrong = Color(0xFF3F4759);
  static const Color primary = Color(0xFF3370F4);
  static const Color primaryDim = Color(0xFF2C5AA8);
  static const Color accent = Color(0xFF35E0C8);
  static const Color danger = Color(0xFFFF6B6B);
  static const Color warning = Color(0xFFFFC46B);
  static const Color text = Color(0xFFF2F5FB);
  static const Color textSoft = Color(0xFFB9C2D4);
  static const Color textMuted = Color(0xFF8A93A6);
}

abstract final class NyaText {
  static const String family = 'Segoe UI';
  static const List<String> fallback = [
    'Microsoft YaHei UI',
    'Microsoft YaHei',
    'Noto Sans CJK SC',
    'Noto Sans SC',
    'Source Han Sans SC',
    'DejaVu Sans',
  ];

  static const TextStyle display = TextStyle(
    fontFamily: family,
    fontFamilyFallback: fallback,
    fontSize: 21,
    height: 1.2,
    fontWeight: FontWeight.w600,
    letterSpacing: -0.2,
    color: NyaColors.text,
  );

  /// Heading inside a card, e.g. 「本设备」.
  static const TextStyle cardTitle = TextStyle(
    fontFamily: family,
    fontFamilyFallback: fallback,
    fontSize: 14,
    height: 1.25,
    fontWeight: FontWeight.w600,
    color: NyaColors.text,
  );

  /// Device IDs and pairing codes: wide tracking so digits stay readable.
  static const TextStyle code = TextStyle(
    fontFamily: family,
    fontFamilyFallback: fallback,
    fontSize: 22,
    height: 1.2,
    fontWeight: FontWeight.w600,
    letterSpacing: 1.6,
    color: NyaColors.text,
  );

  static const TextStyle title = TextStyle(
    fontFamily: family,
    fontFamilyFallback: fallback,
    fontSize: 18,
    fontWeight: FontWeight.w600,
    color: NyaColors.text,
  );

  static const TextStyle body = TextStyle(
    fontFamily: family,
    fontFamilyFallback: fallback,
    fontSize: 13.5,
    height: 1.45,
    color: NyaColors.textSoft,
  );

  static const TextStyle label = TextStyle(
    fontFamily: family,
    fontFamilyFallback: fallback,
    fontSize: 12,
    fontWeight: FontWeight.w600,
    letterSpacing: 0.3,
    color: NyaColors.textMuted,
  );

  static const TextStyle mono = TextStyle(
    fontFamily: 'Consolas',
    fontFamilyFallback: ['Cascadia Mono', 'Courier New'],
    fontSize: 13,
    letterSpacing: 1.2,
    color: NyaColors.text,
  );
}

class NyaTheme {
  // Keep the original desktop entry point and its default dark mode.
  static ThemeData build([Brightness brightness = Brightness.dark]) =>
      create(brightness);

  static ThemeData create(Brightness brightness) {
    final palette = DesktopPalette(brightness);
    final scheme = ColorScheme.fromSeed(
      seedColor: NyaColors.primary,
      brightness: brightness,
      primary: palette.primary,
      onPrimary: Colors.white,
      secondary: palette.accent,
      onSecondary: brightness == Brightness.dark
          ? palette.sidebar
          : Colors.white,
      surface: palette.surface,
      onSurface: palette.text,
      onSurfaceVariant: palette.textSoft,
      surfaceContainerHighest: palette.surfaceRaised,
      outline: palette.borderStrong,
      outlineVariant: palette.border,
      error: palette.danger,
    );
    return ThemeData(
      useMaterial3: true,
      fontFamily: NyaText.family,
      fontFamilyFallback: NyaText.fallback,
      scaffoldBackgroundColor: palette.background,
      colorScheme: scheme,
      appBarTheme: AppBarTheme(
        backgroundColor: palette.background,
        elevation: 0,
      ),
      cardTheme: CardThemeData(
        color: palette.surface,
        margin: EdgeInsets.zero,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: palette.border),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: palette.surface,
        indicatorColor: palette.selected,
      ),
      splashFactory: InkRipple.splashFactory,
      // Secondary actions read as quiet outlines in the reference shell, not
      // as blue "filled" calls to action.
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          foregroundColor: palette.textSoft,
          side: BorderSide(color: palette.borderStrong),
          minimumSize: const Size(0, 34),
          padding: const EdgeInsets.symmetric(horizontal: 16),
          textStyle: palette.body.copyWith(fontSize: 13),
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 34),
          padding: const EdgeInsets.symmetric(horizontal: 18),
          textStyle: palette.body.copyWith(
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? Colors.white
              : palette.textMuted,
        ),
        trackColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? palette.primary
              : palette.surfaceHover,
        ),
        trackOutlineColor: WidgetStateProperty.resolveWith(
          (states) => states.contains(WidgetState.selected)
              ? palette.primary
              : palette.borderStrong,
        ),
      ),
      // The shell draws its own title bar, so the tooltip/hover chrome should
      // read as part of the same dark surface.
      tooltipTheme: TooltipThemeData(
        decoration: BoxDecoration(
          color: palette.surfaceRaised,
          borderRadius: BorderRadius.all(Radius.circular(8)),
          border: Border.fromBorderSide(BorderSide(color: palette.border)),
        ),
        textStyle: TextStyle(
          fontFamily: NyaText.family,
          fontFamilyFallback: NyaText.fallback,
          fontSize: 12,
          color: palette.text,
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: palette.surfaceRaised,
        hintStyle: palette.body.copyWith(color: palette.textMuted),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 14,
        ),
        border: _inputBorder(palette.border),
        enabledBorder: _inputBorder(palette.border),
        focusedBorder: _inputBorder(palette.primary),
        errorBorder: _inputBorder(palette.danger),
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: palette.primary,
        selectionColor: const Color(0x554F8CFF),
        selectionHandleColor: palette.primary,
      ),
    );
  }

  static OutlineInputBorder _inputBorder(Color color) => OutlineInputBorder(
    borderRadius: BorderRadius.circular(10),
    borderSide: BorderSide(color: color),
  );
}

/// A flat panel used by every page: the card fill is the page fill, so only a
/// hairline border separates them (the Qt build's `QFrame` styling).
class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
    this.glow,
    this.radius = 12,
    this.onTap,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color? glow;
  final double radius;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final borderRadius = BorderRadius.circular(radius);
    final content = Container(
      padding: padding,
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        color: context.nya.surface,
        border: Border.all(color: glow ?? context.nya.border),
      ),
      child: child,
    );
    if (onTap == null) return content;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(onTap: onTap, child: content),
    );
  }
}

/// Small status chip with a leading dot.
class StatusChip extends StatelessWidget {
  const StatusChip({
    super.key,
    required this.label,
    this.color,
    this.pulse = false,
  });

  final String label;
  final Color? color;
  final bool pulse;

  @override
  Widget build(BuildContext context) {
    final color = this.color ?? context.nya.textMuted;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: color.withValues(alpha: 0.38)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _Dot(color: color, pulse: pulse),
          const SizedBox(width: 7),
          Text(
            label,
            style: context.nya.label.copyWith(color: color, letterSpacing: 0),
          ),
        ],
      ),
    );
  }
}

class _Dot extends StatefulWidget {
  const _Dot({required this.color, required this.pulse});

  final Color color;
  final bool pulse;

  @override
  State<_Dot> createState() => _DotState();
}

class _DotState extends State<_Dot> with SingleTickerProviderStateMixin {
  // Created only for pulsing dots: a non-pulsing StatusChip never needs a
  // ticker, and tearing the tree down must not lazily create one in dispose().
  AnimationController? _controller;

  @override
  void initState() {
    super.initState();
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _Dot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pulse != widget.pulse) _syncTicker();
  }

  // A StatusChip can switch between idle and pulsing while mounted, so the
  // controller follows `pulse` instead of being created once for all dots.
  void _syncTicker() {
    if (widget.pulse) {
      _controller ??= AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 1600),
      );
      if (!_controller!.isAnimating) _controller!.repeat();
    } else {
      _controller?.dispose();
      _controller = null;
    }
  }

  @override
  void dispose() {
    _controller?.dispose();
    _controller = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dot = Container(
      width: 7,
      height: 7,
      decoration: BoxDecoration(color: widget.color, shape: BoxShape.circle),
    );
    if (!widget.pulse) return dot;
    final controller = _controller!;
    return AnimatedBuilder(
      animation: controller,
      builder: (context, child) {
        final t = controller.value;
        return Stack(
          alignment: Alignment.center,
          children: [
            Container(
              width: 7 + 10 * t,
              height: 7 + 10 * t,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: widget.color.withValues(alpha: 0.28 * (1 - t)),
              ),
            ),
            child!,
          ],
        );
      },
      child: dot,
    );
  }
}

/// Primary action button with a gradient fill.
class GradientButton extends StatelessWidget {
  const GradientButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.busy = false,
    this.expand = false,
    this.tone = NyaColors.primary,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final bool busy;
  final bool expand;
  final Color tone;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null && !busy;
    final child = Container(
      height: 42,
      padding: const EdgeInsets.symmetric(horizontal: 20),
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        gradient: LinearGradient(
          colors: enabled
              ? [tone, Color.lerp(tone, const Color(0xFF7C4DFF), 0.45)!]
              : [context.nya.surfaceRaised, context.nya.surfaceRaised],
        ),
        boxShadow: enabled
            ? [
                BoxShadow(
                  color: tone.withValues(alpha: 0.35),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                  spreadRadius: -4,
                ),
              ]
            : null,
      ),
      child: busy
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Colors.white,
              ),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: 17, color: Colors.white),
                  const SizedBox(width: 8),
                ],
                Text(
                  label,
                  style: context.nya.body.copyWith(
                    color: enabled ? Colors.white : context.nya.textMuted,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
    );
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        onTap: enabled ? onPressed : null,
        child: expand ? SizedBox(width: double.infinity, child: child) : child,
      ),
    );
  }
}

/// Quiet secondary button used next to [GradientButton].
class GhostButton extends StatelessWidget {
  const GhostButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.tone,
  });

  final String label;
  final VoidCallback? onPressed;
  final IconData? icon;
  final Color? tone;

  @override
  Widget build(BuildContext context) {
    final tone = this.tone ?? context.nya.textSoft;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onPressed,
        child: Container(
          height: 42,
          padding: const EdgeInsets.symmetric(horizontal: 18),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            color: context.nya.surfaceRaised,
            border: Border.all(color: context.nya.borderStrong),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (icon != null) ...[
                Icon(icon, size: 16, color: tone),
                const SizedBox(width: 8),
              ],
              Text(
                label,
                style: context.nya.body.copyWith(
                  color: tone,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

extension DesktopPaletteContext on BuildContext {
  DesktopPalette get nya => DesktopPalette(Theme.of(this).brightness);
}

class DesktopPalette {
  const DesktopPalette(this.brightness);
  final Brightness brightness;
  bool get _dark => brightness == Brightness.dark;
  Color get background =>
      _dark ? NyaColors.background : const Color(0xFFF4F6FA);
  Color get sidebar => _dark ? NyaColors.sidebar : const Color(0xFFE9EEF6);
  Color get surface => _dark ? NyaColors.surface : const Color(0xFFFFFFFF);
  Color get surfaceRaised =>
      _dark ? NyaColors.surfaceRaised : const Color(0xFFF1F4FA);
  Color get surfaceHover =>
      _dark ? NyaColors.surfaceHover : const Color(0xFFDDE6F5);
  Color get selected => _dark ? NyaColors.selected : const Color(0xFFC9DDFD);
  Color get border => _dark ? NyaColors.border : const Color(0xFFCED6E3);
  Color get borderStrong =>
      _dark ? NyaColors.borderStrong : const Color(0xFF9BAABD);
  Color get primary => _dark ? NyaColors.primary : const Color(0xFF235BCE);
  Color get accent => _dark ? NyaColors.accent : const Color(0xFF006F63);
  Color get danger => _dark ? NyaColors.danger : const Color(0xFFB22032);
  Color get warning => _dark ? NyaColors.warning : const Color(0xFF885100);
  Color get text => _dark ? NyaColors.text : const Color(0xFF182134);
  Color get textSoft => _dark ? NyaColors.textSoft : const Color(0xFF33435B);
  Color get textMuted => _dark ? NyaColors.textMuted : const Color(0xFF53627A);
  TextStyle get display => NyaText.display.copyWith(color: text);
  TextStyle get cardTitle => NyaText.cardTitle.copyWith(color: text);
  TextStyle get body => NyaText.body.copyWith(color: textSoft);
  TextStyle get label => NyaText.label.copyWith(color: textMuted);
  TextStyle get title => NyaText.title.copyWith(color: text);
  TextStyle get mono => NyaText.mono.copyWith(color: text);
  TextStyle get code => NyaText.code.copyWith(color: text);
}

class NyaCard extends StatelessWidget {
  const NyaCard({
    super.key,
    required this.title,
    required this.child,
    this.icon,
  });
  final String title;
  final Widget child;
  final IconData? icon;
  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (icon != null) ...[
                Icon(icon, color: Theme.of(context).colorScheme.primary),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  title,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          child,
        ],
      ),
    ),
  );
}

class PageFrame extends StatelessWidget {
  const PageFrame({
    super.key,
    required this.title,
    required this.children,
    this.actions = const [],
  });
  final String title;
  final List<Widget> children;
  final List<Widget> actions;
  @override
  Widget build(BuildContext context) => CustomScrollView(
    slivers: [
      SliverAppBar(
        pinned: true,
        title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: actions,
        backgroundColor: Theme.of(context).scaffoldBackgroundColor,
      ),
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        sliver: SliverList.list(
          children: children
              .map(
                (w) => Padding(
                  padding: const EdgeInsets.only(bottom: 14),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 680),
                      child: SizedBox(width: double.infinity, child: w),
                    ),
                  ),
                ),
              )
              .toList(),
        ),
      ),
    ],
  );
}

class StatusPill extends StatelessWidget {
  const StatusPill({super.key, required this.online, this.connecting = false});
  final bool online, connecting;
  @override
  Widget build(BuildContext context) {
    final t = NyaStrings(Localizations.localeOf(context));
    final scheme = Theme.of(context).colorScheme;
    final (background, foreground) = online
        ? (scheme.secondaryContainer, scheme.onSecondaryContainer)
        : (scheme.surfaceContainerHighest, scheme.onSurfaceVariant);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              color: foreground,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 7),
          Text(
            t.text(
              online
                  ? 'online'
                  : connecting
                  ? 'connecting'
                  : 'offline',
            ),
            style: TextStyle(color: foreground, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}
