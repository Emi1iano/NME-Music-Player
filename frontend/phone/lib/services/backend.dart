import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'app_log.dart';
import 'appearance.dart';
import 'stats.dart';

// The C function exported by Emiliano's Zig library
// (backend/simple1/api.zig):
//   int32_t clientAPI(const char* command);   0 = ok, -1 = error
typedef _ClientApiC = Int32 Function(Pointer<Utf8> command);
typedef _ClientApiDart = int Function(Pointer<Utf8> command);

/// Where a sync is at, for the Sync panel.
enum SyncState {
  idle, // not started this session
  connecting, // key sent to the server, waiting for another device
  paired, // connected to the other device (directly or via the server)
  cancelling, // Cancel pressed: asking the backend to stop
  cancelled, // stopped by Cancel
  noPartner, // the server found no device with this key in time (it waits 20 s)
  finished, // the backend's sync returned 0
  failed, // the backend's sync returned an error
}

/// The bridge between the Flutter app and the Zig backend (libbackend.so).
///
/// The backend is a command-line style API: we send it a text command like
/// `add "/full/path/song.mp3"` and it keeps its files under the current
/// working folder (the app's data folder):
///   testing2/app/music/            the songs (also the app's Music folder)
///   testing2/app/key.txt           this device's 8-digit sync key
///   testing2/app/music_table.txt   every song it knows (hash, stats, path)
///   testing2/app/changes.txt       deletes/renames for the next sync
///
/// Commands (backend/simple1/api.zig): add, rename, delete, remove, stat,
/// rescan, sync [key], sync_new_key, resettable, resetchanges, resetpaths.
/// Paths must be ABSOLUTE; the app quotes them so spaces work.
/// `sync` blocks until the sync is over, so it runs in its own isolate; see
/// startSync.
class Backend extends ChangeNotifier {
  // Singleton: one bridge for the whole app (Backend.instance).
  Backend._();
  static final Backend instance = Backend._();

  static const _libName = 'libbackend.so';

  /// Android loads libbackend.so from the APK. On iPhone the backend is a
  /// static library (ios/backend/libbackend*.a) linked into the app; Xcode
  /// hides its symbols from a by-name lookup, so the app's Swift code
  /// (AppDelegate.swift) hands over clientAPI's address instead. 0 = not
  /// known (Android, or before init).
  static int _iosClientApi = 0;

  /// clientAPI, ready to call. [iosAddress]: _iosClientApi, passed in
  /// explicitly because background isolates don't share static fields.
  static _ClientApiDart _clientApi(int iosAddress) => Platform.isIOS
      ? Pointer<NativeFunction<_ClientApiC>>.fromAddress(iosAddress)
            .asFunction<_ClientApiDart>()
      : DynamicLibrary.open(_libName)
            .lookupFunction<_ClientApiC, _ClientApiDart>('clientAPI');
  // v3: Emiliano's simple1 backend keeps a new song table, so add every song
  // again.
  static const _addedPrefsKey = 'backend_added_paths_v3';
  static const _lastSyncPrefsKey = 'backend_last_synced_at';
  // Format of the backend's music_table.txt that this app's backend writes.
  // 4: Emiliano's a7e4835 (the header starts with how many ids follow). A
  // table written by an older backend reads as garbage, so it's rebuilt once.
  static const _tableFormat = 4;
  static const _tableFormatPrefsKey = 'backend_table_format';
  // Before 1.6.7: which stats were last given to the backend. The song table
  // itself is used now; the saved value is just removed.
  static const _pushedStatsPrefsKey = 'backend_pushed_stats';

  bool available = false; // true once libbackend.so loaded on this device
  String? unavailableReason;
  late String baseDir; // the backend's working folder
  String? key; // this device's sync key, once known
  Set<String> added = {}; // song paths already sent to the backend with `add`
  int pendingChanges =
      0; // lines in the backend's changes.txt: what the next sync sends
  DateTime? lastSyncedAt; // when a sync with another device last completed
  String? deleteProblem; // why the last delete was refused, for the screen

  // Calls go through this chain so only one runs at a time (the backend
  // shares files between commands, so two at once could corrupt them).
  Future<void> _queue = Future.value();

  // The backend's own folder inside baseDir (app_path in
  // backend/simple1/client.zig).
  static const appFolder = 'testing2/app';

  // CHAT_MODE in backend/client.zig: when true, a connected sync sends typed
  // text messages instead of songs (the Sync panel then shows a message box).
  static const chatMode = false;

  /// Where the backend keeps songs, for a given data folder.
  static String musicFolderIn(String baseDir) =>
      p.join(baseDir, appFolder, 'music');

  String get musicPath => musicFolderIn(baseDir);

  /// Called when a sync changed songs on this phone (received, renamed or
  /// deleted by the other device), so the library can rescan. Set by Library.
  VoidCallback? onFilesChanged;

  // Where the backend keeps the key, and where older backends kept it.
  File get _keyFile => File(p.join(baseDir, appFolder, 'key.txt'));
  List<File> get _olderKeyFiles => [
    File(p.join(baseDir, 'testing', 'app', 'key.txt')),
    File(p.join(baseDir, 'app', 'key.txt')),
    File(p.join(baseDir, 'app', 'cache', 'key.txt')),
  ];

  /// A song's full path, which the backend's commands need.
  String _absolute(String trackPath) => p.join(musicPath, trackPath);

