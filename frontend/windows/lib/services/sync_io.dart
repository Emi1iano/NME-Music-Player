import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import 'sync_outcome.dart';

typedef _Native = Int32 Function(Pointer<Utf8>);
typedef _Dart = int Function(Pointer<Utf8>);

/// Desktop bridge to backend.dll, Emiliano's Zig backend (backend/simple1 in
/// this repo). The app does NOT change the backend; it only speaks the
/// backend's own command API:
///   add "C:\path\song.mp3"      put a song (or folder) in the backend's song table
///   sync [key]                  pair with the other device and exchange songs
///   sync_new_key                make a new key (saved in key.txt)
///   resettable / resetchanges   forget the song table / pending changes
///
/// The backend works under the current folder (we point it at [dataDir]):
///   testing2/app/music/            the songs (this is the app's music folder)
///   testing2/app/key.txt           this device's 8-digit key
///   testing2/app/music_table.txt   every song it knows (hash + path + stats)
/// Songs are matched by hash, so a sync sends whatever the other device lacks.
/// Its relay server address is built in (backend/simple1/client.zig).
///
/// The backend reports progress only through stderr (std.debug.print), so
/// stderr is pointed at a file that we read while syncing. `sync` ends by
/// itself when both sides are done (or the relay gives up waiting).
class MusicSync {
  static const supported = true;
  static final _keyRe = RegExp(r'^[0-9]{8}$');
  static const _audio = {'.mp3', '.flac', '.wav', '.m4a', '.aac', '.ogg', '.opus', '.wma'};

  /// Where the backend keeps its files (it uses paths relative to this folder).
  static String get dataDir =>
      Platform.environment['NME_DATA_DIR'] ?? // for tests
      '${Platform.environment['LOCALAPPDATA'] ?? Directory.systemTemp.path}\\NME';

  static const _appFolder = 'testing2\\app'; // must match app_path in backend/simple1/client.zig
  static String get _appDir => '$dataDir\\$_appFolder';

  /// The music folder: the backend always keeps (and receives) songs here.
  static String defaultFolder() => '$_appDir\\music';

  /// Why the backend can't be used (null when it works).
  static String? unavailableReason;


  // ------------------------------------------------------------ files

  /// True for a relative path with '/' separators that stays inside the folder.
  static bool isSafeRelPath(String p) {
    if (p.isEmpty || p.length > 300 || p.startsWith('/')) return false;
    if (p.contains('\\') || p.contains(':') || p.codeUnits.any((c) => c < 32)) return false;
    return p.split('/').every((s) => s.isNotEmpty && s != '.' && s != '..');
  }

  /// File extensions (no dot) the app treats as songs, for file pickers.
  static List<String> get audioExtensions => [for (final e in _audio) e.substring(1)];

  static bool _isAudio(String p) {
    final dot = p.lastIndexOf('.');
    return dot >= 0 && _audio.contains(p.substring(dot).toLowerCase());
  }

  /// Audio files under [folder], as sorted relative paths with '/' separators.
  static Future<List<String>> scan(String folder) async {
    final dir = Directory(folder.replaceAll(RegExp(r'[\\/]+$'), ''));
    await dir.create(recursive: true);
    final out = <String>[];
    await for (final e in dir.list(recursive: true, followLinks: false)) {
      if (e is! File) continue;
      final rel = e.path.substring(dir.path.length + 1).replaceAll('\\', '/');
      if (_isAudio(rel) && isSafeRelPath(rel)) out.add(rel);
    }
    return out..sort();
  }

  /// Audio files under [dir], as full paths.
  static Future<List<String>> audioFilesIn(String dir) async {
    final out = <String>[];
    await for (final e in Directory(dir).list(recursive: true, followLinks: false)) {
      if (e is File && _isAudio(e.path)) out.add(e.path);
    }
    return out..sort();
  }

  /// Copies the song files in [sources] into [folder] (the library's top
  /// level). A song that's already there is left alone. Each copy goes to
  /// "<name>.part" first so a half-copied song never shows up.
  static Future<({int added, int existing, int unsupported, int failed})> importFiles(
      String folder, List<String> sources) async {
    final dir = Directory(folder.replaceAll(RegExp(r'[\\/]+$'), ''));
    await dir.create(recursive: true);
    var added = 0, existing = 0, unsupported = 0, failed = 0;
    for (final src in sources) {
      final name = src.split(RegExp(r'[\\/]')).last;
      if (!_isAudio(name) || !isSafeRelPath(name)) {
        unsupported++;
        continue;
      }
      final dest = File('${dir.path}\\$name');
      if (await dest.exists()) {
        existing++;
        continue;
      }
      final part = File('${dest.path}.part');
      try {
        await File(src).copy(part.path);
        await part.rename(dest.path);
        added++;
      } on FileSystemException {
        failed++;
        try {
          if (await part.exists()) await part.delete();
        } on FileSystemException {
          // Nothing more to clean up.
        }
      }
    }
    return (added: added, existing: existing, unsupported: unsupported, failed: failed);
  }

