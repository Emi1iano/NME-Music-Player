import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' show ChangeNotifier, DateUtils;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/playback_stats.dart';
import 'app_log.dart';

/// Play counts and listening time per track.
///
/// The backend's song table (music_table.txt) is the source of truth: it has
/// this phone's own column and one column per other device. [Backend] reads
/// it at startup and after every sync and hands it over with [setFromTable];
/// nothing here writes those numbers back.
///
/// Listening that hasn't been given to the backend yet is kept apart as "not
/// sent yet" (saved on the phone). [Backend] gives it to the backend
/// (`stat [path] set ...`, this phone's own column only) before each sync
/// and when the app goes to the background, then calls [markSent].
///
/// Also saved on the phone: minutes per song per day (the weekly chart) and
/// when each song was last played. Keyed by Track.id (the path inside the
/// Music folder).
class Stats extends ChangeNotifier {
  // Singleton: one shared stats store (Stats.instance).
  Stats._();
  static final Stats instance = Stats._();

  // Everything saved on the phone, in one file (listening_stats_v2.json).
  late File _file;
  // Older versions' files, read once to carry their data over.
  late File _oldStatsFile; // playback_stats.json
  late File _oldDayFile; // listening_by_day.json

  // From the song table: this phone's own column, and the other devices'
  // columns added up (trackId -> (plays, seconds)).
  final _sent = <String, (int, int)>{};
  final _fromOthers = <String, (int, int)>{};
  // Listening not given to the backend yet (trackId -> (plays, seconds)).
  final _notSent = <String, (int, int)>{};
  // "2026-10-28" -> {trackId: seconds listened that day}. Minutes from
  // before 1.6.7 have no song and are kept under the id "".
  final _byDay = <String, Map<String, int>>{};
  final _lastPlayed = <String, DateTime>{};
  // Play counts from before 1.6.7, used only if the backend can't load
  // (see finishMigration).
  Map<String, (int, int)>? _oldCounts;

  Timer? _saveTimer; // pending "save to disk" (see _changed)
  Future<void> _saving = Future.value(); // saves run one at a time

  /// Loads what's saved on the phone at startup. The song table's numbers
  /// arrive a moment later from [Backend].
  Future<void> init() async {
    final dir = await getApplicationSupportDirectory();
    _file = File(p.join(dir.path, 'listening_stats_v2.json'));
    _oldStatsFile = File(p.join(dir.path, 'playback_stats.json'));
    _oldDayFile = File(p.join(dir.path, 'listening_by_day.json'));
    // Saves go through a ".tmp" file (see flush), so this one is always whole.
    if (await _file.exists()) {
      try {
        _read(jsonDecode(await _file.readAsString()) as Map<String, dynamic>);
      } catch (e, st) {
        AppLog.instance.error(
          'Saved listening stats were unreadable; starting from the song table',
          e,
          st,
        );
      }
      return;
    }
    await _readOldFiles();
  }

  void _read(Map<String, dynamic> data) {
    (data['notSent'] as Map<String, dynamic>? ?? {}).forEach((id, v) {
      final l = v as List;
      _notSent[id] = (l[0] as int, l[1] as int);
    });
    (data['byDay'] as Map<String, dynamic>? ?? {}).forEach((day, songs) {
      _byDay[day] = {
        for (final e in (songs as Map<String, dynamic>).entries)
          e.key: e.value as int,
      };
    });
    (data['lastPlayed'] as Map<String, dynamic>? ?? {}).forEach((id, t) {
      final time = DateTime.tryParse(t as String);
      if (time != null) _lastPlayed[id] = time;
    });
  }

  /// First start of 1.6.7: bring over the daily minutes (they have no song,
  /// so they go under "") and when songs were last played. Old play counts
  /// aren't trusted (they mixed in other devices' plays): the song table has
  /// the real ones.
  Future<void> _readOldFiles() async {
    try {
      if (await _oldDayFile.exists()) {
        final days = jsonDecode(
          await _oldDayFile.readAsString(),
        ) as Map<String, dynamic>;
        days.forEach((day, seconds) => _byDay[day] = {'': seconds as int});
      }
    } catch (e) {
      AppLog.instance.warning('Old daily listening times were unreadable', e);
    }
    try {
      if (await _oldStatsFile.exists()) {
        final old = <String, (int, int)>{};
        for (final e
            in jsonDecode(await _oldStatsFile.readAsString()) as List) {
          final s = PlaybackStats.fromMap(e as Map<String, dynamic>);
          old[s.trackId] = (s.playCount, s.playtimeSeconds);
          if (s.lastPlayed != null) _lastPlayed[s.trackId] = s.lastPlayed!;
        }
        _oldCounts = old;
      }
    } catch (e) {
      AppLog.instance.warning('Old listening stats were unreadable', e);
    }
    _changed();
  }