  /// Called at startup with the folder that holds the app's data.
  Future<void> init(String baseDir) async {
    this.baseDir = baseDir;
    await Directory(musicPath).create(recursive: true);
    final prefs = await SharedPreferences.getInstance();
    added = prefs.getStringList(_addedPrefsKey)?.toSet() ?? {};
    final last = prefs.getInt(_lastSyncPrefsKey);
    if (last != null) lastSyncedAt = DateTime.fromMillisecondsSinceEpoch(last);

    if (!Platform.isAndroid && !Platform.isIOS) {
      // Only Android and iPhone libraries are built so far.
      unavailableReason =
          'The backend library is only built for Android and iPhone so far.';
      AppLog.instance.info(
        'Backend: not available on ${Platform.operatingSystem}',
      );
      notifyListeners();
      return;
    }
    try {
      if (Platform.isIOS) {
        _iosClientApi =
            await const MethodChannel('nme/backend')
                .invokeMethod<int>('clientApiAddress') ??
            0;
        if (_iosClientApi == 0) {
          throw StateError("the app did not give clientAPI's address");
        }
      }
      _clientApi(_iosClientApi);
      available = true;
    } catch (e, st) {
      unavailableReason = 'Could not load $_libName: $e';
      AppLog.instance.error('Backend: could not load $_libName', e, st);
      notifyListeners();
      return;
    }

    // The backend uses paths relative to the current folder, and an app's
    // current folder starts as "/" (not writable). Point it at our data folder.
    Directory.current = baseDir;
    _captureStderr();
    _blockStdin();
    _surviveSigIo();
    AppLog.instance.info(
      'Backend: loaded ${Platform.isIOS ? 'the built-in backend' : _libName}, '
      'working folder $baseDir',
    );

    // Keep the phone's existing key when moving from an older backend layout.
    if (!_keyFile.existsSync()) {
      for (final old in _olderKeyFiles) {
        try {
          final text = (await old.readAsString()).trim();
          if (RegExp(r'^\d{8}$').hasMatch(text)) {
            await _writeKey(text);
            AppLog.instance.info(
              'Backend: kept the existing sync key for the new backend',
            );
            break;
          }
        } catch (_) {
          // not there: try the next one
        }
      }
    }

    // Song table from an older backend: `update backend` empties it and adds
    // every song in the music folder again ("must be ran when updating to
    // new client backend", api.zig). Song files, the key and changes that
    // still have to be synced are kept.
    if ((prefs.getInt(_tableFormatPrefsKey) ?? 0) < _tableFormat) {
      AppLog.instance.info(
        'Backend: rebuilding the song table for the new backend format',
      );
      if (await _run('update backend') == 0) {
        added.clear(); // the next library scan adds anything it missed
        await _saveAdded();
        await prefs.setInt(_tableFormatPrefsKey, _tableFormat);
      }
    }
    await prefs.remove(_pushedStatsPrefsKey);

    _loadStatsFromTable();

    key = await readKey();
    if (key == null) {
      // Emiliano's design: a device gets a key the first time the app runs,
      // then reuses it from the key file.
      AppLog.instance.info('Backend: no sync key yet, generating one');
      key = await generateNewKey();
    } else {
      AppLog.instance.info('Backend: using saved sync key');
    }
    _refreshPending();
    notifyListeners();
  }

  // ---------------------------------------------------------------- commands

  /// `add [path]`: tells the backend to track a song so it gets synced.
  /// [trackPath] is relative to the Music folder, e.g. "Album/song.mp3".
  Future<bool> add(String trackPath) async {
    if (!_checkArg(trackPath, 'add')) return false;
    final code = await _run('add ${_quote(_absolute(trackPath))}');
    if (code != 0) return false;
    added.add(trackPath);
    await _saveAdded();
    _refreshPending();
    notifyListeners();
    return true;
  }

