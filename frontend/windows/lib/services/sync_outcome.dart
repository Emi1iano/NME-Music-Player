/// What a sync did, for the Sync screen.
class SyncOutcome {
  const SyncOutcome({
    required this.message,
    this.paired = false,
    this.completed = false,
    this.sent = 0,
    this.received = const [],
    this.incomplete = 0,
  });

  final String message;

  /// Connected to the other device at some point.
  final bool paired;

  /// Connected, and every song we had to send was confirmed by the other side.
  final bool completed;
  final int sent;

  /// File names of the songs that arrived (they are in the music folder).
  final List<String> received;

  /// Songs whose hash check failed on arrival (the backend keeps the file).
  final int incomplete;
}

/// One other device's numbers for a song, from the backend's song table.
class DeviceStats {
  const DeviceStats(this.client, this.plays, this.seconds);
  final int client;
  final int plays;
  final int seconds;
}

/// A song as the backend's table knows it: this device's play numbers plus the
/// numbers the other devices sent at their last sync.
class SongStats {
  const SongStats({
    required this.path,
    required this.removed,
    required this.plays,
    required this.seconds,
    required this.others,
  });

  /// Relative to the music folder, '/' separated; empty if it isn't in it.
  final String path;
  final bool removed;
  final int plays;
  final int seconds;
  final List<DeviceStats> others;

  int get otherPlays => others.fold(0, (a, d) => a + d.plays);
  int get otherSeconds => others.fold(0, (a, d) => a + d.seconds);
}

/// Changes waiting for the next sync (the backend's changes.txt).
class PendingChanges {
  const PendingChanges({this.deletes = 0, this.removes = 0, this.renames = 0});
  final int deletes;
  final int removes;
  final int renames;
  int get total => deletes + removes + renames;
}
