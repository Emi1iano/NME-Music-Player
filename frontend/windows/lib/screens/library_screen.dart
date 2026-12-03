import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../models/models.dart';
import '../services/store.dart';
import '../services/sync_api.dart';
import '../theme/app_theme.dart';
import '../widgets/glass.dart';

class LibraryScreen extends StatelessWidget {
  final Store s;
  const LibraryScreen(this.s, {super.key});

  Future<void> _confirmDelete(BuildContext c, Song song) async {
    final ok = await showDialog<bool>(
      context: c,
      builder: (d) => AlertDialog(
        title: const Text('Delete song?'),
        content: Text('"${song.title}" will be deleted from your music folder and removed from your '
            'playlists and stats. It will also be deleted from your other device the next time you sync.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent, foregroundColor: Colors.white),
            onPressed: () => Navigator.pop(d, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (ok == true) s.deleteSong(song);
  }

  Future<void> _rename(BuildContext c, Song song) async {
    final ctl = TextEditingController(text: song.title);
    final name = await showDialog<String>(
      context: c,
      builder: (d) => AlertDialog(
        title: const Text('Rename song'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'New name (without the file extension)'),
          onSubmitted: (v) => Navigator.pop(d, v),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(d, ctl.text), child: const Text('Rename')),
        ],
      ),
    );
    if (name != null) s.renameSong(song, name);
  }

  Future<void> _confirmRemove(BuildContext c, Song song) async {
    final ok = await showDialog<bool>(
      context: c,
      builder: (d) => AlertDialog(
        title: const Text('Remove song?'),
        content: Text('"${song.title}" will leave your library and be removed from your other device '
            'the next time you sync. A copy of the file is kept in the removed folder.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Remove')),
        ],
      ),
    );
    if (ok == true) s.removeSong(song);
  }

  /// Lets the user pick song files (or a whole folder) and copies them into
  /// the music folder.
  Future<void> _import(BuildContext c, {required bool wholeFolder}) async {
    final messenger = ScaffoldMessenger.of(c);
    void say(String m) => messenger.showSnackBar(SnackBar(content: Text(m)));
    if (!MusicSync.supported) {
      say('Importing music is only available in the Windows app');
      return;
    }
    final List<String> paths;
    if (wholeFolder) {
      final dir = await FilePicker.getDirectoryPath(dialogTitle: 'Choose a folder with music');
      if (dir == null) return;
      paths = await MusicSync.audioFilesIn(dir);
      if (paths.isEmpty) {
        say('No audio files found in that folder');
        return;
      }
    } else {
      final picked = await FilePicker.pickFiles(
        dialogTitle: 'Choose songs to import',
        type: FileType.custom,
        allowedExtensions: MusicSync.audioExtensions,
      );
      paths = [for (final f in picked) if (f.path != null) f.path!];
      if (paths.isEmpty) return;
    }
    say(await s.importSongs(paths));
  }

  @override
  Widget build(BuildContext c) => Glass(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(
              child: Text('Library', style: Theme.of(c).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w600)),
            ),
            OutlinedButton.icon(
              onPressed: s.importing ? null : () => _import(c, wholeFolder: true),
              icon: const Icon(Icons.folder_open, size: 18),
              label: const Text('Import folder'),
            ),
            const SizedBox(width: 8),
            FilledButton.icon(
              onPressed: s.importing ? null : () => _import(c, wholeFolder: false),
              icon: const Icon(Icons.library_add, size: 18),
              label: Text(s.importing ? 'Importing...' : 'Import music'),
            ),
          ]),
          const SizedBox(height: 12),
          Expanded(
            child: s.library.isEmpty
                ? Center(
                    child: Text('No songs yet. Use "Import music" above,\nput audio files in ${s.folder},\nor sync with another device.',
                        textAlign: TextAlign.center),
                  )
                : ListView.separated(
              itemCount: s.library.length,
              separatorBuilder: (_, __) => Divider(height: 1, color: c.pal.divider),
              itemBuilder: (_, i) {
                final song = s.library[i];
                final on = s.playing == song;
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(song.title, style: TextStyle(fontWeight: on ? FontWeight.w700 : FontWeight.w400)),
                  subtitle: Text(
                      '${s.counts[song.path] ?? 0} plays'
                      '${(s.otherPlays[song.path] ?? 0) > 0 ? ' - ${s.otherPlays[song.path]} on other devices' : ''}',
                      style: const TextStyle(fontSize: 12)),
                  leading: CircleAvatar(
                    backgroundColor: on ? c.pal.accent : c.pal.field,
                    child: Icon(on && !s.paused ? Icons.graphic_eq : Icons.play_arrow,
                        color: on ? c.pal.onAccent : c.pal.ink),
                  ),
                  trailing: PopupMenuButton<String>(
                    icon: const Icon(Icons.more_vert),
                    onSelected: (v) {
                      if (v == '_delete') {
                        _confirmDelete(c, song);
                      } else if (v == '_rename') {
                        _rename(c, song);
                      } else if (v == '_remove') {
                        _confirmRemove(c, song);
                      } else {
                        s.addToPlaylist(v, song.path);
                      }
                    },
                    itemBuilder: (_) => [
                      for (final name in s.playlists.keys)
                        PopupMenuItem(value: name, child: Text('Add to "$name"')),
                      if (s.playlists.isNotEmpty) const PopupMenuDivider(),
                      const PopupMenuItem(value: '_rename', child: Text('Rename')),
                      const PopupMenuItem(value: '_remove', child: Text('Remove (keep a copy)')),
                      const PopupMenuItem(
                        value: '_delete',
                        child: Text('Delete song', style: TextStyle(color: Colors.redAccent)),
                      ),
                    ],
                  ),
                  onTap: () => s.play(song),
                );
              },
            ),
          ),
        ]),
      );
}
