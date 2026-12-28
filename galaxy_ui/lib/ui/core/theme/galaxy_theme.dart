import 'package:material_ui/material_ui.dart';

/// Galaxy deep-space design tokens.
class GColors {
  static const bg0 = Color(0xFF050814);
  static const bg1 = Color(0xFF0A1024);
  static const bg2 = Color(0xFF101A36);
  static const panel = Color(0xFF111A33);
  static const cyan = Color(0xFF38E8FF);
  static const sky = Color(0xFF38BDF8);
  static const violet = Color(0xFF8B5CF6);
  static const purple = Color(0xFF6366F1);
  static const pink = Color(0xFFF472B6);
  static const amber = Color(0xFFFBBF24);
  static const mint = Color(0xFF34D399);
  static const coral = Color(0xFFFB7185);
  static const text = Color(0xFFEEF2FF);
  static const textSoft = Color(0xFFB8C4E0);
  static const muted = Color(0xFF7E8CA8);
  static const stroke = Color(0x2A8EA8FF);

  static const avatarPairs = <List<Color>>[
    [Color(0xFF38E8FF), Color(0xFF6366F1)],
    [Color(0xFFF472B6), Color(0xFF8B5CF6)],
    [Color(0xFF34D399), Color(0xFF0EA5E9)],
    [Color(0xFFFBBF24), Color(0xFFF43F5E)],
    [Color(0xFFA78BFA), Color(0xFFEC4899)],
    [Color(0xFF60A5FA), Color(0xFF2DD4BF)],
  ];

  static Color accentFor(int index) => avatarPairs[index.abs() % avatarPairs.length][0];
  static LinearGradient gradientFor(int index) {
    final p = avatarPairs[index.abs() % avatarPairs.length];
    return LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: p);
  }
}

ThemeData buildGalaxyTheme() {
  const fontFamilyFallback = <String>['Microsoft YaHei', 'PingFang SC', 'Segoe UI', 'sans-serif'];
  final base = ThemeData.dark(useMaterial3: true);
  return base.copyWith(
    scaffoldBackgroundColor: GColors.bg0,
    canvasColor: GColors.bg0,
    cardColor: GColors.panel,
    primaryColor: GColors.cyan,
    colorScheme: const ColorScheme.dark(
      primary: GColors.cyan,
      onPrimary: Color(0xFF04121C),
      secondary: GColors.violet,
      onSecondary: Colors.white,
      tertiary: GColors.pink,
      surface: GColors.panel,
      onSurface: GColors.text,
      error: GColors.coral,
    ),
    textTheme: base.textTheme.apply(fontFamilyFallback: fontFamilyFallback).copyWith(
          titleLarge: base.textTheme.titleLarge?.copyWith(color: GColors.text, fontWeight: FontWeight.w700, letterSpacing: 0.3),
          titleMedium: base.textTheme.titleMedium?.copyWith(color: GColors.text, fontWeight: FontWeight.w600),
          bodyMedium: base.textTheme.bodyMedium?.copyWith(color: GColors.textSoft, height: 1.45),
          bodySmall: base.textTheme.bodySmall?.copyWith(color: GColors.muted, height: 1.35),
        ),
    dividerColor: GColors.stroke,
    splashColor: GColors.cyan.withValues(alpha: 0.08),
    highlightColor: GColors.cyan.withValues(alpha: 0.05),
    hoverColor: Colors.white.withValues(alpha: 0.04),
    sliderTheme: base.sliderTheme.copyWith(
      activeTrackColor: GColors.cyan,
      inactiveTrackColor: Colors.white.withValues(alpha: 0.10),
      thumbColor: Colors.white,
      overlayColor: GColors.cyan.withValues(alpha: 0.18),
      trackHeight: 4.5,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7.5),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white.withValues(alpha: 0.045),
      hintStyle: const TextStyle(color: GColors.muted, fontSize: 13),
      labelStyle: const TextStyle(color: GColors.textSoft, fontSize: 13),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.10))),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide(color: Colors.white.withValues(alpha: 0.10))),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: GColors.cyan, width: 1.5)),
      errorBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: GColors.coral)),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: const Color(0xEE162347),
      contentTextStyle: const TextStyle(color: GColors.text),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: GColors.cyan.withValues(alpha: 0.35))),
      behavior: SnackBarBehavior.floating,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: const Color(0xF20D1630),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24), side: BorderSide(color: GColors.cyan.withValues(alpha: 0.25))),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(color: const Color(0xF2182550), borderRadius: BorderRadius.circular(10), border: Border.all(color: GColors.stroke)),
      textStyle: const TextStyle(color: GColors.text, fontSize: 12),
    ),
    chipTheme: base.chipTheme.copyWith(
      backgroundColor: Colors.white.withValues(alpha: 0.06),
      side: BorderSide(color: Colors.white.withValues(alpha: 0.10)),
      labelStyle: const TextStyle(color: GColors.textSoft, fontSize: 12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
  );
}
