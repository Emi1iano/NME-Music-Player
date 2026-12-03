import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart' show ChangeNotifier, DateUtils;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../models/playback_stats.dart';
import 'app_log.dart';

/// Play counts and listening time per track, saved as JSON.
///
/// Keyed by Track.id (the path inside the Music folder), which is what the
/// backend's `update [path] playcount` / `update [path] playtime` commands use.
class Stats extends ChangeNotifier {
  // Singleton: one shared stats store (Stats.instance).
  Stats._();
  static final Stats instance = Stats._();

  late File _file; // playback_stats.json on the phone
  final _byTrack = <String, PlaybackStats>{}; // trackId -> its stats
  late File _dayFile; // listening_by_day.json
  final _byDay = <String, int>{}; // "2026-10-28" -> seconds listened that day
  Timer? _saveTimer; // pending "save to disk" (see _changed)
  // Plays and seconds the OTHER devices recorded, read from the backend's
  // song table after a sync (trackId -> (plays, seconds)). Not saved here:
  // the table is re-read at startup. Kept apart from _byTrack because only
  // this phone's own numbers are sent to the backend.
  final _fromOthers = <String, (int, int)>{};

  /// Loads saved stats from disk at startup.
  Future<void> init() async {
    final dir = await getApplicationSupportDirectory();
    _file = File(p.join(dir.path, 'playback_stats.json'));
    _dayFile = File(p.join(dir.path, 'listening_by_day.json'));
    if (await _dayFile.exists()) {
      try {
        final days =
            jsonDecode(await _dayFile.readAsString()) as Map<String, dynamic>;
        days.forEach((day, seconds) => _byDay[day] = seconds as int);
      } catch (e, st) {
        AppLog.instance.error(
          'Saved daily listening times were unreadable; starting fresh',
          e,
          st,
        );
      }
    }
    if (!await _file.exists()) return;
    try {
      final data = jsonDecode(await _file.readAsString()) as List;
      for (final e in data) {
        final stats = PlaybackStats.fromMap(e as Map<String, dynamic>);
        _byTrack[stats.trackId] = stats;
      }
    } catch (e, st) {
      // Corrupt file: start fresh rather than crash.
      AppLog.instance.error(
        'Saved listening stats were unreadable; starting fresh',
        e,
        st,
      );
    }
  }

  /// Stats for one track, counting every device (this phone plus what the
  /// other devices sent in syncs). Songs never played get an all-zero object
  /// instead of null, so screens don't need null checks.
  PlaybackStats of(String trackId) {
    final mine = _mine(trackId);
    final others = _fromOthers[trackId];
    if (others == null) return mine;
    return mine.copyWith(
      playCount: mine.playCount + others.$1,
      playtimeSeconds: mine.playtimeSeconds + others.$2,
    );
  }

  /// This phone's own stats for a track (what gets sent to the backend).
  PlaybackStats _mine(String trackId) =>
      _byTrack[trackId] ?? PlaybackStats(trackId: trackId, playCount: 0);

  /// Only this phone's own listening (for the backend, and "recently played").
  Iterable<PlaybackStats> get mine => _byTrack.values;

  /// Every track with stats from any device, combined.
  Iterable<PlaybackStats> get all =>
      {..._byTrack.keys, ..._fromOthers.keys}.map(of);

  /// Replaces what the other devices have recorded (Backend reads it from
  /// its song table after each sync). Screens redraw.
  void setFromOtherDevices(Map<String, (int, int)> stats) {
    _fromOthers
      ..clear()
      ..addAll(stats);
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
  /// PlaybackStats fields are final, so we store an updated copy.
  void addPlaytime(String trackId, int seconds) {
    final day = dayKey(DateTime.now());
    _byDay[day] = (_byDay[day] ?? 0) + seconds;
    final s = _mine(trackId);
    _byTrack[trackId] = s.copyWith(
      playtimeSeconds: s.playtimeSeconds + seconds,
      lastPlayed: DateTime.now(),
    );
    _changed();
  }

  /// Adds one play to a track (the player decides when a listen counts).
  void recordPlay(String trackId) {
    final s = _mine(trackId);
    _byTrack[trackId] = s.copyWith(
      playCount: s.playCount + 1,
      lastPlayed: DateTime.now(),
    );
    _changed();
  }

  /// A song file was renamed, so its id (path) changed: keep its stats.
  void renameTrack(String oldId, String newId) {
    final others = _fromOthers.remove(oldId);
    if (others != null) _fromOthers[newId] = others;
    final s = _byTrack.remove(oldId);
    if (s == null) return;
    _byTrack[newId] = PlaybackStats(
      trackId: newId,
      playCount: s.playCount,
      playtimeSeconds: s.playtimeSeconds,
      lastPlayed: s.lastPlayed,
    );
    _changed();
  }

  /// A song was deleted: drop its stats.
  void forgetTrack(String trackId) {
    _fromOthers.remove(trackId);
    if (_byTrack.remove(trackId) != null) _changed();
  }

  /// Seconds listened on each of the last [days] days, oldest first, ending
  /// today (days with no listening are 0). For the weekly chart.
  List<(DateTime, int)> lastDays(int days, {DateTime? now}) {
    final today = DateUtils.dateOnly(now ?? DateTime.now());
    return [
      for (var i = days - 1; i >= 0; i--)
        (
          today.subtract(Duration(days: i)),
          _byDay[dayKey(today.subtract(Duration(days: i)))] ?? 0,
        ),
    ];
  }

  /// "2026-10-28": the key a day's listening time is saved under (local time).
  static String dayKey(DateTime time) =>
      '${time.year}-${time.month.toString().padLeft(2, '0')}-${time.day.toString().padLeft(2, '0')}';

  /// Clears everything (the reset button on the Listening Stats screen).
  Future<void> reset() async {
    _byTrack.clear();
    _byDay.clear();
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

  /// Writes all stats to disk now (also called when the app goes to the
  /// background, so nothing is lost if the phone kills the app).
  Future<void> flush() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    await _file.writeAsString(jsonEncode([for (final s in all) s.toMap()]));
    // Keep a year of daily totals; older days aren't shown anywhere.
    final cutoff = dayKey(DateTime.now().subtract(const Duration(days: 366)));
    _byDay.removeWhere((day, _) => day.compareTo(cutoff) < 0);
    await _dayFile.writeAsString(jsonEncode(_byDay));
  }
}