  /// Called once at startup after the backend loaded (or didn't). Without a
  /// backend there's no song table, so the old play counts are kept as "not
  /// sent yet" instead of being dropped.
  void finishMigration({required bool backendLoaded}) {
    final old = _oldCounts;
    _oldCounts = null;
    if (old == null) return;
    if (!backendLoaded) {
      _notSent.addAll(old);
      _changed();
    }
    // The old files are no longer used.
    for (final f in [_oldStatsFile, _oldDayFile]) {
      f.delete().ignore();
    }
  }

  /// Stats for one track, counting every device: the song table (this
  /// phone + other devices) plus this phone's listening not sent yet. Songs
  /// never played get an all-zero object instead of null, so screens don't
  /// need null checks.
  PlaybackStats of(String trackId) {
    final (plays, seconds) = _add(
      _add(_sent[trackId], _notSent[trackId]),
      _fromOthers[trackId],
    );
    return PlaybackStats(
      trackId: trackId,
      playCount: plays,
      playtimeSeconds: seconds,
      lastPlayed: _lastPlayed[trackId],
    );
  }

  static (int, int) _add((int, int)? a, (int, int)? b) =>
      ((a?.$1 ?? 0) + (b?.$1 ?? 0), (a?.$2 ?? 0) + (b?.$2 ?? 0));

  /// Every track with stats from any device, combined.
  Iterable<PlaybackStats> get all =>
      {..._sent.keys, ..._notSent.keys, ..._fromOthers.keys}.map(of);

  /// Songs with listening the backend hasn't been given yet.
  Iterable<String> get notSentIds => _notSent.keys;

  /// This phone's own total for a song (song table + not sent yet): what to
  /// give the backend, and the part of [notSentIds] it includes.
  ((int, int) total, (int, int) notSent) ownTotal(String trackId) {
    final notSent = _notSent[trackId] ?? (0, 0);
    return (_add(_sent[trackId], notSent), notSent);
  }

  /// The backend now has [total] as this phone's numbers for the song.
  /// [notSent] is the part of it that was "not sent yet" when it was read;
  /// listening added since then stays not sent.
  void markSent(String trackId, (int, int) total, (int, int) notSent) {
    _sent[trackId] = total;
    final left = _notSent[trackId];
    if (left != null) {
      final rest = (left.$1 - notSent.$1, left.$2 - notSent.$2);
      if (rest.$1 <= 0 && rest.$2 <= 0) {
        _notSent.remove(trackId);
      } else {
        _notSent[trackId] = rest;
      }
    }
    _changed();
  }

  /// The numbers in the backend's song table (read at startup and after
  /// every sync): this phone's own column and the other devices' columns,
  /// per song. They replace what was shown before.
  void setFromTable({
    required Map<String, (int, int)> own,
    required Map<String, (int, int)> others,
  }) {
    _sent
      ..clear()
      ..addAll(own);
    _fromOthers
      ..clear()
      ..addAll(others);
    notifyListeners();
  }

  // Totals for the Listening Stats screen. "fold" adds up a value across
  // every item in the list, starting from 0.
  int get totalPlays => all.fold(0, (sum, s) => sum + s.playCount);
  int get totalSeconds => all.fold(0, (sum, s) => sum + s.playtimeSeconds);

  /// Most-played first.
  List<PlaybackStats> top(int count) {
    final list = all.where((s) => s.playCount > 0).toList()
      ..sort((a, b) {
        final c = b.playCount.compareTo(a.playCount);
        return c != 0 ? c : b.playtimeSeconds.compareTo(a.playtimeSeconds);
      });
    return list.take(count).toList();
  }