  static Future<void> deleteFile(String folder, String path) async {
    if (!isSafeRelPath(path)) throw ArgumentError('Path must be relative to the music folder.');
    final f = File('$folder/$path');
    if (await f.exists()) await f.delete();
  }

  /// Opens the folder in Explorer.
  static Future<void> openFolder(String folder) async {
    await Directory(folder).create(recursive: true);
    await Process.start('explorer.exe', [folder], mode: ProcessStartMode.detached);
  }

  // ------------------------------------------------------------ start-up

  static bool _ready = false;

  /// Points the backend at [dataDir], captures its messages and hides the
  /// console its `ipconfig` helper would otherwise flash. Returns a message
  /// if the backend can't be used.
  static Future<String?> init() async {
    if (_ready) return unavailableReason;
    _ready = true;
    try {
      await Directory(defaultFolder()).create(recursive: true);
      DynamicLibrary.open('backend.dll').lookupFunction<_Native, _Dart>('clientAPI');
    } catch (e) {
      return unavailableReason = 'Could not load backend.dll: $e';
    }
    // The backend uses paths relative to the current folder.
    Directory.current = dataDir;
    _hideConsole();
    _captureStderr();
    await _upgradeBackendData();
    return null;
  }

  // Bump when the backend's song table format changes.
  static const _tableVersion = '3';

  /// The backend can't read an older song table: `update backend` (needed once
  /// per format change) clears it and scans the music folder again.
  static Future<void> _upgradeBackendData() async {
    final marker = File('$_appDir\\table_version.txt');
    try {
      if (await marker.exists() && (await marker.readAsString()).trim() == _tableVersion) return;
      if (await _run('update backend') == 0) await marker.writeAsString(_tableVersion);
    } on FileSystemException {
      // No marker written: it runs again next start.
    }
  }

  static DynamicLibrary get _kernel32 => DynamicLibrary.open('kernel32.dll');

  /// The backend runs `ipconfig` to find this PC's address. A window-less app
  /// has no console, so Windows would pop one up for it every time. Giving the
  /// app a hidden console of its own stops that.
  static void _hideConsole() {
    try {
      final k = _kernel32;
      final alloc = k.lookupFunction<Int32 Function(), int Function()>('AllocConsole');
      if (alloc() == 0) return; // already has one (started from a terminal)
      final getWindow = k.lookupFunction<IntPtr Function(), int Function()>('GetConsoleWindow');
      final showWindow = DynamicLibrary.open('user32.dll')
          .lookupFunction<Int32 Function(IntPtr, Int32), int Function(int, int)>('ShowWindow');
      final hwnd = getWindow();
      if (hwnd != 0) showWindow(hwnd, 0); // SW_HIDE
    } catch (_) {
      // Worst case a console flashes during a sync.
    }
  }

  static String get _stderrPath => '$dataDir\\backend_output.txt';
  static int _stderrRead = 0;

  /// The backend prints its progress with std.debug.print (stderr), which a
  /// window-less app doesn't have: point stderr at a file we can read.
  static void _captureStderr() {
    try {
      final k = _kernel32;
      final createFile = k.lookupFunction<
          IntPtr Function(Pointer<Utf16>, Uint32, Uint32, Pointer<Void>, Uint32, Uint32, IntPtr),
          int Function(Pointer<Utf16>, int, int, Pointer<Void>, int, int, int)>('CreateFileW');
      final setStdHandle =
          k.lookupFunction<Int32 Function(Uint32, IntPtr), int Function(int, int)>('SetStdHandle');
      final path = _stderrPath.toNativeUtf16();
      try {
        // GENERIC_WRITE, share read+write, CREATE_ALWAYS (starts empty).
        final h = createFile(path, 0x40000000, 3, nullptr, 2, 0x80, 0);
        if (h == -1 || setStdHandle(0xFFFFFFF4, h) == 0) {
          unavailableReason = 'Could not capture the backend\'s messages.';
        }
      } finally {
        calloc.free(path);
      }
      _stderrRead = 0;
    } catch (e) {
      unavailableReason = 'Could not capture the backend\'s messages: $e';
    }
  }

