import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:audio_metadata_reader/audio_metadata_reader.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/album.dart';
import '../models/artist.dart';
import '../models/track.dart';
import 'app_log.dart';
import 'backend.dart';
import 'stats.dart';

// The ways the Songs tab can be ordered (chosen with the ⇅ button).
enum SortMode { title, artist, recentlyAdded, mostPlayed }

// Gives each SortMode a human-readable name for the sort menu.
extension SortModeLabel on SortMode {
  String get label => switch (this) {
    SortMode.title => 'Title',
    SortMode.artist => 'Artist',
    SortMode.recentlyAdded => 'Recently added',
    SortMode.mostPlayed => 'Most played',
  };
}

// Only files ending in one of these are treated as songs.
const audioExtensions = {
  '.mp3', '.m4a', '.aac', '.wav', '.flac', '.ogg', '.opus', //
};

/// Finds every song in the app's Music folder and turns it into
/// [Track], [Album] and [Artist] objects.
///
/// It's a ChangeNotifier: whenever the library changes it calls
/// notifyListeners(), and every screen wrapped in a ListenableBuilder
/// redraws itself automatically.
class Library extends ChangeNotifier {
  // Singleton: the private constructor + static instance means the whole
  // app shares ONE library (Library.instance) instead of creating copies.
  Library._();
  static final Library instance = Library._();

  late String baseDir; // The app's data folder (holds app/ for the backend)
  late Directory musicDir; // The songs: the backend's music folder (<baseDir>/testing/app/music)
  late Directory _artDir; // Where we cache cover images pulled out of the files

  // The data the screens show.
  List<Track> _tracks = [];
  List<Album> _albums = [];
  List<Artist> _artists = [];

  // Lookup tables ("maps") so we can find things by id instantly instead of
  // searching through the whole list every time.
  final _trackById = <String, Track>{};
  final _albumById = <String, Album>{};
  final _albumTracks = <String, List<Track>>{}; // albumId  -> its tracks
  final _artistTracks = <String, List<Track>>{}; // artistId -> their tracks
  final _artistNames = <String, String>{}; // artistId -> display name

  SortMode _sortMode = SortMode.title;
  // Songs that arrived from another device and haven't been played yet
  // (they get a "NEW" tag). Saved, so the tag survives restarting the app.
  Set<String> _newIds = {};
  static const _newPrefsKey = 'new_from_sync';
  bool scanning = true; // true while the folder is being read (shows a spinner)
  bool _scanInProgress = false; // stops two scans from running at the same time

  // Read-only access for the screens (they can look but not change the lists).
  // Songs deleted a moment ago: hidden from the Songs list while the
  // "Deleted • Undo" message is up; the file is only removed afterwards.
  final _hidden = <String>{};
  List<Track> get tracks => _hidden.isEmpty
      ? _tracks
      : _tracks.where((t) => !_hidden.contains(t.id)).toList();
  List<Album> get albums => _albums;
  List<Artist> get artists => _artists;
  SortMode get sortMode => _sortMode;

  // Helpers so screens can turn an id into something they can display.
  Track? trackById(String id) => _trackById[id];
  Album? albumById(String id) => _albumById[id];
  String artistName(String artistId) =>
      _artistNames[artistId] ?? 'Unknown Artist';
  String albumTitle(String albumId) =>
      _albumById[albumId]?.title ?? 'Unknown Album';

  /// Songs on an album, in disc/track order.
  List<Track> tracksOf(Album album) => _albumTracks[album.id] ?? const [];

  /// Songs by an artist, A–Z.
  List<Track> tracksBy(Artist artist) => _artistTracks[artist.id] ?? const [];

  /// Albums that contain at least one song by [artist].
  List<Album> albumsBy(Artist artist) {
    final ids = tracksBy(artist).map((t) => t.albumId).toSet();
    return _albums.where((a) => ids.contains(a.id)).toList();
  }

  /// A track with cover art to stand in for an album/artist picture.
  Track? coverFor(List<Track> tracks) =>
      tracks.where((t) => t.artworkPath != null).firstOrNull ??
      tracks.firstOrNull;