  /// `rename [path] [newname]`: renames a song file (it stays in the same
  /// folder). [newName] is just the file name. Returns true only if the file
  /// really has the new name afterwards, so the app never moves a song's
  /// stats to a name that doesn't exist.
  Future<bool> rename(String trackPath, String newName) async {
    if (!_checkArg(trackPath, 'rename') || !_checkArg(newName, 'rename'))
      return false;
    if (newName.contains('/') || newName.contains(r'\')) {
      AppLog.instance.warning(
        'Backend: new name "$newName" must not contain a folder',
      );
      return false;
    }
    final code = await _run(
      'rename ${_quote(_absolute(trackPath))} ${_quote(newName)}',
    );
    final folder = p.posix.dirname(trackPath);
    final newPath = folder == '.' ? newName : '$folder/$newName';
    final moved =
        File(p.join(musicPath, newPath)).existsSync() &&
        !File(p.join(musicPath, trackPath)).existsSync();
    if (!moved) {
      AppLog.instance.warning(
        'Backend: rename "$trackPath" -> "$newName" did not rename '
        'the file (code $code)',
      );
      return false;
    }
    if (code != 0) {
      AppLog.instance.warning(
        'Backend: rename "$trackPath" -> "$newName" done, but the '
        'backend reported an error afterwards (code $code)',
      );
    }
    if (added.remove(trackPath)) {
      added.add(newPath);
      await _saveAdded();
    }
    _refreshPending();
    notifyListeners();
    return true;
  }

  /// `delete [path]`: deletes a song file and tells the other device to
  /// delete it too at the next sync. Returns true only if the file is gone;
  /// when it returns false, [deleteProblem] says why.
  ///
  /// The backend returns 0 even when it skips a delete, and only prints why,
  /// so the app reads what it printed:
  /// - "Song not found in table": it didn't know the song, so it couldn't
  ///   record the delete for the other device. Add the song, then delete again.
  /// - "Only one action allowed per song": the song already has a change
  ///   waiting to sync (a rename). The backend keeps one change per song, so
  ///   the delete can't be recorded. Refuse, instead of deleting it here only
  ///   (the other device would keep it).
  Future<bool> delete(String trackPath) async {
    deleteProblem = null;
    if (!_checkArg(trackPath, 'delete')) {
      deleteProblem = 'Delete failed. See Settings → Debug log';
      return false;
    }
    final path = _quote(_absolute(trackPath));
    var (code, said) = await _runAndRead('delete $path');
    if (code == 0 && _says(said, 'Song not found in table')) {
      AppLog.instance.warning(
        'Backend: "$trackPath" was not in its song table; adding it so '
        'the delete reaches the other device',
      );
      if (await _run('add $path') == 0)
        (code, said) = await _runAndRead('delete $path');
    }
    if (code != 0) {
      AppLog.instance.warning(
        'Backend: delete "$trackPath" failed (code $code)',
      );
      deleteProblem = 'Delete failed. See Settings → Debug log';
      return false;
    }
    if (_says(said, 'Only one action allowed')) {
      AppLog.instance.warning(
        'Backend: "$trackPath" already has a change waiting to sync; '
        'delete refused',
      );
      deleteProblem =
          'This song has a rename waiting to sync. Sync first, then delete it.';
      return false;
    }
    if (_says(said, 'Song not found in table')) {
      AppLog.instance.warning(
        'Backend: "$trackPath" is still not in its song table; '
        'deleting it on this device only',
      );
    }
    // The backend deletes the file itself; this covers the cases it skipped.
    final file = File(p.join(musicPath, trackPath));
    try {
      if (file.existsSync()) file.deleteSync();
    } catch (e, st) {
      AppLog.instance.error('Backend: could not delete "$trackPath"', e, st);
      deleteProblem = 'Delete failed. See Settings → Debug log';
      return false;
    }
    if (added.remove(trackPath)) await _saveAdded();
    _refreshPending();
    notifyListeners();
    return true;
  }

  /// Reset sync data (Settings → Troubleshooting): `resettable`,
  /// `resetchanges` and `resetpaths` empty the backend's song table, its
  /// pending changes and its list of music folders. Song files and the key
  /// are kept. Also forgets which songs the app already added, so the next
  /// scan adds them all again.
  Future<bool> testReset() async {
    if (!available || isSyncing) return false;
    for (final command in const ['resettable', 'resetchanges', 'resetpaths']) {
      final code = await _run(command);
      if (code != 0) {
        AppLog.instance.warning('Backend: $command failed (code $code)');
        return false;
      }
    }
    added.clear();
    await _saveAdded();
    // The song table's play counts are gone; clear the phone's own too
    // (totals, daily chart), and show it right away.
    await Stats.instance.reset();
    _loadStatsFromTable();
    _refreshPending();
    AppLog.instance.info(
      'Backend: sync data reset (song table, changes, music folders)',
    );
    notifyListeners();
    return true;
  }

  /// `sync_new_key`: makes a new 8-digit key and saves it in the key file
  /// (the backend doesn't return it, so we read the file afterwards).
  Future<String?> generateNewKey() async {
    final code = await _run('sync_new_key');
    final newKey = await readKey();
    if (code != 0 || newKey == null) {
      AppLog.instance.warning('Backend: sync_new_key failed (code $code)');
      return key;
    }
    key = newKey;
    AppLog.instance.info('Backend: new sync key generated');
    notifyListeners();
    return newKey;
  }

  // ------------------------------------------------------------------ sync

  // Emiliano's sync server (Client.client in backend/simple1/client.zig).
  // Both devices connect to it over TCP with the same key; it pairs them and
  // passes the data between them.
  static const _serverHost = '24.243.26.72';
  static const _serverPort = 5252;

  /// How long to wait for the other device before giving up. (The backend
  /// itself waits forever.)
  static const partnerTimeout = Duration(seconds: 60);

  SyncState syncState = SyncState.idle;
  bool get isSyncing =>
      syncState == SyncState.connecting ||
      syncState == SyncState.paired ||
      syncState == SyncState.cancelling;
  DateTime? syncStartedAt;
  final List<String> syncLines = []; // the backend's messages during this sync
  // What this sync has done so far (shown in the Sync panel).
  int songsReceived = 0;
  final List<String> receivedSongs =
      []; // file names, in the order they arrived
  int? otherDeviceSongs; // songs the other device has ("Hashes Recieved: N")
  String? syncError; // why the last sync failed, in plain words

  bool _serverDown = false; // the backend printed "Server down"
  bool _receiveFailed = false; // the backend printed "Error recieving"
  bool _timedOut = false; // cancelled by [partnerTimeout], not the user
  bool _sawWaiting = false; // "Waiting for other client" already logged once
  bool _wakeFailed = false; // Cancel couldn't wake the waiting backend
  int _syncRun = 0; // which sync is current (see _abandonSync)
  final Set<String> _importedDuringSync = {}; // file names, see [noteImport]
  Timer? _rescanSoon; // rescans shortly after songs arrive
  Timer? _syncPoll;
  Timer? _cancelTimer;

  /// `sync`: connects to the sync server with this phone's key and waits for
  /// another device with the same key. Once paired, each side sends the
  /// other the songs it doesn't have, then the backend returns by itself.
  ///
  /// The call blocks until the sync is over, so it runs in its OWN
  /// background isolate. Its messages are read every second and shown in
  /// the Sync panel and the debug log.
  ///
  /// [withKey]: another device's key, to pair with that device. The backend
  /// saves it as this phone's key (`sync [key]`).
  Future<void> startSync({String? withKey}) async {
    if (!available || isSyncing) return;
    if (withKey != null && !RegExp(r'^\d{8}$').hasMatch(withKey)) return;
    final command = withKey == null ? 'sync' : 'sync $withKey';
    await _queue; // let any running command finish first
    await _pushStats();
    _repairTablePaths();
    if (withKey != null) key = withKey;
    syncState = SyncState.connecting;
    syncLines.clear();
    receivedSongs.clear();
    songsReceived = 0;
    otherDeviceSongs = null;
    syncError = null;
    _serverDown = _receiveFailed = _timedOut = _sawWaiting = _wakeFailed =
        false;
    _importedDuringSync.clear();
    final run = ++_syncRun;
    syncStartedAt = DateTime.now();
    notifyListeners();
    _logBackendOutput(); // skip older output so the panel only shows this sync

    AppLog.instance.info('Backend > $command');
    await AppLog.instance.flush();

    final done = ReceivePort();
    done.listen((message) {
      done.close();
      if (run != _syncRun) return; // an abandoned sync came to an end after all
      _syncPoll?.cancel();
      _cancelTimer?.cancel();
      _readSyncOutput();
      final code = message is int ? message : -1;
      AppLog.instance.info('Backend < $command = $code');
      if (_timedOut) {
        syncState = SyncState.noPartner;
      } else if (syncState == SyncState.cancelling) {
        syncState = SyncState.cancelled;
        AppLog.instance.info('Backend: sync cancelled');
      } else if (_serverDown) {
        syncState = SyncState.failed;
        syncError =
            "Couldn't reach the sync server. Ask Emiliano if it's running.";
      } else if (code != 0 || _receiveFailed) {
        syncState = SyncState.failed;
        syncError ??= 'Sync stopped with an error (see Debug log)';
      } else {
        syncState = SyncState.finished;
        syncError = null;
        // The backend added the received songs to its table (it does that
        // last). After a failed sync they're not marked, so the next library
        // scan adds them.
        added.addAll(receivedSongs);
        _saveAdded();
        lastSyncedAt = DateTime.now();
        SharedPreferences.getInstance().then(
          (prefs) => prefs.setInt(
            _lastSyncPrefsKey,
            lastSyncedAt!.millisecondsSinceEpoch,
          ),
        );
        AppLog.instance.info(
          'Backend: sync complete (received $songsReceived)',
        );
        Appearance.instance.vibrate();
      }
      _refreshPending();
      // The other device's play counts arrived with its hashes: reload every
      // number from the song table.
      _loadStatsFromTable();
      if (syncState != SyncState.finished) _setAsideIncomplete();
      // Rescan after every sync: besides songs arriving, the backend now
      // applies the other device's deletes, removes and renames to our files.
      _rescanSoon?.cancel();
      onFilesChanged?.call();
      notifyListeners();
    });
    try {
      await Isolate.spawn(
        _syncEntry,
        (command, done.sendPort, _iosClientApi),
        onError: done.sendPort,
        debugName: 'backend-sync',
      );
    } catch (e, st) {
      done.close();
      AppLog.instance.error('Backend: could not start sync', e, st);
      syncState = SyncState.failed;
      syncError = 'Could not start the sync (see Debug log)';
      notifyListeners();
      return;
    }
    for (final ms in const [20, 100, 300, 600]) {
      Timer(Duration(milliseconds: ms), _surviveSigIo);
    }
    _syncPoll = Timer.periodic(const Duration(seconds: 1), (_) {
      _surviveSigIo();
      _readSyncOutput();
      _checkPartnerTimeout();
    });
  }

  /// Background isolate entry point: runs the sync command, then reports its
  /// exit code back to the app.
  static void _syncEntry((String, SendPort, int) args) {
    final (command, done, iosAddress) = args;
    done.send(_callNative(command, iosAddress));
  }

  /// Copies new backend output into the panel and works out the status from
  /// the backend's own messages.
  void _readSyncOutput() {
    final lines = _logBackendOutput();
    if (lines.isEmpty) return;
    syncLines.addAll(lines);
    if (syncLines.length > 200)
      syncLines.removeRange(0, syncLines.length - 200);
    for (final line in lines) {
      if (line.startsWith('Server down')) {
        _serverDown = true;
      } else if (line.startsWith('Got change') ||
          line.startsWith('Sending Hashes') ||
          line.startsWith('Hashes Recieved')) {
        // The server paired us and the two devices are comparing songs.
        if (syncState == SyncState.connecting) syncState = SyncState.paired;
        final n = RegExp(r'^Hashes Recieved: (\d+)').firstMatch(line);
        if (n != null) otherDeviceSongs = int.tryParse(n.group(1)!);
      } else if (line.startsWith('Recieved: ')) {
        // "Recieved: 5380410 bytes: song.mp3": one whole song arrived.
        songsReceived++;
        final m = RegExp(r'^Recieved: \d+ bytes: (.+)$').firstMatch(line);
        final name = m?.group(1)?.trim();
        if (name != null && name.isNotEmpty) {
          receivedSongs.add(name);
        }
        _filesChanged();
      } else if (line.startsWith('Error recieving') &&
          syncState == SyncState.connecting) {
        // The server hung up before pairing us. The backend would now wait
        // forever (its receiving side is gone).
        syncError = 'The sync server dropped the connection. Tap Sync now to try again.';
        _abandonSync(SyncState.failed);
        return;
      } else if (line.startsWith('Error recieving') &&
          syncState != SyncState.cancelling) {
        _receiveFailed = true;
        syncError = 'The connection dropped while receiving songs. Sync again to get the rest.';
      }
    }
    notifyListeners();
  }

  /// Songs arrived: rescan the library a couple of seconds later (several
  /// songs in a row only cause one rescan).
  void _filesChanged() {
    _rescanSoon?.cancel();
    _rescanSoon = Timer(
      const Duration(seconds: 2),
      () => onFilesChanged?.call(),
    );
  }

  /// The user imported [name] into the Music folder (called by Importer).
  void noteImport(String name) {
    if (isSyncing) _importedDuringSync.add(name);
  }

  /// A sync that was cut off can leave a half-received song in the Music
  /// folder (the backend writes straight to the final name). Added to the
  /// backend it would count as a different song and spread to the other
  /// devices, so rename it to "name.incomplete": the library skips it, and
  /// the next sync sends the song again in full.
  void _setAsideIncomplete() {
    final started = syncStartedAt;
    if (started == null) return;
    try {
      for (final file in Directory(musicPath).listSync().whereType<File>()) {
        final name = p.basename(file.path);
        if (name.startsWith('.') || name.endsWith('.incomplete')) continue;
        if (receivedSongs.contains(name) || _importedDuringSync.contains(name))
          continue;
        // Written since this sync started (a rename keeps the old time).
        if (file.lastModifiedSync().isBefore(started)) continue;
        file.renameSync('${file.path}.incomplete');
        AppLog.instance.warning(
          'Backend: "$name" was cut off, set aside as incomplete',
        );
      }
    } catch (e) {
      AppLog.instance.warning('Backend: could not check for cut-off songs', e);
    }
  }

  /// Gives up when no other device joined within [partnerTimeout].
  void _checkPartnerTimeout() {
    final started = syncStartedAt;
    if (syncState != SyncState.connecting || started == null) return;
    if (DateTime.now().difference(started) < partnerTimeout) return;
    AppLog.instance.info(
      'Backend: no other device joined within '
      '${partnerTimeout.inSeconds} s',
    );
    _timedOut = true;
    cancelSync();
  }

  /// Updates [pendingChanges] (the badge on the Sync button): deletes,
  /// removes and renames the next sync tells the other device about.
  /// changes.txt holds one 33-byte record per change (type + song hash).
  void _refreshPending() {
    var count = 0;
    try {
      final file = File(p.join(baseDir, appFolder, 'changes.txt'));
      if (file.existsSync()) count = file.lengthSync() ~/ 33;
    } catch (_) {}
    if (count != pendingChanges) {
      pendingChanges = count;
      notifyListeners();
    }
  }

  // --------------------------------------------------------- cancelling sync

  /// Stops a running sync without closing the app.
  ///
  /// - Still waiting for the other device: closing the backend's connection
  ///   doesn't stop it (it only moves on once the server says the other
  ///   device is there), so the app stands in for the other device; see
  ///   [_releaseWaitingBackend].
  /// - Connected: shut down the backend's connection to the server, which
  ///   makes its sending and receiving fail and the sync return.
  Future<void> cancelSync() async {
    if (!isSyncing || syncState == SyncState.cancelling) return;
    final before = syncState;
    syncState = SyncState.cancelling;
    notifyListeners();
    AppLog.instance.info('Backend: cancelling sync');
    if (before == SyncState.connecting) {
      await _releaseWaitingBackend();
    } else {
      _closeSyncConnection();
    }
    // Normally the sync returns within a second or two. If the backend
    // couldn't be woken up it never will, so don't make the user wait.
    if (syncState != SyncState.cancelling) return; // already over
    _cancelTimer?.cancel();
    _cancelTimer = Timer(Duration(seconds: _wakeFailed ? 1 : 8), () {
      if (syncState != SyncState.cancelling) return;
      _abandonSync(_timedOut ? SyncState.noPartner : SyncState.cancelled);
    });
  }

  /// Gives up on a sync the backend is stuck in: closes its connection and
  /// lets the user start another one. The stuck call keeps waiting in its
  /// own isolate until the app closes, but without a connection it does
  /// nothing and writes nothing (the backend saves only when a sync ends).
  void _abandonSync(SyncState result) {
    AppLog.instance.warning('Backend: sync is stuck, starting over without it');
    _syncRun++; // ignore that call if it ever returns
    _syncPoll?.cancel();
    _cancelTimer?.cancel();
    _closeSyncConnection();
    syncState = result;
    _refreshPending();
    _setAsideIncomplete();
    _rescanSoon?.cancel();
    onFilesChanged?.call();
    notifyListeners();
  }

  /// Ends a sync that is still waiting for the other device, by playing the
  /// other device just long enough to wake the backend up: connect to the
  /// sync server with the same key, wait until it's paired with us, then
  /// break the backend's sending side and hang up.
  ///
  /// The sync has to FAIL rather than finish: a sync that finishes clears the
  /// backend's pending changes (deletes, renames) and records the other
  /// device's id in the song table, and there is no other device.
  /// (Messages: Syncing.sending/recieving in backend/simple1/client.zig.)
  Future<void> _releaseWaitingBackend() async {
    final k = key;
    if (k == null) return;
    Socket? socket;
    try {
      socket = await Socket.connect(
        _serverHost,
        _serverPort,
        timeout: const Duration(seconds: 5),
      );
      final input = _SocketReader(socket);
      socket.add([k.length, ...k.codeUnits]);
      await socket.flush();
      // The server loses a client id that arrives together with the key.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      socket.add(_u32Bytes(1)); // any id but 0, which means "give me one"
      await socket.flush();

      const wait = Duration(seconds: 5);
      await input.take(4).timeout(wait); // the server's answer to the id
      await input.take(1).timeout(wait); // paired
      // The backend's changes: count, 33 bytes each (type + hash), then the
      // length of the renamed songs' new names, then those names.
      final n = _u32(await input.take(4).timeout(wait));
      await input.take(n * 33).timeout(wait);
      final namesLen = _u32(await input.take(4).timeout(wait));
      await input.take(namesLen).timeout(wait);

      // It now waits for our changes. Make its next send fail, then send
      // "no changes, no names" so it gets there.
      _closeSyncConnection(writesOnly: true, exceptLocalPort: socket.port);
      socket.add([..._u32Bytes(0), ..._u32Bytes(0)]);
      await socket.flush();
      await socket.close();
      AppLog.instance.info('Backend: released the waiting sync');
      await Future<void>.delayed(
        const Duration(seconds: 1),
      ); // let it read that
    } catch (e) {
      _wakeFailed = true;
      AppLog.instance.warning('Backend: could not release the waiting sync', e);
    } finally {
      socket?.destroy();
    }
  }

  /// Emiliano's backend records each song's path by asking the system where
  /// the open file lives (realPath in backend/simple1/client.zig). On a
  /// phone's shared storage that answer sometimes ends in " (deleted)" even
  /// though the file is right there (for example after the file was moved),
  /// and the next sync says "File ... (deleted) not found" and skips the
  /// song. Removes that ending from music_table.txt wherever the real file
  /// exists. Only call between backend commands.
  void _repairTablePaths() {
    const mark = ' (deleted)';
    try {
      final file = File(p.join(baseDir, appFolder, 'music_table.txt'));
      if (!file.existsSync()) return;
      final b = file.readAsBytesSync();
      // Header: how many ids follow (1), the other devices' ids (4 each), '\n'.
      if (b.isEmpty) return;
      final ids = b[0];
      var i = 1 + 4 * ids;
      if (i >= b.length || b[i] != 10) return; // not the format we know
      i++;
      final out = BytesBuilder(copy: false)
        ..add(Uint8List.sublistView(b, 0, i));
      // Per song: hash (32), flags (1), our plays and time (4 + 4), plays and
      // time per other device (8 each), path, '\n'.
      final fixedPart = 41 + 8 * ids;
      var fixed = 0;
      while (i + fixedPart <= b.length) {
        final start = i + fixedPart;
        final end = b.indexOf(10, start);
        if (end < 0) return; // not the format we know: leave the file alone
        final path = utf8.decode(b.sublist(start, end), allowMalformed: true);
        final real = path.replaceAll(mark, '');
        if (real != path &&
            !File(path).existsSync() &&
            File(real).existsSync()) {
          out.add(Uint8List.sublistView(b, i, start));
          out.add(utf8.encode(real));
          out.addByte(10);
          fixed++;
        } else {
          out.add(Uint8List.sublistView(b, i, end + 1));
        }
        i = end + 1;
      }
      if (fixed == 0 || i != b.length) return;
      file.writeAsBytesSync(out.takeBytes(), flush: true);
      AppLog.instance.info(
        'Backend: fixed $fixed song path(s) containing "$mark"',
      );
    } catch (e) {
      AppLog.instance.warning(
        'Backend: could not check music_table.txt paths',
        e,
      );
    }
  }

  /// Reads every play count and listening time from music_table.txt and
  /// hands them to [Stats], which shows them: this phone's own column and
  /// the other devices' columns (one per device id, see _repairTablePaths
  /// for the layout). Called at startup and after every sync. Only reads
  /// the table, never writes it. Songs marked deleted are skipped, so a
  /// deleted song's stats don't come back. Only call between backend
  /// commands.
  void _loadStatsFromTable() {
    final table = _readTableStats();
    if (table == null) return;
    final (own, others) = table;
    Stats.instance.setFromTable(own: own, others: others);
    AppLog.instance.info(
      'Backend: loaded listening stats from the song table '
      '(${own.length} song(s) from this phone, ${others.length} from other devices)',
    );
  }

  /// The song table's stats per song: (this phone's own column, the other
  /// devices' columns added up), or null if it can't be read.
  (Map<String, (int, int)>, Map<String, (int, int)>)? _readTableStats() {
    try {
      final file = File(p.join(baseDir, appFolder, 'music_table.txt'));
      if (!file.existsSync()) return (const {}, const {});
      final b = file.readAsBytesSync();
      if (b.isEmpty) return (const {}, const {});
      final ids = b[0];
      var i = 1 + 4 * ids;
      if (i >= b.length || b[i] != 10) return null; // not the format we know
      i++;
      final data = ByteData.sublistView(b);
      // Per song: 32-byte hash, 1 flag byte, own count + time (u32 each),
      // then count + time per other device, then the path and a newline.
      final fixedPart = 41 + 8 * ids;
      final own = <String, (int, int)>{};
      final others = <String, (int, int)>{};
      void add(Map<String, (int, int)> map, String id, int plays, int secs) {
        if (plays == 0 && secs == 0) return;
        final before = map[id] ?? (0, 0);
        map[id] = (before.$1 + plays, before.$2 + secs);
      }

      while (i + fixedPart <= b.length) {
        final ownPlays = data.getUint32(i + 33, Endian.little);
        final ownSecs = data.getUint32(i + 37, Endian.little);
        var plays = 0, seconds = 0;
        for (var d = 0; d < ids; d++) {
          plays += data.getUint32(i + 41 + 8 * d, Endian.little);
          seconds += data.getUint32(i + 45 + 8 * d, Endian.little);
        }
        final start = i + fixedPart;
        final end = b.indexOf(10, start);
        if (end < 0) break;
        final path = utf8.decode(b.sublist(start, end), allowMalformed: true);
        i = end + 1;
        if (path.endsWith(' (deleted)')) continue;
        final id = p.isWithin(musicPath, path)
            ? p.relative(path, from: musicPath)
            : p.basename(path);
        add(own, id, ownPlays, ownSecs);
        add(others, id, plays, seconds);
      }
      return (own, others);
    } catch (e) {
      AppLog.instance.warning(
        'Backend: could not read the song table stats',
        e,
      );
      return null;
    }
  }

  static int _u32(Uint8List b) =>
      ByteData.sublistView(b).getUint32(0, Endian.little);
  static Uint8List _u32Bytes(int v) =>
      (ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List();

  /// Shuts down the backend's TCP connection to the sync server (found by
  /// asking each possible file descriptor what it's connected to).
  /// [writesOnly]: only its sending side. [exceptLocalPort]: skip the app's
  /// own connection to the server.
  void _closeSyncConnection({bool writesOnly = false, int? exceptLocalPort}) {
    _surviveSigIo(); // the backend is about to interrupt its threads
    try {
      final libc = DynamicLibrary.process();
      final getpeername = libc
          .lookupFunction<
            Int32 Function(Int32, Pointer<Uint8>, Pointer<Uint32>),
            int Function(int, Pointer<Uint8>, Pointer<Uint32>)
          >('getpeername');
      final getsockname = libc
          .lookupFunction<
            Int32 Function(Int32, Pointer<Uint8>, Pointer<Uint32>),
            int Function(int, Pointer<Uint8>, Pointer<Uint32>)
          >('getsockname');
      final shutdown = libc
          .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
            'shutdown',
          );
      final addr = malloc<Uint8>(128);
      final len = malloc<Uint32>(1);
      var closed = 0;
      try {
        for (var fd = 3; fd < 1024; fd++) {
          len.value = 128;
          if (getpeername(fd, addr, len) != 0)
            continue; // not a connected socket
          // sockaddr_in / sockaddr_in6: the family, then the port (big-endian)
          // in bytes 2-3. Linux/Android: a 2-byte family (AF_INET6 = 10).
          // iPhone: a length byte, then a 1-byte family (AF_INET6 = 30).
          final family = Platform.isIOS ? addr[1] : addr[0] | (addr[1] << 8);
          if (family != 2 && family != (Platform.isIOS ? 30 : 10))
            continue; // AF_INET, AF_INET6
          if (((addr[2] << 8) | addr[3]) != _serverPort) continue;
          len.value = 128;
          if (exceptLocalPort != null &&
              getsockname(fd, addr, len) == 0 &&
              ((addr[2] << 8) | addr[3]) == exceptLocalPort) {
            continue;
          }
          // 1 = SHUT_WR, 2 = SHUT_RDWR
          if (shutdown(fd, writesOnly ? 1 : 2) == 0) closed++;
        }
      } finally {
        malloc.free(addr);
        malloc.free(len);
      }
      AppLog.instance.info('Backend: closed $closed sync connection(s)');
    } catch (e) {
      AppLog.instance.warning(
        'Backend: could not close the sync connection',
        e,
      );
    }
  }

  /// Sends a text message to the connected device. The backend's sync reads
  /// typed lines from stdin and sends each one to the other side (which
  /// prints "recieved: ..."), so we "type" the message into its stdin pipe.
  /// Returns false if not connected or the message isn't allowed.
  bool sendSyncMessage(String text) {
    final message = text.replaceAll(RegExp(r'[\r\n]+'), ' ').trim();
    if (syncState != SyncState.paired || message.isEmpty) return false;
    // "EXIT" is the backend's disconnect command: use Cancel sync for that.
    if (message.toUpperCase() == 'EXIT') return false;
    // The backend reads input into a 256-byte buffer.
    final clipped = message.length > 200 ? message.substring(0, 200) : message;
    _typeToBackend('$clipped\n');
    syncLines.add('you: $clipped');
    AppLog.instance.info('Backend: sent message "$clipped"');
    notifyListeners();
    return true;
  }

  /// Writes [text] into the backend's stdin, as if typed on a keyboard.
  void _typeToBackend(String text) {
    final fd = _stdinWriteFd;
    if (fd == null) return;
    final write = DynamicLibrary.process()
        .lookupFunction<
          IntPtr Function(Int32, Pointer<Uint8>, IntPtr),
          int Function(int, Pointer<Uint8>, int)
        >('write');
    final bytes = text.codeUnits;
    final buf = malloc<Uint8>(bytes.length);
    try {
      buf.asTypedList(bytes.length).setAll(0, bytes);
      write(fd, buf, bytes.length);
    } finally {
      malloc.free(buf);
    }
  }

  /// Developer tool (Debug log → Run backend command): sends any command as
  /// typed, e.g. "rename album1/a.mp3 b.mp3", and returns the exit code.
  Future<int> runCommand(String command) async {
    if (!available) return -1;
    final code = await _run(command.trim());
    key = await readKey() ?? key;
    notifyListeners();
    return code;
  }

  /// Calls `add` for every song not sent to the backend yet (after each
  /// library scan).
  Future<void> registerNew(Iterable<String> trackPaths) async {
    if (!available || isSyncing) return;
    final missing = trackPaths.where((t) => !added.contains(t)).toList();
    if (missing.isEmpty) return;
    var ok = 0, failed = 0;
    for (final path in missing) {
      if (await add(path)) {
        ok++;
      } else {
        failed++;
      }
    }
    AppLog.instance.info(
      'Backend: added $ok new song(s)'
      '${failed > 0 ? ', $failed failed' : ''}',
    );
    // After the adds, between commands (never while one is running).
    final done = Completer<void>();
    _queue = _queue.then((_) {
      _repairTablePaths();
      done.complete();
    });
    await done.future;
  }

  Future<void> _saveAdded() async => (await SharedPreferences.getInstance())
      .setStringList(_addedPrefsKey, added.toList());

  // ---------------------------------------------------------- its key file

  /// The 8-digit key from the backend's key file, or null if there isn't one.
  Future<String?> readKey() async {
    try {
      final text = (await _keyFile.readAsString()).trim();
      if (RegExp(r'^\d{8}$').hasMatch(text)) return text;
    } catch (_) {
      // no key file yet
    }
    return null;
  }

  /// Saves [newKey] where the backend reads it: no newline (the backend uses
  /// the whole file as the key).
  Future<void> _writeKey(String newKey) async {
    final file = _keyFile;
    await file.parent.create(recursive: true);
    await file.writeAsString(newKey, flush: true);
  }

  // ------------------------------------------------------------- internals

  bool _checkArg(String value, String command) {
    if (!available) return false;
    if (value.trim().isEmpty) {
      AppLog.instance.warning('Backend: can\'t $command an empty path');
      return false;
    }
    return true;
  }

  /// Puts one command argument in double quotes, so the backend reads a path
  /// with spaces as ONE argument ("Cry for you.opus"). A `"` inside the name
  /// is sent as `\"`, which the backend's parser turns back into `"`.
  static String _quote(String value) => '"${value.replaceAll('"', r'\"')}"';

  /// Runs one command in a background isolate (so the UI never freezes) and
  /// returns the backend's exit code. Commands run one at a time.
  Future<int> _run(String command) async => (await _runAndRead(command)).$1;

  /// Like [_run], and also returns the lines the backend printed while
  /// running it (it reports skipped commands only that way).
  Future<(int, List<String>)> _runAndRead(String command) {
    // The backend keeps its connection state in one shared global that EVERY
    // command replaces (and then closes its socket). Running a command during
    // a sync would cut the sync's connection, so wait until it's over.
    if (isSyncing) {
      AppLog.instance.warning(
        'Backend: "$command" skipped while a sync is running',
      );
      return Future.value((-1, const <String>[]));
    }
    final result = Completer<(int, List<String>)>();
    _queue = _queue.then((_) async {
      // Breadcrumb saved to disk BEFORE calling native code: if the backend
      // ever crashes the app, the debug log still shows what it was doing.
      AppLog.instance.info('Backend > $command');
      await AppLog.instance.flush();
      try {
        final code = await _runInIsolate(command);
        AppLog.instance.info('Backend < $command = $code');
        result.complete((code, _logBackendOutput()));
      } catch (e, st) {
        AppLog.instance.error('Backend: "$command" threw', e, st);
        result.complete((-1, const <String>[]));
      }
    });
    return result.future;
  }

  static bool _says(List<String> lines, String text) =>
      lines.any((l) => l.contains(text));

  /// Gives the backend this phone's listening that it doesn't have yet:
  /// `stat [path] set count [n]` and `stat [path] set time [seconds]` with
  /// this phone's own totals (song table + not sent yet), so sending again
  /// never double-counts. Writes only this phone's own column. A song the
  /// backend doesn't know yet stays "not sent yet" and is tried next time.
  Future<void> _pushStats() async {
    var sent = 0, failed = 0;
    for (final id in Stats.instance.notSentIds.toList()) {
      if (!_checkArg(id, 'stat') || !File(_absolute(id)).existsSync()) continue;
      final (total, notSent) = Stats.instance.ownTotal(id);
      final path = _quote(_absolute(id));
      final (c1, said1) = await _runAndRead('stat $path set count ${total.$1}');
      final (c2, said2) = await _runAndRead('stat $path set time ${total.$2}');
      final said = [...said1, ...said2];
      if (c1 != 0 ||
          c2 != 0 ||
          _says(said, 'not found') ||
          _says(said, 'Invalid')) {
        failed++;
        continue;
      }
      Stats.instance.markSent(id, total, notSent);
      sent++;
    }
    if (sent > 0) await Stats.instance.flush();
    if (sent > 0 || failed > 0) {
      AppLog.instance.info(
        'Backend: gave it listening stats for $sent song(s)'
        '${failed > 0 ? ', $failed failed' : ''}',
      );
    }
  }

  /// Gives the backend the listening it doesn't have yet, outside a sync
  /// (when the app goes to the background), so the song table holds almost
  /// everything if the phone's own file were ever lost.
  Future<void> pushStats() async {
    if (!available || isSyncing || Stats.instance.notSentIds.isEmpty) return;
    await _queue;
    await _pushStats();
  }

  /// The Listening Stats screen's Reset: sets this phone's own column in
  /// the song table to zero for every song, clears the phone's stats and
  /// daily chart, then reloads from the table. The other devices' plays
  /// stay (they belong to those devices).
  Future<void> resetMyStats() async {
    final table = available && !isSyncing ? _readTableStats() : null;
    await Stats.instance.reset();
    if (table == null) return;
    await _queue;
    for (final id in table.$1.keys) {
      if (!_checkArg(id, 'stat') || !File(_absolute(id)).existsSync()) continue;
      final path = _quote(_absolute(id));
      await _run('stat $path set count 0');
      await _run('stat $path set time 0');
    }
    await _queue;
    _loadStatsFromTable();
  }

  // ------------------------------------------------ backend's own messages

  File get _stderrFile =>
      File(p.join(baseDir, 'app', 'cache', 'backend_output.txt'));
  int _stderrRead = 0;

  /// The backend reports problems with std.debug.print, which goes to
  /// "stderr". Apps have no console, so those messages would be lost.
  /// Point stderr at a file instead (C functions creat + dup2), and after each
  /// command copy anything new into the debug log.
  void _captureStderr() {
    try {
      final libc = DynamicLibrary.process();
      final creat = libc
          .lookupFunction<
            Int32 Function(Pointer<Utf8>, Uint32),
            int Function(Pointer<Utf8>, int)
          >('creat');
      final dup2 = libc
          .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
            'dup2',
          );
      _stderrFile.parent.createSync(recursive: true);
      final path = _stderrFile.path.toNativeUtf8();
      try {
        final fd = creat(path, 420); // 420 = 0644 permissions; starts empty
        if (fd < 0 || dup2(fd, 2) < 0) {
          AppLog.instance.warning('Backend: could not capture its messages');
        }
      } finally {
        malloc.free(path);
      }
      _stderrRead = 0;
    } catch (e) {
      AppLog.instance.warning('Backend: could not capture its messages', e);
    }
  }