  /// New complete lines the backend printed since the last call.
  static List<String> _newOutput() {
    try {
      final f = File(_stderrPath).openSync();
      try {
        final len = f.lengthSync();
        if (len <= _stderrRead) return const [];
        f.setPositionSync(_stderrRead);
        final bytes = f.readSync(len - _stderrRead);
        final end = bytes.lastIndexOf(10) + 1; // only whole lines
        if (end == 0) return const [];
        _stderrRead += end;
        final text = utf8.decode(bytes.sublist(0, end), allowMalformed: true);
        return [
          for (final l in text.split('\n'))
            if (l.replaceAll(_ansi, '').trim().isNotEmpty) l.replaceAll(_ansi, '').trim()
        ];
      } finally {
        f.closeSync();
      }
    } on FileSystemException {
      return const [];
    }
  }

  static final _ansi = RegExp(r'\x1B\[[0-9;]*[A-Za-z]');

  // ------------------------------------------------------------ commands

  static Future<void> _queue = Future.value();
  static bool _syncing = false;

  /// Quotes one argument so the backend reads a path with spaces as one.
  static String _quote(String v) => '"${v.replaceAll('"', r'\"')}"';

  /// Runs one backend command off the UI thread, one at a time. The backend
  /// keeps its connection in one global that every command replaces, so a
  /// command during a sync would cut the sync: those are refused (-1).
  static Future<int> _run(String command) {
    if (_syncing || unavailableReason != null) return Future.value(-1);
    final result = Completer<int>();
    _queue = _queue.then((_) async {
      try {
        result.complete(await _runInIsolate(command));
      } catch (_) {
        result.complete(-1);
      }
      _newOutput(); // keep the sync's output clean
    });
    return result.future;
  }

  /// The closure is made here, so it captures only [command] (anything else
  /// in scope, like a Completer, can't be sent to an isolate).
  static Future<int> _runInIsolate(String command) => Isolate.run(() => _call(command));

  static int _call(String command) {
    final f = DynamicLibrary.open('backend.dll').lookupFunction<_Native, _Dart>('clientAPI');
    final ptr = command.toNativeUtf8();
    try {
      return f(ptr);
    } finally {
      malloc.free(ptr);
    }
  }

  /// Tells the backend about a song ([rel] is relative to the music folder).
  /// The backend wants an absolute path.
  static Future<bool> add(String rel) async {
    if (!isSafeRelPath(rel)) return false;
    return await _run('add ${_quote(_absPath(rel))}') == 0;
  }

  static String _absPath(String rel) => '${defaultFolder()}\\${rel.replaceAll('/', '\\')}';

  /// Sets a song's play count and listening time (seconds) in the backend.
  /// Totals are set, not added, so sending them again does no harm.
  static Future<void> setStats(String rel, int plays, int seconds) async {
    if (!isSafeRelPath(rel)) return;
    final path = _quote(_absPath(rel));
    await _run('stat $path set count $plays');
    await _run('stat $path set time $seconds');
  }

  /// Deletes a song through the backend, which removes the file and records the
  /// change so the next sync deletes it on the other device too. Falls back to
  /// deleting just the file if the backend doesn't know the song.
  static Future<void> deleteSong(String folder, String rel) async {
    if (isSafeRelPath(rel)) {
      await _run('delete ${_quote(_absPath(rel))}');
    }
    await deleteFile(folder, rel);
  }

  /// Renames a song through the backend (the file, its table entry, and the
  /// change the other device gets at the next sync). [newName] is the new file
  /// name with its extension. True if the file now has the new name.
  static Future<bool> renameSong(String rel, String newName) async {
    if (!isSafeRelPath(rel) || !isSafeRelPath(newName) || newName.contains('/')) return false;
    final dir = rel.contains('/') ? rel.substring(0, rel.lastIndexOf('/') + 1) : '';
    final target = File(_absPath('$dir$newName'));
    if (await target.exists()) return false;
    await _run('rename ${_quote(_absPath(rel))} ${_quote(newName)}');
    return await target.exists() && !await File(_absPath(rel)).exists();
  }