  /// Runs once at startup: finds/creates the Music folder and loads the
  /// saved sort choice.
  Future<void> init() async {
    // Android: /storage/emulated/0/Android/data/<app id>/files/testing/app/music
    //   (reachable from a PC over USB).
    // iOS: <app>/Documents/testing/app/music (visible in the Files app).
    // The songs live in the backend's own music folder, so Emiliano's
    // backend and the app see the same files.
    final base = Platform.isAndroid
        ? (await getExternalStorageDirectory() ??
              await getApplicationDocumentsDirectory())
        : await getApplicationDocumentsDirectory();
    baseDir = base.path;
    musicDir = Directory(Backend.musicFolderIn(baseDir));
    await musicDir.create(recursive: true);
    await _moveOldMusicFolders();
    await _checkWritable();
    // Songs the other device sends, renames or deletes during a sync.
    Backend.instance.onFilesChanged = scan;
    Backend.instance.onSongReceived = markNew;

    _artDir = Directory(
      p.join((await getApplicationCacheDirectory()).path, 'art'),
    );
    await _artDir.create(recursive: true);

    // SharedPreferences = small key/value storage that survives app restarts.
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getInt('sortMode') ?? 0;
    _sortMode = SortMode.values[saved.clamp(0, SortMode.values.length - 1)];
    _newIds = prefs.getStringList(_newPrefsKey)?.toSet() ?? {};
  }

  /// Older versions kept songs in `baseDir/music` (and 1.2 in
  /// `baseDir/app/music`); the backend now keeps them in its own folder.
  /// Move them over so nobody's library disappears after updating.
  Future<void> _moveOldMusicFolders() async {
    final olds = {
      p.join(baseDir, 'music'),
      p.join(baseDir, 'app', 'music'),
      p.join(baseDir, 'testing', 'app', 'music'),
    }..remove(musicDir.path);
    for (final path in olds) {
      final old = Directory(path);
      if (!await old.exists()) continue;
      var moved = 0;
      try {
        await for (final entity in old.list()) {
          final target = p.join(musicDir.path, p.basename(entity.path));
          if (await FileSystemEntity.type(target) !=
              FileSystemEntityType.notFound)
            continue;
          await entity.rename(target);
          moved++;
        }
        if (await old.list().isEmpty) await old.delete();
        AppLog.instance.info(
          'Moved $moved item(s) from $path to the music folder',
        );
      } catch (e, st) {
        AppLog.instance.error(
          'Could not move the old music folder $path',
          e,
          st,
        );
      }
    }
  }

  /// Makes sure the app can save files into its Music folder (needed for
  /// Import songs). If a leftover folder from an older install belongs to a
  /// different app user, Android blocks writes; this puts a clear explanation
  /// in the debug log instead of a confusing "Permission denied" later.
  Future<void> _checkWritable() async {
    final probe = File(p.join(musicDir.path, '.write_test'));
    try {
      await probe.writeAsString('ok');
      await probe.delete();
    } catch (e) {
      AppLog.instance.warning(
        'Music folder is not writable, so Import songs will fail. '
        'Fix: uninstall the app, delete ${musicDir.path} from a computer, '
        'then reinstall.',
        e,
      );
    }
  }

  /// Reads every song in the Music folder and rebuilds the library.
  /// Called at startup and whenever the user taps refresh / pulls down.
  Future<void> scan() async {
    if (_scanInProgress) return;
    _scanInProgress = true;
    scanning = true;
    notifyListeners(); // show the loading spinner
    try {
      final musicPath = musicDir.path;
      final artPath = _artDir.path;
      // Isolate.run = do the heavy file reading on a separate thread,
      // so the UI stays smooth even with thousands of songs.
      final watch = Stopwatch()..start();
      final result = await Isolate.run(() => _scanFolder(musicPath, artPath));
      _build(result.files);
      _sort();
      // Record what happened so testers' logs show it.
      AppLog.instance.info(
        'Scanned Music folder: ${_tracks.length} songs, '
        '${_albums.length} albums in ${watch.elapsedMilliseconds} ms',
      );
      for (final problem in result.problems) {
        AppLog.instance.warning(problem);
      }
      // Tell the backend about songs it isn't tracking yet (runs in the
      // background; the list on screen doesn't wait for it).
      unawaited(Backend.instance.registerNew(_tracks.map((t) => t.id)));
    } catch (e, st) {
      AppLog.instance.error('Scanning the Music folder failed', e, st);
    } finally {
      // "finally" runs even if something above failed, so the spinner never gets stuck.
      _scanInProgress = false;
      scanning = false;
      notifyListeners();
    }
  }

