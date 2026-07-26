import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

abstract final class MellonColors {
  static const ink = Color(0xFF171717);
  static const forest = Color(0xFF202020);
  static const moss = Color(0xFF3D6B5A);
  static const mint = Color(0xFFEDEFEF);
  static const paper = Color(0xFFFFFFFF);
  static const canvas = Color(0xFFF7F7F7);
  static const tangerine = Color(0xFFB85D32);
  static const gold = Color(0xFFEAC66E);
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
        fontSize: 32,
        height: 1.1,
        fontWeight: FontWeight.w700,
        letterSpacing: -1,
        color: MellonColors.ink,
      ),
      headlineSmall: TextStyle(
        fontSize: 20,
        fontWeight: FontWeight.w700,
        letterSpacing: -0.25,
        color: MellonColors.ink,
      ),
      titleLarge: TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: MellonColors.ink,
      ),
      bodyLarge: TextStyle(fontSize: 15, height: 1.5, color: MellonColors.ink),
      bodyMedium: TextStyle(fontSize: 14, height: 1.4, color: MellonColors.ink),
      labelLarge: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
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
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: MellonColors.ink.withValues(alpha: 0.08)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white.withValues(alpha: 0.85),
      contentPadding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: MellonColors.ink.withValues(alpha: 0.12)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: const BorderSide(color: MellonColors.moss, width: 1.5),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(40, 40),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        textStyle: const TextStyle(fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(40, 40),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        side: BorderSide(color: MellonColors.ink.withValues(alpha: 0.18)),
      ),
    ),
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        minimumSize: const Size(40, 40),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    ),
    listTileTheme: const ListTileThemeData(
      dense: true,
      horizontalTitleGap: 9,
      contentPadding: EdgeInsets.symmetric(horizontal: 10),
    ),
    visualDensity: VisualDensity.compact,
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
