import 'package:material_ui/material_ui.dart';

/// Compile-time desktop skin switch.
///
/// The Windows desktop build is compiled with `--dart-define=DESKTOP_SKIN=true`
/// and uses a quiet, minimal "soft light" design: one warm-graphite neutral
/// palette + jade accent, hairline surfaces, soft shadows and gentle motion.
/// The web build keeps the original deep-space skin (and its verified E2E
/// layout) untouched unless the same define is passed.
const bool kDesktopMinimal = bool.fromEnvironment('DESKTOP_SKIN', defaultValue: false);

/// Galaxy design tokens.
///
/// Legacy web build: deep-space neon palette.
/// Desktop minimal build: warm graphite + soft jade; semantic slots stay the
/// same names so every page automatically follows the quieter palette.
class GColors {
  static const bg0 = kDesktopMinimal ? Color(0xFF0A0B0D) : Color(0xFF050814);
  static const bg1 = kDesktopMinimal ? Color(0xFF0E1013) : Color(0xFF0A1024);
  static const bg2 = kDesktopMinimal ? Color(0xFF13161A) : Color(0xFF101A36);
  static const panel = kDesktopMinimal ? Color(0xFF121418) : Color(0xFF111A33);
  static const surface = kDesktopMinimal ? Color(0xFF15171B) : Color(0xFF111A33);
  static const surfaceHigh = kDesktopMinimal ? Color(0xFF1A1D22) : Color(0xFF16213D);

  static const cyan = kDesktopMinimal ? Color(0xFF8FDFC3) : Color(0xFF38E8FF);
  static const sky = kDesktopMinimal ? Color(0xFF9CB8D4) : Color(0xFF38BDF8);
  static const violet = kDesktopMinimal ? Color(0xFFA9A7C9) : Color(0xFF8B5CF6);
  static const purple = kDesktopMinimal ? Color(0xFF918EB8) : Color(0xFF6366F1);
  static const pink = kDesktopMinimal ? Color(0xFFD3A6AE) : Color(0xFFF472B6);
  static const amber = kDesktopMinimal ? Color(0xFFDFC28B) : Color(0xFFFBBF24);
  static const mint = kDesktopMinimal ? Color(0xFF8FDFC3) : Color(0xFF34D399);
  static const coral = kDesktopMinimal ? Color(0xFFDE9A92) : Color(0xFFFB7185);

  static const text = kDesktopMinimal ? Color(0xFFF2F0EA) : Color(0xFFEEF2FF);
  static const textSoft = kDesktopMinimal ? Color(0xFFB8B5AE) : Color(0xFFB8C4E0);
  static const muted = kDesktopMinimal ? Color(0xFF7C7B76) : Color(0xFF7E8CA8);
  static const stroke = kDesktopMinimal ? Color(0x1FFFFFFF) : Color(0x2A8EA8FF);

  /// Desktop accent (soft jade); legacy keeps cyan.
  static const accent = kDesktopMinimal ? Color(0xFF8FDFC3) : Color(0xFF38E8FF);
  static const hairline = Color(0x12FFFFFF);
  static const hairlineStrong = Color(0x22FFFFFF);