  /// Deletes a song, then rescans. Goes through the backend's `delete`, so
  /// the other device deletes it too at the next sync. Only without a
  /// backend (not built for this platform) is the file just deleted here.
  /// Returns false if it wasn't deleted; Backend.deleteProblem says why.
  ///
  /// Deleting it here only would leave the other device with the song, and
  /// the next sync would even send it back, so when the backend is there the
  /// app never does that: during a sync it asks to wait instead.
  Future<bool> deleteTrack(Track track) async {
    final backend = Backend.instance;
    if (backend.available) {
      if (backend.isSyncing) {
        backend.deleteProblem =
            'A sync is running. Delete it when the sync is done.';
        return false;
      }
      if (!await backend.delete(track.id)) return false;
      AppLog.instance.info(
        'Deleted "${track.id}" (backend will tell the other device)',
      );
      clearNew(track.id);
      await scan();
      return true;
    }
    final file = File(p.join(musicDir.path, track.id));
    try {
      if (await file.exists()) await file.delete();
    } catch (e, st) {
      AppLog.instance.error('Could not delete "${track.id}"', e, st);
      return false;
    }
    AppLog.instance.info('Deleted "${track.id}" on this device only');
    clearNew(track.id);
    await scan();
    return true;
  }

  /// Hides a song from the Songs list (it's about to be deleted).
  void hideTrack(String trackId) {
    if (_hidden.add(trackId)) notifyListeners();
  }

  /// Shows it again ("Undo", or the delete is done and it's gone anyway).
  void unhideTrack(String trackId) {
    if (_hidden.remove(trackId)) notifyListeners();
  }

  /// True for a song that arrived by sync and hasn't been played yet.
  bool isNew(String trackId) => _newIds.contains(trackId);

  /// A song arrived from the other device. Its id is its path inside the
  /// Music folder; received songs are saved at the top of it, so that's the
  /// file name.
  void markNew(String trackId) {
    if (_newIds.add(trackId)) _saveNew();
  }

  /// The song was played (or deleted): drop its "NEW" tag.
  void clearNew(String trackId) {
    if (_newIds.remove(trackId)) _saveNew();
  }

  void _saveNew() {
    notifyListeners();
    SharedPreferences.getInstance().then(
      (prefs) => prefs.setStringList(_newPrefsKey, _newIds.toList()),
    );
  }

  /// Changes the Songs tab order and remembers the choice for next time.
  Future<void> setSortMode(SortMode mode) async {
    _sortMode = mode;
    _sort();
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('sortMode', mode.index);
  }

  /// Re-sorts after play counts change (only matters for "Most played").
  void refreshSort() {
    if (_sortMode != SortMode.mostPlayed) return;
    _sort();
    notifyListeners();
  }

