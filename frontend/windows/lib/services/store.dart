import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/models.dart';
import 'audio_api.dart';
import 'sync_api.dart';

class Store extends ChangeNotifier {
  final library = <Song>[];
  final counts = <String, int>{};
  final playlists = <String, List<String>>{};

  // The backend keeps a table of songs and the changes the next sync sends.
  // These sets tell which songs it already knows (or got from the other
  // device) and which of them still wait for a sync.
  final _known = <String>{};
  final _pending = <String>{};
  int totalSecs = 0;
  final songSecs = <String, int>{}; // listening time per song
  // What the other devices sent at the last sync (the backend's table).
  final otherPlays = <String, int>{};
  final otherSecs = <String, int>{};
  String? key;
  String status = 'Not connected';
  String folder = ''; // the backend's music folder (fixed)
  bool syncing = false;
  bool importing = false;
  Song? playing;
  bool paused = false;
  bool ended = false; // the current song played to its end
  List<Song> queue = const []; // what plays next: the library or a playlist
  Timer? _t;
  SharedPreferences? _p;
  final _audio = AudioEngine();
  StreamSubscription<bool>? _doneSub;
  StreamSubscription<String>? _errSub;
  double _heardSecs = 0; // time actually listened to the current song
  bool _counted = false; // this listen already counted as a play

