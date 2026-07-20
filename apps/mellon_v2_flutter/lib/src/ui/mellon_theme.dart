import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

abstract final class MellonColors {
  static const ink = Color(0xFF132922);
  static const forest = Color(0xFF173F35);
  static const moss = Color(0xFF4E7A65);
  static const mint = Color(0xFFD6E7DD);
  static const paper = Color(0xFFF7F4EC);
  static const canvas = Color(0xFFECE8DE);
  static const tangerine = Color(0xFFE77439);
  static const gold = Color(0xFFF3C96B);
  static const danger = Color(0xFFB93838);
}

ThemeData buildMellonTheme() {
  final scheme = ColorScheme.fromSeed(
    seedColor: MellonColors.forest,
    brightness: Brightness.light,
    primary: MellonColors.forest,
    secondary: MellonColors.tangerine,
    surface: MellonColors.paper,
    error: MellonColors.danger,
  );
  return ThemeData(
    useMaterial3: true,
    colorScheme: scheme,
    scaffoldBackgroundColor: MellonColors.paper,
    fontFamily: kIsWeb ? 'Roboto' : 'Avenir Next',
    textTheme: const TextTheme(
      displaySmall: TextStyle(
        fontSize: 36,
        height: 1.08,
        fontWeight: FontWeight.w700,
        letterSpacing: -1.2,
        color: MellonColors.ink,
      ),
      headlineSmall: TextStyle(
        fontSize: 24,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.4,
        color: MellonColors.ink,
      ),
      titleLarge: TextStyle(
        fontSize: 19,
        fontWeight: FontWeight.w700,
        color: MellonColors.ink,
      ),
      bodyLarge: TextStyle(fontSize: 16, height: 1.5, color: MellonColors.ink),
      bodyMedium: TextStyle(
        fontSize: 14,
        height: 1.45,
        color: MellonColors.ink,
      ),
      labelLarge: TextStyle(fontSize: 14, fontWeight: FontWeight.w700),
    ),
    appBarTheme: const AppBarTheme(
      backgroundColor: MellonColors.paper,
      foregroundColor: MellonColors.ink,
      elevation: 0,
      centerTitle: false,
      surfaceTintColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: Colors.white.withValues(alpha: 0.76),
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: MellonColors.ink.withValues(alpha: 0.09)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white.withValues(alpha: 0.85),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: MellonColors.ink.withValues(alpha: 0.12)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: const BorderSide(color: MellonColors.moss, width: 2),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(48, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        textStyle: const TextStyle(fontWeight: FontWeight.w700),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(48, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        side: BorderSide(color: MellonColors.ink.withValues(alpha: 0.18)),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(minimumSize: const Size(48, 48)),
    ),
    dividerColor: MellonColors.ink.withValues(alpha: 0.1),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(
        color: MellonColors.ink,
        borderRadius: BorderRadius.circular(8),
      ),
      textStyle: const TextStyle(color: Colors.white),
    ),
  );
}