  /// Turns the raw file info from the scan into our Track / Album / Artist
  /// models and fills in all the lookup tables.
  void _build(List<_ScannedFile> files) {
    // Start from a clean slate every scan.
    _trackById.clear();
    _albumById.clear();
    _albumTracks.clear();
    _artistTracks.clear();
    _artistNames.clear();

    // Artist ids are made from the name in lowercase, so "DNCE" and "dnce"
    // end up as the same artist.
    String artistIdFor(String name) {
      final id = 'artist:${name.toLowerCase()}';
      _artistNames.putIfAbsent(id, () => name);
      return id;
    }

    // Same album name + album artist tag is one album. Without that tag, fall
    // back to the folder, so tracks with featured artists stay together.
    final byAlbum = <String, List<_ScannedFile>>{};
    for (final f in files) {
      final owner = f.albumArtist?.toLowerCase() ?? p.dirname(f.relativePath);
      (byAlbum['album:${f.album.toLowerCase()}|$owner'] ??= []).add(f);
    }

    final tracks = <Track>[];
    final albums = <Album>[];
    byAlbum.forEach((albumId, group) {
      // Pick who the album belongs to: the "album artist" tag if a file has
      // it, otherwise the one artist on every song, otherwise "Various Artists".
      final artistNames = group.map((f) => f.artist.toLowerCase()).toSet();
      final albumArtist =
          group.map((f) => f.albumArtist).nonNulls.firstOrNull ??
          (artistNames.length == 1 ? group.first.artist : 'Various Artists');
      final cover = group.map((f) => f.artPath).nonNulls.firstOrNull;

      final album = Album(
        id: albumId,
        title: group.first.album,
        artistId: artistIdFor(albumArtist),
        artworkUrl: cover,
        releaseYear: group.map((f) => f.year).nonNulls.firstOrNull ?? 0,
      );
      albums.add(album);
      _albumById[albumId] = album;

      // Create a Track for every song on this album.
      for (final f in group) {
        final track = Track(
          // The id is the path INSIDE the Music folder (e.g. "Album/song.mp3"),
          // so the same song has the same id on every device — this is what
          // the backend's "update [path] ..." commands will refer to.
          id: f.relativePath,
          title: f.title,
          artistId: artistIdFor(f.artist),
          albumId: albumId,
          audioUrl: f.path,
          durationSeconds: f.durationSeconds,
          artworkPath: f.artPath,
          trackNumber: f.trackNumber,
          discNumber: f.discNumber,
          dateAdded: f.modified,
        );
        tracks.add(track);
        _trackById[track.id] = track;
        (_albumTracks[albumId] ??= []).add(track);
        (_artistTracks[track.artistId] ??= []).add(track);
      }
    });

    // Album order: disc 1 before disc 2, then by track number, then by title.
    int trackOrder(Track a, Track b) {
      final disc = (a.discNumber ?? 1).compareTo(b.discNumber ?? 1);
      if (disc != 0) return disc;
      final n = (a.trackNumber ?? 9999).compareTo(b.trackNumber ?? 9999);
      return n != 0 ? n : _cmp(a.title, b.title);
    }

    for (final list in _albumTracks.values) {
      list.sort(trackOrder);
    }
    for (final list in _artistTracks.values) {
      list.sort((a, b) => _cmp(a.title, b.title));
    }

    _tracks = tracks;
    _albums = albums..sort((a, b) => _cmp(a.title, b.title));
    _artists = [
      for (final id in _artistTracks.keys)
        Artist(id: id, name: _artistNames[id]!),
    ]..sort((a, b) => _cmp(a.name, b.name));
  }

  /// Re-orders the Songs tab list based on the current [SortMode].
  void _sort() {
    switch (_sortMode) {
      case SortMode.title:
        _tracks.sort((a, b) => _cmp(a.title, b.title));
      case SortMode.artist:
        _tracks.sort((a, b) {
          final c = _cmp(artistName(a.artistId), artistName(b.artistId));
          return c != 0 ? c : _cmp(a.title, b.title);
        });
      case SortMode.recentlyAdded:
        _tracks.sort(
          (a, b) => (b.dateAdded ?? DateTime(0)).compareTo(
            a.dateAdded ?? DateTime(0),
          ),
        );
      case SortMode.mostPlayed:
        final stats = Stats.instance;
        _tracks.sort((a, b) {
          final c = stats
              .of(b.id)
              .playCount
              .compareTo(stats.of(a.id).playCount);
          return c != 0 ? c : _cmp(a.title, b.title);
        });
    }
  }

  // Case-insensitive A–Z comparison ("apple" and "Apple" sort together).
  static int _cmp(String a, String b) =>
      a.toLowerCase().compareTo(b.toLowerCase());
}

/// What the background scan reads from one file. It's a plain data holder
/// that gets passed back from the background thread to the main app.
class _ScannedFile {
  final String path;
  final String relativePath;
  final String title;
  final String artist;
  final String album;
  final String? albumArtist;
  final int? year;
  final int? trackNumber;
  final int? discNumber;
  final int durationSeconds;
  final String? artPath;
  final DateTime modified;

  _ScannedFile({
    required this.path,
    required this.relativePath,
    required this.title,
    required this.artist,
    required this.album,
    required this.albumArtist,
    required this.year,
    required this.trackNumber,
    required this.discNumber,
    required this.durationSeconds,
    required this.artPath,
    required this.modified,
  });
}