  /// Moves a song out of the library into the backend's "removed" folder (the
  /// file is kept) and records the change so the other device removes it too.
  static Future<bool> removeSong(String rel) async {
    if (!isSafeRelPath(rel)) return false;
    await _run('remove ${_quote(_absPath(rel))}');
    return !await File(_absPath(rel)).exists();
  }

  static String get removedFolder => '$_appDir\\removed';

  /// Opens the folder holding songs removed from the library.
  static Future<void> openRemovedFolder() => openFolder(removedFolder);

  /// Has the backend scan the music folder (and the paths it was given) for
  /// songs it doesn't know yet.
  static Future<bool> rescanBackend() async => await _run('rescan') == 0;

  /// Forgets the backend's song table, change list and paths, then scans the
  /// music folder again. Play numbers are sent again at the next sync.
  static Future<bool> resetSyncData() async {
    await _run('resetchanges');
    await _run('resetpaths');
    return await _run('update backend') == 0;
  }

  /// Changes waiting for the next sync: 33-byte records (kind, song hash).
  static PendingChanges pendingChanges() {
    try {
      final b = File('$_appDir\\changes.txt').readAsBytesSync();
      var d = 0, r = 0, n = 0;
      for (var i = 0; i + 33 <= b.length; i += 33) {
        switch (b[i]) {
          case 0:
            d++;
          case 1:
            r++;
          case 2:
            n++;
        }
      }
      return PendingChanges(deletes: d, removes: r, renames: n);
    } on FileSystemException {
      return const PendingChanges();
    }
  }

  /// Every song in the backend's table, with this device's play numbers and the
  /// ones the other devices sent. Layout of music_table.txt: a count byte, that
  /// many device ids (u32), '\n'; then per song: hash (32), flags (1),
  /// plays and seconds here (u32 each), plays and seconds for each device
  /// (u32 pairs), the full path, '\n'.
  static List<SongStats> readTable() {
    final List<int> b;
    try {
      b = File('$_appDir\\music_table.txt').readAsBytesSync();
    } on FileSystemException {
      return const [];
    }
    if (b.isEmpty) return const [];
    final data = ByteData.sublistView(Uint8List.fromList(b));
    var o = 0;
    int u32() {
      final v = data.getUint32(o, Endian.little);
      o += 4;
      return v;
    }

    final out = <SongStats>[];
    final mine = _clientId();
    try {
      final n = b[o++];
      final ids = [for (var i = 0; i < n; i++) u32()];
      o++; // '\n'
      while (o + 33 + 8 <= b.length) {
        o += 32; // hash
        final flags = b[o++];
        final plays = u32();
        final secs = u32();
        final others = [
          for (final id in ids) () {
            final p = u32();
            final t = u32();
            return DeviceStats(id, p, t);
          }()
        ];
        var end = o;
        while (end < b.length && b[end] != 10) {
          end++;
        }
        final full = utf8.decode(b.sublist(o, end), allowMalformed: true);
        o = end + 1;
        out.add(SongStats(
          path: _relativeToMusic(full),
          removed: flags & 1 == 1,
          plays: plays,
          seconds: secs,
          // A slot under our own ID is a copy of our numbers, not another device.
          others: [for (final d in others) if (d.client != mine) d],
        ));
      }
    } on RangeError {
      // A half-written table: use what was read.
    }
    return out;
  }

  /// The ID the relay gave this device (client_id.txt), if it has one yet.
  static int? _clientId() {
    try {
      final b = File('$_appDir\\client_id.txt').readAsBytesSync();
      if (b.length < 4) return null;
      return ByteData.sublistView(b).getUint32(0, Endian.little);
    } on FileSystemException {
      return null;
    }
  }

  static String _relativeToMusic(String full) {
    final f = full.replaceAll('/', '\\');
    const marker = '\\music\\';
    final i = f.toLowerCase().lastIndexOf(marker);
    if (i < 0) return '';
    return f.substring(i + marker.length).replaceAll('\\', '/');
  }

  /// The backend matches songs by hash when it syncs, so its table never has to
  /// be rebuilt: nothing to do.
  static Future<bool> resetIndex() async => true;

  /// The saved key, if any.
  static Future<String?> readKey() async {
    final f = File('$_appDir\\key.txt');
    if (await f.exists()) {
      final k = (await f.readAsString()).trim();
      if (_keyRe.hasMatch(k)) return k;
    }
    return null;
  }

  /// Makes a new key (the backend saves it; we read it back).
  static Future<String?> newKey() async {
    await _run('sync_new_key');
    return readKey();
  }

  // ------------------------------------------------------------ sync