  /// Copies new complete lines the backend printed into the debug log, and
  /// returns them. Strips its terminal codes (it redraws lines in place),
  /// and keeps only the first "Waiting for other client": the backend
  /// prints it 100 times a second while it waits.
  List<String> _logBackendOutput() {
    final lines = <String>[];
    try {
      final file = _stderrFile.openSync();
      Uint8List bytes;
      try {
        final size = file.lengthSync();
        if (size <= _stderrRead) return lines;
        file.setPositionSync(_stderrRead);
        bytes = file.readSync(size - _stderrRead);
      } finally {
        file.closeSync();
      }
      // Only up to the last newline: the rest is a line still being written.
      final end = bytes.lastIndexOf(10);
      if (end < 0) return lines;
      _stderrRead += end + 1;
      final text = utf8.decode(bytes.sublist(0, end), allowMalformed: true);
      for (var line in text.split('\n')) {
        line = line.replaceAll(RegExp(r'\x1B\[[0-9;]*[A-Za-z]'), '').trim();
        // Skip noise the Android emulator's graphics driver writes to stderr.
        if (line.isEmpty || line.startsWith('s_gl')) continue;
        if (line.startsWith('Waiting for other client')) {
          if (_sawWaiting) continue;
          _sawWaiting = true;
          line = 'Waiting for other client';
        }
        AppLog.instance.info('Backend says: $line');
        lines.add(line);
      }
    } catch (_) {
      // No output file yet: nothing to copy.
    }
    return lines;
  }