  Store() {
    _doneSub = _audio.completed.listen((done) {
      if (done) _onFinished();
    });
    _errSub = _audio.errors.listen((e) {
      if (playing == null) return;
      status = 'Can\'t play ${playing!.title}: $e';
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    _doneSub?.cancel();
    _errSub?.cancel();
    _audio.dispose();
    super.dispose();
  }

  Future<void> load() async {
    _p = await SharedPreferences.getInstance();
    final c = _p!.getString('counts');
    if (c != null) (jsonDecode(c) as Map).forEach((k, v) => counts[k] = v as int);
    final pl = _p!.getString('playlists');
    if (pl != null) {
      (jsonDecode(pl) as Map).forEach((k, v) => playlists[k] = List<String>.from(v));
    }
    _known.addAll(_p!.getStringList('known') ?? const []);
    _pending.addAll(_p!.getStringList('pending') ?? const []);
    totalSecs = _p!.getInt('secs') ?? 0;
    final ss = _p!.getString('songSecs');
    if (ss != null) (jsonDecode(ss) as Map).forEach((k, v) => songSecs[k] = v as int);
    final problem = await MusicSync.init();
    if (problem != null) status = problem;
    folder = MusicSync.defaultFolder();
    key = await MusicSync.readKey() ?? await MusicSync.newKey();
    await rescan();
    refreshDeviceStats();
  }

  /// Reads the other devices' play numbers from the backend's song table.
  void refreshDeviceStats() {
    otherPlays.clear();
    otherSecs.clear();
    for (final e in MusicSync.readTable()) {
      if (e.removed || e.path.isEmpty) continue;
      if (e.otherPlays > 0) otherPlays[e.path] = e.otherPlays;
      if (e.otherSeconds > 0) otherSecs[e.path] = e.otherSeconds;
    }
    notifyListeners();
  }

  // Totals cover the songs in the library, song by song: those are the numbers
  // the other devices get, so every device adds up to the same totals.
  int _sum(Map<String, int> m) => library.fold(0, (a, s) => a + (m[s.path] ?? 0));

  /// Songs played on the other devices, and the time they listened.
  int get otherDevicePlays => _sum(otherPlays);
  String get listenedElsewhere => formatTime(_sum(otherSecs));

  /// A song's plays and listening seconds on all devices together.
  int playsOf(String path) => (counts[path] ?? 0) + (otherPlays[path] ?? 0);
  int secondsOf(String path) => (songSecs[path] ?? 0) + (otherSecs[path] ?? 0);

  /// Top 10 songs on all devices together: most plays, then most time.
  List<Song> get topAll {
    final rows = library.where((s) => playsOf(s.path) > 0 || secondsOf(s.path) > 0).toList()
      ..sort((a, b) {
        final c = playsOf(b.path).compareTo(playsOf(a.path));
        return c != 0 ? c : secondsOf(b.path).compareTo(secondsOf(a.path));
      });
    return rows.take(10).toList();
  }

  /// Changes (deletes, removals, renames) waiting for the next sync.
  PendingChanges get pendingChanges => MusicSync.pendingChanges();

  /// Rebuilds the library from the music folder (demo songs on web), and
  /// tells the backend about songs it hasn't seen yet so the next sync sends them.
  Future<void> rescan() async {
    List<String> paths;
    if (MusicSync.supported) {
      try {
        paths = await MusicSync.scan(folder);
      } catch (e) {
        status = 'Can\'t read music folder: $e';
        paths = [];
      }
    } else {
      paths = [for (final s in demoLibrary) s.path];
    }
    library
      ..clear()
      ..addAll(paths.map(Song.fromPath));
    notifyListeners();
    if (MusicSync.supported && !syncing) await _register(paths);
    _save();
    notifyListeners();
  }

  /// `add`s every song the backend doesn't know yet (not while syncing: the
  /// backend can only do one thing at a time).
  Future<void> _register(List<String> paths) async {
    for (final p in paths) {
      if (_known.contains(p)) continue;
      if (await MusicSync.add(p)) {
        _known.add(p);
        _pending.add(p);
      }
    }
  }

  void _save() {
    _p?.setString('counts', jsonEncode(counts));
    _p?.setString('playlists', jsonEncode(playlists));
    _p?.setStringList('known', _known.toList());
    _p?.setStringList('pending', _pending.toList());
    _p?.setInt('secs', totalSecs);
    _p?.setString('songSecs', jsonEncode(songSecs));
  }

  // ---- stats
  int get plays => _sum(counts);
  String get listened => formatTime(_sum(songSecs));

  /// Totals over this PC and the other devices.
  int get allPlays => plays + otherDevicePlays;
  String get allListened => formatTime(_sum(songSecs) + _sum(otherSecs));
  bool get hasOtherStats => otherPlays.isNotEmpty || otherSecs.isNotEmpty;
  static String formatTime(int t) =>
      t < 3600 ? '${t ~/ 60}m ${t % 60}s' : '${t ~/ 3600}h ${(t % 3600) ~/ 60}m';
  List<MapEntry<String, int>> get top10 =>
      (counts.entries.toList()..sort((a, b) => b.value.compareTo(a.value))).take(10).toList();
  Song songByPath(String path) =>
      library.firstWhere((s) => s.path == path, orElse: () => Song(path, path));

  // ---- playback
  Duration get position => _audio.position;
  Duration get duration => _audio.duration;

  /// Plays [s]; [queue] is what follows it (defaults to the whole library).
  /// A play only counts once enough of it has really been heard (see [_tick]).
  void play(Song s, {List<Song>? queue}) {
    this.queue = queue ?? List.of(library);
    playing = s;
    paused = false;
    ended = false;
    _heardSecs = 0;
    _counted = false;
    _t?.cancel();
    _t = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
    _audio.open('$folder/${s.path}').catchError((Object e) {
      status = 'Can\'t play ${s.title}: $e';
      notifyListeners();
    });
    notifyListeners();
  }

  /// Once a second: counts time that was actually played (not paused, not
  /// skipped over with the slider) and counts one play after 30 seconds, or half
  /// of a song shorter than a minute (the same rule as the phone app).
  void _tick() {
    if (paused || ended || !_audio.playing) return;
    totalSecs++;
    _heardSecs++;
    final heard = playing?.path;
    if (heard != null) songSecs[heard] = (songSecs[heard] ?? 0) + 1;
    final total = _audio.duration.inMilliseconds / 1000;
    final song = playing;
    if (!_counted && song != null && total > 0 && _heardSecs >= (total < 60 ? total / 2 : 30)) {
      _counted = true;
      counts[song.path] = (counts[song.path] ?? 0) + 1;
      _save();
    } else if (totalSecs % 10 == 0) {
      _save();
    }
    notifyListeners();
  }

  void _onFinished() {
    final song = playing;
    if (song == null) return;
    final i = queue.indexOf(song);
    if (i >= 0 && i + 1 < queue.length) {
      play(queue[i + 1], queue: queue);
    } else {
      ended = true;
      paused = true;
      notifyListeners();
    }
  }

  void togglePause() {
    final song = playing;
    if (song == null) return;
    if (ended) {
      play(song, queue: queue); // the song finished: play it again
      return;
    }
    paused = !paused;
    paused ? _audio.pause() : _audio.resume();
    _save();
    notifyListeners();
  }

  void next() {
    final i = queue.indexOf(playing ?? const Song('', ''));
    if (i >= 0 && i + 1 < queue.length) play(queue[i + 1], queue: queue);
  }

  /// Restarts the song if it's been playing for a few seconds, else goes back one.
  void previous() {
    final song = playing;
    if (song == null) return;
    final i = queue.indexOf(song);
    if (_audio.position > const Duration(seconds: 3) || i <= 0) {
      play(song, queue: queue);
    } else {
      play(queue[i - 1], queue: queue);
    }
  }

  /// Player volume, 0.0 (silent) to 1.0 (full).
  double volume = 1.0;
  double _volumeBeforeMute = 1.0;

  void setVolume(double v) {
    volume = v.clamp(0.0, 1.0);
    if (volume > 0) _volumeBeforeMute = volume;
    _audio.setVolume(volume);
    notifyListeners();
  }

  void toggleMute() => setVolume(volume > 0 ? 0 : _volumeBeforeMute);

  void seek(Duration to) {
    _audio.seek(to);
    notifyListeners();
  }

  // ---- import
  /// Copies the song files at [paths] into the music folder and refreshes the
  /// library. Returns a one-line summary for the user.
  Future<String> importSongs(List<String> paths) async {
    if (importing) return 'Already importing';
    if (syncing) return 'Wait for the sync to finish, then import';
    importing = true;
    status = 'Importing ${paths.length} file(s)...';
    notifyListeners();
    String msg;
    try {
      final r = await MusicSync.importFiles(folder, paths);
      msg = [
        r.added == 1 ? 'Imported 1 song' : 'Imported ${r.added} songs',
        if (r.existing > 0) '${r.existing} already in your library',
        if (r.unsupported > 0) '${r.unsupported} not a supported audio file',
        if (r.failed > 0) '${r.failed} could not be copied',
      ].join(' - ');
    } catch (e) {
      msg = 'Could not import: $e';
    }
    importing = false;
    status = msg;
    await rescan();
    return msg;
  }

  // ---- delete
  /// Deletes the song's file from the music folder and removes it from the
  /// library, playlists and stats.
  Future<void> deleteSong(Song s) async {
    if (syncing) {
      status = 'Wait for the sync to finish before deleting songs';
      notifyListeners();
      return;
    }
    library.remove(s);
    counts.remove(s.path);
    songSecs.remove(s.path);
    for (final l in playlists.values) {
      l.remove(s.path);
    }
    if (playing == s) {
      _t?.cancel();
      playing = null;
      paused = false;
      ended = false;
      // Windows can't delete a file the player still has open.
      await _audio.stop();
    }
    _save();
    notifyListeners();
    try {
      await MusicSync.deleteSong(folder, s.path);
      status = 'Deleted ${s.title}';
    } catch (e) {
      status = 'Couldn\'t delete ${s.title}: $e';
    }
    _known.remove(s.path);
    // A song still waiting to be sent sits in the backend's table by number;
    // taking one out would leave the changes pointing at the wrong songs, so
    // rebuild the table from the songs that are still pending.
    if (_pending.remove(s.path)) await _rebuildIndex();
    _save();
    notifyListeners();
  }

  // ---- rename / remove
  /// Renames the song's file to [newTitle] (the extension stays). The other
  /// device gets the new name at the next sync.
  Future<void> renameSong(Song s, String newTitle) async {
    if (syncing) {
      status = 'Wait for the sync to finish before renaming songs';
      notifyListeners();
      return;
    }
    final title = newTitle.trim();
    final dot = s.path.lastIndexOf('.');
    final ext = dot > s.path.lastIndexOf('/') ? s.path.substring(dot) : '';
    if (title.isEmpty || RegExp(r'[\\/:*?"<>|]').hasMatch(title) || title.endsWith('.')) {
      status = 'That name can\'t be used for a file';
      notifyListeners();
      return;
    }
    if (title == s.title) return;
    final newFile = '$title$ext';
    if (playing == s) {
      _t?.cancel();
      playing = null;
      paused = false;
      ended = false;
      await _audio.stop(); // Windows can't rename a file the player has open
    }
    final ok = await MusicSync.renameSong(s.path, newFile);
    if (!ok) {
      status = 'Couldn\'t rename ${s.title} (a song with that name may exist, or it already has '
          'a change waiting - sync first)';
      notifyListeners();
      return;
    }
    final slash = s.path.lastIndexOf('/');
    final newPath = slash < 0 ? newFile : '${s.path.substring(0, slash + 1)}$newFile';
    final i = library.indexOf(s);
    if (i >= 0) library[i] = Song(newPath, title);
    void move<T>(Map<String, T> m) {
      final v = m.remove(s.path);
      if (v != null) m[newPath] = v;
    }

    move(counts);
    move(songSecs);
    for (final l in playlists.values) {
      final k = l.indexOf(s.path);
      if (k >= 0) l[k] = newPath;
    }
    if (_known.remove(s.path)) _known.add(newPath);
    if (_pending.remove(s.path)) _pending.add(newPath);
    status = 'Renamed to $title';
    _save();
    refreshDeviceStats();
  }

  /// Takes the song out of the library but keeps its file (the backend moves it
  /// to its "removed" folder). The other device removes it at the next sync.
  Future<void> removeSong(Song s) async {
    if (syncing) {
      status = 'Wait for the sync to finish before removing songs';
      notifyListeners();
      return;
    }
    if (playing == s) {
      _t?.cancel();
      playing = null;
      paused = false;
      ended = false;
      await _audio.stop();
    }
    final ok = await MusicSync.removeSong(s.path);
    if (!ok) {
      status = 'Couldn\'t remove ${s.title} (it may already have a change waiting - sync first)';
      notifyListeners();
      return;
    }
    library.remove(s);
    for (final l in playlists.values) {
      l.remove(s.path);
    }
    _known.remove(s.path);
    _pending.remove(s.path);
    status = 'Removed ${s.title} (a copy is kept in the removed folder)';
    _save();
    refreshDeviceStats();
  }

  /// Has the backend scan the music folder again, then rebuilds the library.
  Future<void> rescanAll() async {
    if (syncing) return;
    status = 'Scanning...';
    notifyListeners();
    final ok = await MusicSync.rescanBackend();
    await rescan();
    refreshDeviceStats();
    status = ok ? 'Scan finished - ${library.length} song(s)' : 'The scan failed';
    notifyListeners();
  }

  /// Forgets the backend's table, changes and paths and scans again.
  Future<void> resetSyncData() async {
    if (syncing) return;
    status = 'Resetting...';
    notifyListeners();
    final ok = await MusicSync.resetSyncData();
    _known.clear();
    _pending.clear();
    await rescan();
    refreshDeviceStats();
    status = ok ? 'Sync data reset' : 'Couldn\'t reset the sync data';
    notifyListeners();
  }

  Future<void> openRemovedFolder() => MusicSync.openRemovedFolder();

  /// Forgets the backend's table and changes, then adds the pending songs again.
  Future<void> _rebuildIndex() async {
    await MusicSync.resetIndex();
    final still = <String>{};
    for (final p in _pending) {
      if (await MusicSync.add(p)) still.add(p);
    }
    _pending
      ..clear()
      ..addAll(still);
  }

  // ---- playlists
  void createPlaylist(String name) {
    playlists.putIfAbsent(name, () => []);
    _save();
    notifyListeners();
  }

  void deletePlaylist(String name) {
    playlists.remove(name);
    _save();
    notifyListeners();
  }

  void addToPlaylist(String name, String path) {
    final l = playlists[name];
    if (l != null && !l.contains(path)) l.add(path);
    _save();
    notifyListeners();
  }

  void removeFromPlaylist(String name, String path) {
    playlists[name]?.remove(path);
    _save();
    notifyListeners();
  }

  void playPlaylist(String name) {
    final l = playlists[name];
    if (l != null && l.isNotEmpty) play(songByPath(l.first), queue: [for (final p in l) songByPath(p)]);
  }

  // ---- sync
  /// Makes a new key for this device (the backend saves it).
  Future<void> newKey() async {
    if (syncing) return;
    key = await MusicSync.newKey() ?? key;
    status = 'New key - enter it on your other device, then press Sync on both';
    notifyListeners();
  }

  /// Pairs with the other device using [typed] (or the saved key), sends the
  /// songs added since the last sync and downloads the ones it has.
  Future<void> connect(String typed) async {
    if (syncing) return;
    if (typed.isNotEmpty) key = typed;
    if (key == null) {
      await newKey();
      if (key == null) return;
    }
    syncing = true;
    status = 'Starting...';
    notifyListeners();
    await _sendStats();
    var outcome = const SyncOutcome(message: '');
    try {
      outcome = await MusicSync.sync(
        key: key!,
        onStatus: (m) {
          status = m;
          notifyListeners();
        },
      );
    } on ArgumentError catch (e) {
      outcome = SyncOutcome(message: e.message.toString());
    }
    // Songs that arrived are the other device's: don't send them back.
    _known.addAll(outcome.received);
    if (outcome.completed && _pending.isNotEmpty) {
      _pending.clear();
      await MusicSync.resetIndex(); // everything pending has been delivered
    }
    status = outcome.message;
    syncing = false;
    await rescan();
    refreshDeviceStats();
  }

  /// Gives the backend this device's play counts and listening time, so the
  /// sync passes them to the other device.
  Future<void> _sendStats() async {
    for (final s in List.of(library)) {
      final plays = counts[s.path] ?? 0;
      final secs = songSecs[s.path] ?? 0;
      if (plays > 0 || secs > 0) await MusicSync.setStats(s.path, plays, secs);
    }
  }

  Future<void> cancelSync() => MusicSync.cancel();

  /// Sends every song in the library on the next sync (e.g. to a new device).
  Future<void> sendAllAgain() async {
    if (syncing) return;
    _pending
      ..clear()
      ..addAll(library.map((s) => s.path));
    await _rebuildIndex();
    _save();
    status = '${_pending.length} song(s) will be sent on the next sync';
    notifyListeners();
  }

  /// How many songs wait for the next sync.
  int get pendingSongs => _pending.length;

  Future<void> openMusicFolder() => MusicSync.openFolder(folder);
}
