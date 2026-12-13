import 'package:flutter/material.dart';

/// The phone keeps its own look: a brighter seed colour, 18 px cards and a
/// near-black work area. It is deliberately separate from the desktop palette
/// in design.dart so sharing widgets never restyles the phone shell.
class NyaTheme {
  static ThemeData create(Brightness brightness) {
    final dark = brightness == Brightness.dark;
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF4757E8),
      brightness: brightness,
      primary: dark ? const Color(0xFF9EA8FF) : const Color(0xFF4757E8),
      secondary: dark ? const Color(0xFF2DD4BF) : const Color(0xFF0B8A7E),
      surface: dark ? const Color(0xFF131624) : Colors.white,
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      scaffoldBackgroundColor: dark
          ? const Color(0xFF0D0F18)
          : const Color(0xFFEEF3F6),
      appBarTheme: AppBarTheme(
        backgroundColor: dark
            ? const Color(0xFF0D0F18)
            : const Color(0xFFEEF3F6),
        elevation: 0,
      ),
      cardTheme: CardThemeData(
        color: scheme.surface,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: dark ? const Color(0xFF1A1F33) : const Color(0xFFF1F4FA),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide.none,
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: scheme.surface,
        indicatorColor: scheme.primaryContainer,
      ),
    );
  }
}
