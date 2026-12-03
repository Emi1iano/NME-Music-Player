import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio_background/just_audio_background.dart';

import 'screens/home_shell.dart';
import 'services/appearance.dart';
import 'services/app_log.dart';
import 'services/backend.dart';
import 'services/library.dart';
import 'services/player.dart';
import 'services/playlists.dart';
import 'services/stats.dart';
import 'theme.dart';

// 1. The entry point of your Flutter application
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Start the debug log first so it can record problems during startup.
  await AppLog.instance.init();

  // Send every uncaught error to the debug log (Settings → Debug log).
  // FlutterError.onError = errors while drawing widgets.
  FlutterError.onError = (details) {
    FlutterError.presentError(details); // still show it in the console
    AppLog.instance.error('UI error', details.exception, details.stack);
  };
  // PlatformDispatcher.onError = any other uncaught error (async code, plugins).
  PlatformDispatcher.instance.onError = (error, stack) {
    AppLog.instance.error('Uncaught error', error, stack);
    return true; // handled: don't crash the app
  };

  // Background playback + lock screen / notification controls.
  await JustAudioBackground.init(
    androidNotificationChannelId: 'com.example.phone.audio',
    androidNotificationChannelName: 'Music playback',
    androidNotificationOngoing: true,
  );

  // Load everything saved on the phone before showing the first screen.
  // Stats first, because the player writes into it as soon as music plays.
  await Appearance.instance.init();
  await Stats.instance.init();
  await Player.instance.init();
  await Playlists.instance.init();
  await Library.instance.init();
  // Load Emiliano's backend library (libbackend.so) and point it at our data
  // folder. Must run after Library.init, which decides where that folder is.
  await Backend.instance.init(Library.instance.baseDir);
  Stats.instance.finishMigration(backendLoaded: Backend.instance.available);
  // Don't block startup on the folder scan; the list fills in when it's done.
  Library.instance.scan();

  runApp(const NmeMusicApp());
}

// 2. The root widget of your app setting up basic configuration/theming.
// It's Stateful only so it can watch the app lifecycle (foreground/background).
class NmeMusicApp extends StatefulWidget {
  const NmeMusicApp({super.key});

  @override
  State<NmeMusicApp> createState() => _NmeMusicAppState();
}

class _NmeMusicAppState extends State<NmeMusicApp> with WidgetsBindingObserver {
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    Appearance.instance.addListener(_appearanceChanged);
    WidgetsBinding.instance.addObserver(
      this,
    ); // for the phone's light/dark switch
    HardwareKeyboard.instance.addHandler(_onKey);
    // Save listening stats right away when the app goes to the background.
    _lifecycle = AppLifecycleListener(
      onPause: () async {
        AppLog.instance.info('App went to background');
        await Stats.instance.flush();
        // Also give the backend's song table what it doesn't have yet, so
        // the numbers are safe there too.
        await Backend.instance.pushStats();
      },
      onResume: () {
        AppLog.instance.info('App came back to foreground');
        // Pick up songs added while the app was away (e.g. copied over USB).
        Library.instance.scan();
      },
      onDetach: Stats.instance.flush,
    );
  }

  @override
  void dispose() {
    Appearance.instance.removeListener(_appearanceChanged);
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_onKey);
    _lifecycle.dispose();
    super.dispose();
  }

  /// The phone switched between light and dark mode (matters in System mode).
  @override
  void didChangePlatformBrightness() =>
      Appearance.instance.systemBrightnessChanged();

  /// Spacebar plays/pauses (a keyboard on the PC, or one plugged into a
  /// phone), unless you're typing in a text box such as search.
  bool _onKey(KeyEvent event) {
    if (event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.space)
      return false;
    final focused = FocusManager.instance.primaryFocus?.context?.widget;
    if (focused is EditableText) return false; // a space for the text box
    if (Player.instance.currentTrack == null) return false; // nothing loaded
    Player.instance.togglePlay();
    return true; // handled: don't also "press" the focused button
  }

  /// A Settings → Appearance option changed (e.g. the accent color): rebuild
  /// every screen, including pages open on top like Settings itself, so the
  /// change shows everywhere at once without losing your place.
  void _appearanceChanged() {
    void rebuild(Element element) {
      element.markNeedsBuild();
      element.visitChildren(rebuild);
    }

    (context as Element).visitChildren(rebuild);
    setState(() {}); // new theme colors
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'NME Music Player',
      debugShowCheckedModeBanner: false,
      // Light or dark (Settings → Appearance → Mode); theme.dart picks the
      // colors, so one theme is enough.
      theme: buildTheme(),
      // Status bar icons: dark on the light theme, light on the dark one.
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: Appearance.instance.isLight
            ? SystemUiOverlayStyle.dark
            : SystemUiOverlayStyle.light,
        child: child!,
      ),
      home: const HomeShell(), // 3. The tabbed home screen (Songs/Albums/Artists/Playlists)
    );
  }
}