  /// Muted duotone pairs for avatars / star-map nodes.
  static const avatarPairs = kDesktopMinimal
      ? <List<Color>>[
          [Color(0xFF8FDFC3), Color(0xFF5E8F84)],
          [Color(0xFFDFC28B), Color(0xFFA9856B)],
          [Color(0xFF9CB8D4), Color(0xFF657D9B)],
          [Color(0xFFD3A6AE), Color(0xFF9C7380)],
          [Color(0xFFA9A7C9), Color(0xFF76749B)],
          [Color(0xFF8FDFC3), Color(0xFF6B93B8)],
        ]
      : <List<Color>>[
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
  if (kDesktopMinimal) return _buildMinimalTheme(fontFamilyFallback);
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

/// Quiet desktop theme: warm graphite surfaces, hairline borders, soft jade
/// focus, generous radius, restrained shadows. No neon, no gradients in text.
ThemeData _buildMinimalTheme(List<String> fontFamilyFallback) {
  final base = ThemeData.dark(useMaterial3: true);
  const radius = 10.0;
  return base.copyWith(
    scaffoldBackgroundColor: GColors.bg0,
    canvasColor: GColors.bg0,
    cardColor: GColors.panel,
    primaryColor: GColors.accent,
    colorScheme: const ColorScheme.dark(
      primary: Color(0xFF8FDFC3),
      onPrimary: Color(0xFF08130F),
      secondary: Color(0xFF9CB8D4),
      onSecondary: Color(0xFF0B1117),
      tertiary: Color(0xFFDFC28B),
      surface: Color(0xFF121418),
      onSurface: Color(0xFFF2F0EA),
      error: Color(0xFFDE9A92),
      outline: Color(0xFF2A2D33),
    ),
    textTheme: base.textTheme.apply(fontFamilyFallback: fontFamilyFallback).copyWith(
          titleLarge: base.textTheme.titleLarge?.copyWith(color: GColors.text, fontWeight: FontWeight.w700, letterSpacing: 0.1),
          titleMedium: base.textTheme.titleMedium?.copyWith(color: GColors.text, fontWeight: FontWeight.w600),
          bodyMedium: base.textTheme.bodyMedium?.copyWith(color: GColors.textSoft, height: 1.55),
          bodySmall: base.textTheme.bodySmall?.copyWith(color: GColors.muted, height: 1.4),
        ),
    dividerColor: const Color(0x14FFFFFF),
    splashColor: GColors.accent.withValues(alpha: 0.06),
    highlightColor: GColors.accent.withValues(alpha: 0.04),
    hoverColor: Colors.white.withValues(alpha: 0.035),
    sliderTheme: base.sliderTheme.copyWith(
      activeTrackColor: GColors.accent,
      inactiveTrackColor: Colors.white.withValues(alpha: 0.08),
      thumbColor: const Color(0xFFF2F0EA),
      overlayColor: GColors.accent.withValues(alpha: 0.14),
      trackHeight: 3.5,
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: const Color(0xFF15171B),
      hintStyle: const TextStyle(color: Color(0xFF74736E), fontSize: 12.5),
      labelStyle: const TextStyle(color: GColors.textSoft, fontSize: 12.5),
      contentPadding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(radius), borderSide: const BorderSide(color: Color(0x24FFFFFF))),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(radius), borderSide: const BorderSide(color: Color(0x24FFFFFF))),
      focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(radius), borderSide: BorderSide(color: GColors.accent.withValues(alpha: 0.62), width: 1.2)),
      errorBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(radius), borderSide: BorderSide(color: GColors.coral.withValues(alpha: 0.8))),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: const Color(0xF21B1D22),
      contentTextStyle: const TextStyle(color: GColors.text, fontSize: 12.5),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: const BorderSide(color: Color(0x1FFFFFFF))),
      behavior: SnackBarBehavior.floating,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: const Color(0xFF131519),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20), side: const BorderSide(color: Color(0x1FFFFFFF))),
    ),
    tooltipTheme: TooltipThemeData(
      decoration: BoxDecoration(color: const Color(0xF21D2025), borderRadius: BorderRadius.circular(8), border: Border.all(color: const Color(0x1FFFFFFF))),
      textStyle: const TextStyle(color: Color(0xFFEDEBE5), fontSize: 11.5),
    ),
    chipTheme: base.chipTheme.copyWith(
      backgroundColor: Colors.white.withValues(alpha: 0.04),
      side: const BorderSide(color: Color(0x1FFFFFFF)),
      labelStyle: const TextStyle(color: GColors.textSoft, fontSize: 11.5),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thickness: WidgetStateProperty.all(5),
      radius: const Radius.circular(4),
      thumbColor: WidgetStateProperty.all(const Color(0x26FFFFFF)),
    ),
  );
}
