import 'package:flutter/material.dart';

import 'services/appearance.dart';

// All the app's colors in one place, so the look can be changed by editing
// this file only. (0xFF = fully opaque, then the usual RRGGBB hex color.)
// Every color follows light / dark mode (Settings → Appearance → Mode).
class AppColors {
  static bool get _light => Appearance.instance.isLight;

  // The background is picked in Settings → Appearance; cards ("surface"),
  // raised parts ("surfaceHigh") and lines are the same color, a little
  // lighter (dark mode) or darker (light mode), and see-through (Glass).
  static Color get background =>
      Appearance.instance.shownBackground(Appearance.instance.background);
  static Color get surface => _raised(0.05).withValues(alpha: 0.70);
  static Color get surfaceHigh => _raised(0.10).withValues(alpha: 0.72);
  // Sheets and dialogs sit on top of other content, so they stay nearly solid.
  static Color get sheet =>
      (_light ? Color.lerp(background, Colors.white, 0.6)! : _raised(0.05))
          .withValues(alpha: 0.94);
  // The accent is picked in Settings → Appearance. The choices are bright
  // for dark backgrounds, so light mode uses a deeper shade of it.
  static Color get accent =>
      _light ? _deeper(Appearance.instance.accent) : Appearance.instance.accent;
  // Text/icons drawn ON the accent: white or near-black, whichever reads better.
  static Color get onAccent => _readableOn(accent);
  static Color get textPrimary =>
      _light ? const Color(0xFF17171C) : const Color(0xFFF2F2F5);
  static Color get textSecondary =>
      _light ? const Color(0xFF5F5F6B) : const Color(0xFF9A9AA5);
  static Color get divider => _raised(0.12);
  // The thin edge around floating glass shapes.
  static Color get glassEdge => _light
      ? Colors.black.withValues(alpha: 0.06)
      : Colors.white.withValues(alpha: 0.10);

  static Color _raised(double amount) =>
      Color.lerp(background, _light ? Colors.black : Colors.white, amount)!;

  static Color _deeper(Color c) {
    final hsl = HSLColor.fromColor(c);
    return hsl.withLightness((hsl.lightness - 0.16).clamp(0.30, 1.0)).toColor();
  }

  static Color _readableOn(Color c) {
    const dark = Color(0xFF111114);
    final l = c.computeLuminance();
    final onWhite = 1.05 / (l + 0.05);
    final onDark = (l + 0.05) / (dark.computeLuminance() + 0.05);
    return onWhite >= onDark ? Colors.white : dark;
  }
}

// Builds the Material 3 theme (light or dark) used by MaterialApp in main.dart.
// Setting styles here (nav bar, slider, sheets...) means individual screens
// don't have to style each widget themselves.
ThemeData buildTheme() {
  final scheme =
      ColorScheme.fromSeed(
        seedColor: AppColors.accent,
        brightness: Appearance.instance.isLight
            ? Brightness.light
            : Brightness.dark,
      ).copyWith(
        primary: AppColors.accent,
        onPrimary: AppColors.onAccent,
        surface: AppColors.background,
        surfaceContainer: AppColors.surface,
        surfaceContainerHigh: AppColors.surfaceHigh,
        onSurface: AppColors.textPrimary,
        onSurfaceVariant: AppColors.textSecondary,
        outlineVariant: AppColors.divider,
      );

  return ThemeData(
    useMaterial3: true,
    brightness: Appearance.instance.isLight
        ? Brightness.light
        : Brightness.dark,
    colorScheme: scheme,
    scaffoldBackgroundColor: AppColors.background,
    dividerColor: AppColors.divider,
    appBarTheme: AppBarTheme(
      backgroundColor: AppColors.background,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: AppColors.surface,
      indicatorColor: AppColors.accent.withValues(alpha: 0.18),
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      height: 68,
      iconTheme: WidgetStateProperty.resolveWith(
        (states) => IconThemeData(
          color: states.contains(WidgetState.selected)
              ? AppColors.accent
              : AppColors.textSecondary,
        ),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (states) => TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w500,
          color: states.contains(WidgetState.selected)
              ? AppColors.accent
              : AppColors.textSecondary,
        ),
      ),
    ),
    sliderTheme: SliderThemeData(
      trackHeight: 4,
      activeTrackColor: AppColors.textPrimary,
      inactiveTrackColor: AppColors.surfaceHigh,
      thumbColor: AppColors.textPrimary,
      overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
      thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: AppColors.sheet,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(36)),
      ),
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: AppColors.sheet,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(36)),
    ),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
  );
}