  /// After pairing, the backend's sync reads typed messages from "stdin"
  /// (cin) in an endless loop and sends each line to the other device. An app
  /// has no keyboard: stdin is empty, so every read returns instantly and the
  /// loop would flood the other device with packets. Give stdin a pipe that
  /// we keep open but never write to, so that read simply waits instead.
  int? _stdinWriteFd; // our end of the backend's stdin pipe

  void _blockStdin() {
    try {
      final libc = DynamicLibrary.process();
      final pipe = libc
          .lookupFunction<
            Int32 Function(Pointer<Int32>),
            int Function(Pointer<Int32>)
          >('pipe');
      final dup2 = libc
          .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
            'dup2',
          );
      final fds = malloc<Int32>(2);
      try {
        if (pipe(fds) != 0 || dup2(fds[0], 0) < 0) {
          AppLog.instance.warning('Backend: could not set up stdin for sync');
        } else {
          _stdinWriteFd = fds[1];
        }
        // fds[1] (the write end) is deliberately left open for the app's
        // lifetime: while it's open, reads from stdin wait instead of ending,
        // and cancelSync() writes "EXIT" into it.
      } finally {
        malloc.free(fds);
      }
    } catch (e) {
      AppLog.instance.warning('Backend: could not set up stdin for sync', e);
    }
  }

  /// Zig interrupts a thread that is waiting on the network with the signal
  /// SIGIO (a sync that is cut off does this). It installs its own handler
  /// first, but on Android that handler has no effect: Zig 0.17's layout of
  /// `struct sigaction` isn't Android's, so Android sees "no handler", and
  /// the default for SIGIO is to kill the app. So while a sync runs, give
  /// SIGIO a handler that does nothing, again and again in case Zig just
  /// replaced it. (The handler is libc's abs(int): it takes an int like any
  /// signal handler, and has no effects.)
  void _surviveSigIo() {
    // (On iPhone Zig's own handler should work, but a no-op one costs nothing.)
    final sigIo = Platform.isIOS
        ? 23
        : 29; // SIGIO: iPhone; Linux on arm, arm64 and x86_64
    try {
      final libc = DynamicLibrary.process();
      final doNothing = libc.lookup<NativeFunction<Int32 Function(Int32)>>(
        'abs',
      );
      final signal = libc
          .lookupFunction<
            Pointer<Void> Function(
              Int32,
              Pointer<NativeFunction<Int32 Function(Int32)>>,
            ),
            Pointer<Void> Function(
              int,
              Pointer<NativeFunction<Int32 Function(Int32)>>,
            )
          >('signal');
      final siginterrupt = libc
          .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
            'siginterrupt',
          );
      signal(sigIo, doNothing);
      siginterrupt(sigIo, 1); // still wakes up a waiting thread
    } catch (e) {
      AppLog.instance.warning('Backend: could not set up SIGIO', e);
    }
  }

  /// Creates the isolate closure in a static method so it captures ONLY the
  /// command string. (A closure made inside _run would also capture things
  /// like the Completer, which can't be sent to another isolate.)
  static Future<int> _runInIsolate(String command) {
    final iosAddress = _iosClientApi;
    return Isolate.run(() => _callNative(command, iosAddress));
  }

  /// Runs inside the background isolate: open the library, convert the Dart
  /// string to a C string, call clientAPI, free the C string.
  static int _callNative(String command, int iosAddress) {
    final clientApi = _clientApi(iosAddress);
    final cString = command.toNativeUtf8();
    try {
      return clientApi(cString);
    } finally {
      malloc.free(cString);
    }
  }
}

/// Reads exact numbers of bytes from a socket (for
/// Backend._releaseWaitingBackend).
class _SocketReader {
  _SocketReader(Socket socket) {
    _sub = socket.listen(
      (data) {
        _pending.addAll(data);
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
      onError: (_) {
        _done = true;
        _wake();
      },
    );
  }

  late final StreamSubscription<Uint8List> _sub;
  final List<int> _pending = [];
  bool _done = false;
  Completer<void>? _waiter;

  void _wake() {
    final w = _waiter;
    _waiter = null;
    if (w != null && !w.isCompleted) w.complete();
  }

  /// The next [n] bytes; throws if the connection closes first.
  Future<Uint8List> take(int n) async {
    while (_pending.length < n) {
      if (_done) throw const SocketException('Connection closed');
      await (_waiter = Completer<void>()).future;
    }
    final out = Uint8List.fromList(_pending.sublist(0, n));
    _pending.removeRange(0, n);
    return out;
  }

  /// Reads (and ignores) everything until the other side closes.
  Future<void> drain() async {
    while (!_done) {
      _pending.clear();
      await (_waiter = Completer<void>()).future;
    }
    await _sub.cancel();
  }
}