/// Runs in a background isolate so large folders don't freeze the UI.
/// Returns the songs it read, plus a message for each file it had trouble with.
({List<_ScannedFile> files, List<String> problems}) _scanFolder(
  String musicPath,
  String artPath,
) {
  final results = <_ScannedFile>[];
  final problems = <String>[];
  final files = Directory(musicPath)
      .listSync(recursive: true, followLinks: false)
      .whereType<File>()
      .where(
        (f) => audioExtensions.contains(p.extension(f.path).toLowerCase()),
      );

  for (final file in files) {
    final modified = file.lastModifiedSync();
    String? title, artist, album, albumArtist, cover;
    int? year, trackNumber, discNumber;
    Duration? duration;

    try {
      // Read the song's tags (ID3 for mp3, etc.), including the cover image.
      final meta = readMetadata(file, getImage: true);
      title = meta.title;
      artist = meta.artist;
      album = meta.album;
      albumArtist = meta.albumArtist;
      final y = meta.year?.year;
      year = (y != null && y > 0) ? y : null;
      trackNumber = meta.trackNumber;
      discNumber = meta.discNumber;
      duration = meta.duration;
      cover = _saveCover(meta.pictures, file.path, modified, artPath);
    } catch (e) {
      // Unreadable or untagged file: fall back to the file name, but note it
      // in the debug log.
      problems.add(
        'Could not read tags of "${p.relative(file.path, from: musicPath)}": $e',
      );
    }

    // No tags: many downloads are named "Artist - Title.mp3", so use that.
    final guess = guessFromFileName(p.basenameWithoutExtension(file.path));
    results.add(
      _ScannedFile(
        path: file.path,
        // Forward slashes on every platform so ids match across devices.
        relativePath: p.posix.joinAll(
          p.split(p.relative(file.path, from: musicPath)),
        ),
        title: _orElse(title, guess.title),
        artist: _orElse(artist, guess.artist ?? 'Unknown Artist'),
        album: _orElse(album, 'Unknown Album'),
        albumArtist: (albumArtist == null || albumArtist.trim().isEmpty)
            ? null
            : albumArtist.trim(),
        year: year,
        trackNumber: trackNumber,
        discNumber: discNumber,
        durationSeconds: duration?.inSeconds ?? 0,
        artPath: cover,
        modified: modified,
      ),
    );
  }
  return (files: results, problems: problems);
}

/// Artist and title from a file name, for songs without tags:
///   "Ellie Goulding - Burn"                     -> Ellie Goulding / Burn
///   "03 - Daft Punk - Get Lucky (Official Video)" -> Daft Punk / Get Lucky
///   "Cry for you"                               -> (no artist) / Cry for you
/// Leading track numbers and "(Official Video)" / "[Lyrics]"-style extras are
/// dropped; underscores count as spaces.
({String? artist, String title}) guessFromFileName(String name) {
  var base = name.replaceAll('_', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();
  // "01 - ", "01. ", "1) " at the start: a track number, not part of the name.
  base = base.replaceFirst(RegExp(r'^\d{1,3}\s*[-.)]\s+'), '');
  // Extras like "(Official Video)", "[Lyrics]", "(Audio)", "(HQ)".
  base = base
      .replaceAll(
        RegExp(
          r'\s*[\(\[][^\)\]]*\b(official|video|audio|lyrics?|visuali[sz]er|hq|hd|4k)\b[^\)\]]*[\)\]]',
          caseSensitive: false,
        ),
        '',
      )
      .trim();
  // "Artist - Title" (also with an en/em dash).
  final parts = base.split(RegExp(r'\s+[-–—]\s+'));
  if (parts.length >= 2 && parts.first.trim().isNotEmpty) {
    final title = parts.sublist(1).join(' - ').trim();
    if (title.isNotEmpty) return (artist: parts.first.trim(), title: title);
  }
  return (artist: null, title: base.isEmpty ? name : base);
}

// Returns [value], or [fallback] if the tag was missing or blank.
String _orElse(String? value, String fallback) =>
    (value == null || value.trim().isEmpty) ? fallback : value.trim();

/// Writes the song's cover to the cache so both the UI and the lock screen
/// can load it from a file. The file name is an md5 hash of the song path,
/// so each song always maps to the same image file.
String? _saveCover(
  List<Picture> pictures,
  String songPath,
  DateTime modified,
  String artPath,
) {
  if (pictures.isEmpty) return null;
  final picture = pictures.firstWhere(
    (pic) => pic.pictureType == PictureType.coverFront,
    orElse: () => pictures.first,
  );
  final ext = picture.mimetype.contains('png') ? 'png' : 'jpg';
  final name = md5.convert(utf8.encode(songPath)).toString();
  final out = File(p.join(artPath, '$name.$ext'));
  if (!out.existsSync() || out.lastModifiedSync().isBefore(modified)) {
    out.writeAsBytesSync(picture.bytes);
  }
  return out.path;
}
