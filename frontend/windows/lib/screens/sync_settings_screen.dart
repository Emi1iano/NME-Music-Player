import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/store.dart';
import '../services/sync_api.dart';
import '../theme/app_theme.dart';
import '../widgets/glass.dart';

class SyncSettingsScreen extends StatefulWidget {
  final Store s;
  const SyncSettingsScreen(this.s, {super.key});
  @override
  State<SyncSettingsScreen> createState() => _SyncSettingsScreenState();
}

class _SyncSettingsScreenState extends State<SyncSettingsScreen> {
  final ctl = TextEditingController();

  @override
  void dispose() {
    ctl.dispose();
    super.dispose();
  }

  InputDecoration _field(BuildContext c, String hint) => InputDecoration(
        hintText: hint,
        filled: true,
        fillColor: c.pal.field,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(16), borderSide: BorderSide.none),
      );

  Future<void> _confirmReset(BuildContext c) async {
    final ok = await showDialog<bool>(
      context: c,
      builder: (d) => AlertDialog(
        title: const Text('Reset sync data?'),
        content: const Text('The sync backend forgets its song list, waiting changes and the other '
            'device\'s play numbers, then scans your music folder again. Your songs are not touched. '
            'Use this if syncing behaves strangely.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(d, true), child: const Text('Reset')),
        ],
      ),
    );
    if (ok == true) widget.s.resetSyncData();
  }

  @override
  Widget build(BuildContext c) {
    final s = widget.s;

    return Glass(
      child: ListView(children: [
        Text('Sync', style: Theme.of(c).textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w600)),
        const SizedBox(height: 16),
        const Text('Your key'),
        Row(children: [
          SelectableText(s.key ?? 'none yet',
              style: const TextStyle(fontSize: 28, letterSpacing: 6, fontWeight: FontWeight.w700)),
          if (s.key != null)
            IconButton(
              tooltip: 'Copy key',
              icon: const Icon(Icons.copy, size: 18),
              onPressed: () => Clipboard.setData(ClipboardData(text: s.key!)),
            ),
        ]),
        const SizedBox(height: 14),
        TextField(
          controller: ctl,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(8)],
          decoration: _field(c, 'Enter the other device\'s 8-digit key, or leave empty to use yours'),
        ),
        const SizedBox(height: 14),
        Wrap(spacing: 10, runSpacing: 10, children: [
          FilledButton.icon(
            onPressed: s.syncing || !MusicSync.supported ? null : () => s.connect(ctl.text),
            icon: const Icon(Icons.sync),
            label: const Text('Sync'),
          ),
          if (s.syncing)
            OutlinedButton(onPressed: s.cancelSync, child: const Text('Cancel'))
          else
            OutlinedButton(
              onPressed: () {
                s.newKey();
                ctl.clear();
              },
              child: const Text('New key'),
            ),
        ]),
        const SizedBox(height: 12),
        Row(children: [
          if (s.syncing) ...[
            const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: 10),
          ],
          Expanded(child: Text(s.status, style: const TextStyle(fontSize: 12))),
        ]),
        const SizedBox(height: 4),
        Text(
          'Press Sync on both devices with the same key at about the same time. Each device sends '
          'the songs the other one is missing, and songs deleted on one device are deleted on the '
          'other. Play counts and listening time are shared too.',
          style: TextStyle(fontSize: 12, color: c.pal.muted),
        ),
        const Divider(height: 32),
        const Text('Your songs', style: TextStyle(fontWeight: FontWeight.w600)),
        const SizedBox(height: 4),
        SelectableText(s.folder, style: const TextStyle(fontSize: 12)),
        const SizedBox(height: 8),
        Wrap(spacing: 10, runSpacing: 10, children: [
          OutlinedButton.icon(
            onPressed: MusicSync.supported ? s.openMusicFolder : null,
            icon: const Icon(Icons.folder_open, size: 18),
            label: const Text('Open folder'),
          ),
          OutlinedButton.icon(
            onPressed: MusicSync.supported ? s.openRemovedFolder : null,
            icon: const Icon(Icons.inventory_2_outlined, size: 18),
            label: const Text('Open removed songs'),
          ),
          OutlinedButton.icon(
            onPressed: s.syncing ? null : s.rescanAll,
            icon: const Icon(Icons.refresh, size: 18),
            label: const Text('Scan for new songs'),
          ),
          OutlinedButton.icon(
            onPressed: s.syncing ? null : () => _confirmReset(c),
            icon: const Icon(Icons.restart_alt, size: 18),
            label: const Text('Reset sync data'),
          ),
        ]),
        const SizedBox(height: 8),
        Builder(builder: (_) {
          final p = s.pendingChanges;
          return Text(
            p.total == 0
                ? 'No deletions, removals or renames are waiting for the next sync.'
                : 'Waiting for the next sync: ${p.deletes} deleted, ${p.removes} removed, ${p.renames} renamed.',
            style: TextStyle(fontSize: 12, color: c.pal.muted),
          );
        }),
        const SizedBox(height: 8),
        Text(
          'Songs you import or drop into this folder, and songs received from the other device, all '
          'appear in your library.',
          style: TextStyle(fontSize: 12, color: c.pal.muted),
        ),
        const SizedBox(height: 14),
        Text(
          'The sync server address is built into the sync backend.',
          style: TextStyle(fontSize: 11, color: c.pal.muted),
        ),
      ]),
    );
  }
}
