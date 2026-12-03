import 'package:flutter/material.dart' show Color, ThemeMode;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:shared_preferences/shared_preferences.dart';

/// How tall the song rows are (Settings → Appearance → Song rows).
enum RowSize {
  small('Small'),
  medium('Medium'),
  large('Large');

  const RowSize(this.label);
  final String label;
}

/// The look-and-feel switches in Settings → Appearance. Each one is saved on
/// the phone, and screens showing that part rebuild as soon as it's flipped.
/// The app always uses the Glass style (a soft accent glow behind frosted,
/// see-through cards and bars).
class Appearance extends ChangeNotifier {
  // Singleton: one shared set of choices (Appearance.instance).
  Appearance._();
  static final Appearance instance = Appearance._();

  SharedPreferences? _prefs;

  /// The app's main color choices (Settings → Appearance → Accent color).
  /// All are light enough to stand out on a dark background; in light mode
  /// the app uses a deeper shade of the same color (see AppColors.accent).
  static const accentChoices = <(String, Color)>[
    ('Purple', Color(0xFF8B7CFF)),
    ('Blue', Color(0xFF5B9DFF)),
    ('Teal', Color(0xFF2EC4B6)),
    ('Green', Color(0xFF4CC36B)),
    ('Orange', Color(0xFFFF8A3D)),
    ('Pink', Color(0xFFFF6FAE)),
    ('Red', Color(0xFFFF5C5C)),
  ];

  /// Background choices (Settings → Appearance → Background): the dark
  /// color, and the light one used in light mode. Cards and sheets are
  /// derived from it. The dark color is what's saved.
  static const backgroundChoices = <(String, Color, Color)>[
    ('Midnight', Color(0xFF0E0E11), Color(0xFFF4F4F7)),
    ('Black', Color(0xFF000000), Color(0xFFFFFFFF)),
    ('Navy', Color(0xFF0B1022), Color(0xFFEDF1FA)),
    ('Plum', Color(0xFF17101F), Color(0xFFF5EFF8)),
    ('Forest', Color(0xFF0C1712), Color(0xFFEEF5F0)),
    ('Mocha', Color(0xFF1A1411), Color(0xFFF7F1EC)),
    ('Slate', Color(0xFF161A20), Color(0xFFEEF1F4)),
  ];

  /// The chosen background (its dark color; see [backgroundChoices]).
  Color get background => Color(
    _prefs?.getInt('appearance_background') ??
        backgroundChoices.first.$2.toARGB32(),
  );
  set background(Color color) {
    _prefs?.setInt('appearance_background', color.toARGB32());
    notifyListeners();
  }

  /// A background choice as it looks right now: [dark] itself, or its light
  /// partner in light mode.
  Color shownBackground(Color dark) {
    if (!isLight) return dark;
    return backgroundChoices
            .where((c) => c.$2.toARGB32() == dark.toARGB32())
            .firstOrNull
            ?.$3 ??
        backgroundChoices.first.$3;
  }

  /// Light, dark, or follow the phone's own setting (System, the default).
  ThemeMode get themeMode =>
      ThemeMode.values.asNameMap()[_prefs?.getString('appearance_themeMode')] ??
      ThemeMode.system;
  set themeMode(ThemeMode mode) {
    _prefs?.setString('appearance_themeMode', mode.name);
    notifyListeners();
  }

  /// True when the app is showing its light colors right now.
  bool get isLight => switch (themeMode) {
    ThemeMode.light => true,
    ThemeMode.dark => false,
    ThemeMode.system =>
      PlatformDispatcher.instance.platformBrightness == Brightness.light,
  };

  /// The phone switched between light and dark: in System mode, redraw.
  void systemBrightnessChanged() {
    if (themeMode == ThemeMode.system) notifyListeners();
  }

  /// The app's main color (buttons, highlights, the playing song...).
  Color get accent => Color(
    _prefs?.getInt('appearance_accent') ?? accentChoices.first.$2.toARGB32(),
  );
  set accent(Color color) {
    _prefs?.setInt('appearance_accent', color.toARGB32());
    notifyListeners();
  }

  /// Now Playing's background takes the color of the song's cover.
  bool get coverColors => _get('coverColors');
  set coverColors(bool on) => _set('coverColors', on);

  /// Playlist pictures are a 2x2 grid of their first four songs' covers.
  bool get playlistGrid => _get('playlistGrid');
  set playlistGrid(bool on) => _set('playlistGrid', on);

  /// The A–Z strip on the right edge of the Songs tab. On by default.
  bool get letterScroller => _get('letterScroller');
  set letterScroller(bool on) => _set('letterScroller', on);

  /// Swipe a song row: right for Play next, left for Delete. On by default.
  bool get swipeActions => _get('swipeActions');
  set swipeActions(bool on) => _set('swipeActions', on);

  /// Light vibration on long-press, swipes, delete and sync complete.
  bool get vibration => _get('vibration');
  set vibration(bool on) => _set('vibration', on);

  /// How tall song rows are. Small (the old "compact" rows) by default.
  RowSize get rowSize =>
      RowSize.values.asNameMap()[_prefs?.getString('appearance_rowSize')] ??
      RowSize.small;
  set rowSize(RowSize size) {
    _prefs?.setString('appearance_rowSize', size.name);
    notifyListeners();
  }

  /// Loads the saved choices at startup (switches are on until changed).
  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
  }

  /// A light vibration, if "Vibration" is on. [tick] is the tiny one used
  /// while dragging along the A–Z scroller.
  void vibrate({bool tick = false}) {
    if (!vibration) return;
    tick ? HapticFeedback.selectionClick() : HapticFeedback.mediumImpact();
  }

  bool _get(String name, {bool fallback = true}) =>
      _prefs?.getBool('appearance_$name') ?? fallback;

  void _set(String name, bool on) {
    _prefs?.setBool('appearance_$name', on);
    notifyListeners();
  }
}

/// Corner radius for [base], made rounder for the Glass look (Apple
/// Music-like).
double rounded(double base) => base * 1.75;