  /// Adds listening time to a track (the player calls this every second).
  void addPlaytime(String trackId, int seconds) {
    final day = _byDay.putIfAbsent(dayKey(DateTime.now()), () => {});
    day[trackId] = (day[trackId] ?? 0) + seconds;
    final (plays, secs) = _notSent[trackId] ?? (0, 0);
    _notSent[trackId] = (plays, secs + seconds);
    _lastPlayed[trackId] = DateTime.now();
    _changed();
  }

  /// Adds one play to a track (the player decides when a listen counts).
  void recordPlay(String trackId) {
    final (plays, secs) = _notSent[trackId] ?? (0, 0);
    _notSent[trackId] = (plays + 1, secs);
    _lastPlayed[trackId] = DateTime.now();
    _changed();
  }

  /// A song file was renamed, so its id (path) changed: keep its stats.
  /// (The backend renames it in the song table itself.)
  void renameTrack(String oldId, String newId) {
    void move<T>(Map<String, T> map) {
      final v = map.remove(oldId);
      if (v != null) map[newId] = v;
    }

    move(_sent);
    move(_fromOthers);
    move(_notSent);
    move(_lastPlayed);
    for (final day in _byDay.values) {
      move(day);
    }
    _changed();
  }

  /// A song was deleted: drop all its stats, including its minutes in the
  /// daily chart. (The backend marks it deleted in the song table, and
  /// those rows aren't read back.)
  void forgetTrack(String trackId) {
    _sent.remove(trackId);
    _fromOthers.remove(trackId);
    _notSent.remove(trackId);
    _lastPlayed.remove(trackId);
    for (final day in _byDay.values) {
      day.remove(trackId);
    }
    _byDay.removeWhere((_, songs) => songs.isEmpty);
    _changed();
  }

  /// Seconds listened on each of the last [days] days, oldest first, ending
  /// today (days with no listening are 0). For the weekly chart.
  List<(DateTime, int)> lastDays(int days, {DateTime? now}) {
    final today = DateUtils.dateOnly(now ?? DateTime.now());
    return [
      for (var i = days - 1; i >= 0; i--)
        (
          today.subtract(Duration(days: i)),
          (_byDay[dayKey(today.subtract(Duration(days: i)))] ?? const {}).values
              .fold(0, (sum, s) => sum + s),
        ),
    ];
  }

  /// "2026-10-28": the key a day's listening time is saved under (local time).
  static String dayKey(DateTime time) =>
      '${time.year}-${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')}';

  /// Clears everything shown: totals, the daily chart, last played. Used by
  /// the Reset buttons; [Backend] also zeroes or empties the song table, so
  /// the numbers don't come back on the next reload.
  Future<void> reset() async {
    _sent.clear();
    _fromOthers.clear();
    _notSent.clear();
    _byDay.clear();
    _lastPlayed.clear();
    _changed();
    await flush();
  }

  void _changed() {
    notifyListeners(); // screens showing stats redraw right away
    // Playtime ticks every second; batch the disk writes.
    // "??=" only starts a timer if one isn't already waiting, so we save at
    // most once every 10 seconds instead of every second.
    _saveTimer ??= Timer(const Duration(seconds: 10), flush);
  }

  /// Writes everything to disk now (also called when the app goes to the
  /// background, so nothing is lost if the phone closes the app).
  ///
  /// Saves safely: the data goes to a ".tmp" file first, which then replaces
  /// the real one in a single step. If the app is closed mid-save, the old
  /// file is still whole (an interrupted write used to leave it empty and
  /// wipe the stats). Saves run one at a time.
  Future<void> flush() {
    _saveTimer?.cancel();
    _saveTimer = null;
    return _saving = _saving.then((_) async {
      // Keep a year of days; older ones aren't shown anywhere.
      final cutoff = dayKey(DateTime.now().subtract(const Duration(days: 366)));
      _byDay.removeWhere((day, _) => day.compareTo(cutoff) < 0);
      final json = jsonEncode({
        'notSent': {
          for (final e in _notSent.entries) e.key: [e.value.$1, e.value.$2],
        },
        'byDay': _byDay,
        'lastPlayed': {
          for (final e in _lastPlayed.entries) e.key: e.value.toIso8601String(),
        },
      });
      try {
        final tmp = File('${_file.path}.tmp');
        await tmp.writeAsString(json, flush: true);
        await tmp.rename(_file.path);
      } catch (e, st) {
        AppLog.instance.error('Could not save listening stats', e, st);
      }
    });
  }
}