  static bool _stopRequested = false;

  // The backend's `sync` call that is still running, and its key. Stopping only
  // stops waiting for it, so it must be picked up again rather than started
  // twice: two at once pair with each other instead of with the other device.
  static Future<int>? _live;
  static String? _liveKey;

  static Future<int> _startOrResume(String key) {
    final running = _live;
    if (running != null) return running;
    _liveKey = key;
    return _live = _runInIsolate('sync $key').catchError((Object _) => -1).whenComplete(() {
      _live = null;
      _liveKey = null;
    });
  }

  /// Pairs with the other device (press Sync on both with the same [key]; the
  /// relay waits a while) and exchanges the songs each side is missing.
  static Future<SyncOutcome> sync({required String key, void Function(String)? onStatus}) async {
    if (unavailableReason != null) return SyncOutcome(message: unavailableReason!);
    if (!_keyRe.hasMatch(key)) throw ArgumentError('Key must be 8 digits (0-9).');
    if (_syncing) return const SyncOutcome(message: 'A sync is already running');
    if (_live != null && _liveKey != key) {
      return SyncOutcome(
          message: 'The stopped sync with key $_liveKey is still waiting. Use that key, '
              'or close and reopen the app.');
    }
    await _queue; // let a running command finish first
    _syncing = true;
    try {
      return await _SyncRun(key, onStatus).run();
    } finally {
      _syncing = false;
    }
  }

  /// Stops waiting for a running sync. The backend can't be interrupted: it
  /// finishes on its own (the relay gives up if nobody pairs).
  static Future<void> cancel() async {
    _stopRequested = true;
  }
}

/// One `sync` call: runs it and follows its messages until it returns.
class _SyncRun {
  _SyncRun(this.key, this.onStatus);

  final String key;
  final void Function(String)? onStatus;

  static const _stuck = Duration(minutes: 5); // nothing printed for this long

  bool paired = false;
  bool serverDown = false;
  int errors = 0;
  final received = <String>[];
  String lastLine = '';
  DateTime lastActivity = DateTime.now();

  void say(String m) => onStatus?.call(m);

  Future<SyncOutcome> run() async {
    MusicSync._stopRequested = false;
    MusicSync._newOutput(); // skip older output
    say('Waiting for your other device to sync with key $key...');

    var finished = false;
    var rc = -1;
    MusicSync._startOrResume(key).then((v) {
      rc = v;
      finished = true;
    });

    var reason = '';
    while (!finished) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      for (final line in MusicSync._newOutput()) {
        _onLine(line);
      }
      if (MusicSync._stopRequested) {
        reason = 'cancelled';
        break;
      }
      if (DateTime.now().difference(lastActivity) > _stuck) {
        reason = 'stuck';
        break;
      }
    }
    for (final line in MusicSync._newOutput()) {
      _onLine(line);
    }

    final completed = finished && rc == 0 && paired && errors == 0 && !serverDown;
    return SyncOutcome(
      message: _message(rc, reason, completed),
      paired: paired,
      completed: completed,
      received: received,
    );
  }

  void _onLine(String line) {
    lastLine = line;
    lastActivity = DateTime.now();
    if (line.startsWith('Server down')) {
      serverDown = true;
    } else if (line.startsWith('Hashes Recieved')) {
      paired = true;
      say('Connected to your other device');
    } else if (line.startsWith('Recieved:')) {
      // "Recieved: <bytes> bytes: <name>"
      final i = line.indexOf('bytes:');
      final name = i < 0 ? '' : line.substring(i + 6).trim();
      if (name.isNotEmpty && !received.contains(name)) received.add(name);
      say('Received $name');
    } else if (line.startsWith('Error recieving')) {
      errors++;
    }
  }

  String _message(int rc, String reason, bool completed) {
    if (reason == 'cancelled') return 'Sync stopped';
    if (reason == 'stuck') return 'The other device stopped responding';
    if (serverDown) return 'The sync server is down or unreachable';
    if (!paired) {
      return rc == 0
          ? 'No other device synced with key $key. Press Sync on both devices '
              'within a few seconds (and check the sync server is reachable).'
          : 'Sync failed - the sync server may be offline (backend error $rc)';
    }
    if (rc != 0) return lastLine.isEmpty ? 'Sync failed (backend error $rc)' : 'Sync failed: $lastLine';
    return [
      'Synced: received ${received.length} song(s)',
      if (errors > 0) '$errors error(s)',
    ].join(' - ');
  }
}
