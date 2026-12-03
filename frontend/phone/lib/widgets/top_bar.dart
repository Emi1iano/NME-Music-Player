import 'package:flutter/material.dart';

import '../screens/settings_screen.dart';
import '../screens/stats_screen.dart';
import '../services/backend.dart';
import '../services/library.dart';
import '../theme.dart';
import 'common.dart';
import 'sync_sheet.dart';

/// The buttons along the top of every tab: Settings and Listening stats on
/// the left; Import, Sync and Sort on the right.
class AppTopBar extends StatelessWidget {
  const AppTopBar({super.key});

  @override
  Widget build(BuildContext context) {
    final library = Library.instance;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_rounded),
            onPressed: () => Navigator.of(
              context,
            ).push(MaterialPageRoute(builder: (_) => const SettingsScreen())),
          ),
          IconButton(
            tooltip: 'Listening stats',
            icon: const Icon(Icons.bar_chart_rounded),
            onPressed: () => Navigator.of(context)
                .push(MaterialPageRoute(builder: (_) => const StatsScreen())),
          ),
          const Spacer(),
          IconButton(
            tooltip: 'Import songs',
            icon: const Icon(Icons.add_rounded),
            onPressed: () => importSongs(context),
          ),
          // Sync with another device (the library rescans by itself: at
          // startup, when you come back to the app, and after imports).
          ListenableBuilder(
            listenable: Backend.instance,
            builder: (context, _) {
              final backend = Backend.instance;
              final busy = backend.isSyncing;
              // The badge counts changes the next sync will send.
              final pending = backend.pendingChanges;
              return IconButton(
                tooltip: busy
                    ? 'Syncing…'
                    : pending > 0
                    ? 'Sync ($pending waiting)'
                    : 'Sync',
                icon: Badge(
                  isLabelVisible: pending > 0 && !busy,
                  label: Text(pending > 99 ? '99+' : '$pending'),
                  backgroundColor: AppColors.accent,
                  textColor: AppColors.onAccent,
                  child: _SyncIcon(spinning: busy),
                ),
                onPressed: () => showSyncSheet(context),
              );
            },
          ),
          // Sort order of the Songs tab (rebuilds when it changes).
          ListenableBuilder(
            listenable: library,
            builder: (context, _) => PopupMenuButton<SortMode>(
              tooltip: 'Sort',
              icon: const Icon(Icons.swap_vert_rounded),
              initialValue: library.sortMode,
              onSelected: library.setSortMode,
              itemBuilder: (_) => [
                for (final mode in SortMode.values)
                  CheckedPopupMenuItem(
                    value: mode,
                    checked: mode == library.sortMode,
                    child: Text(mode.label),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The sync arrows; they turn while a sync is running.
class _SyncIcon extends StatefulWidget {
  final bool spinning;
  const _SyncIcon({required this.spinning});

  @override
  State<_SyncIcon> createState() => _SyncIconState();
}

class _SyncIconState extends State<_SyncIcon>
    with SingleTickerProviderStateMixin {
  late final _turn = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  );

  @override
  void initState() {
    super.initState();
    if (widget.spinning) _turn.repeat();
  }

  @override
  void didUpdateWidget(_SyncIcon old) {
    super.didUpdateWidget(old);
    if (widget.spinning && !_turn.isAnimating) {
      _turn.repeat();
    } else if (!widget.spinning && _turn.isAnimating) {
      // Finish the current turn so the arrows don't stop at an odd angle.
      _turn.forward().then((_) => _turn.reset());
    }
  }

  @override
  void dispose() {
    _turn.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RotationTransition(
      turns: Tween(begin: 0.0, end: -1.0).animate(_turn),
      child: Icon(
        Icons.sync_rounded,
        color: widget.spinning ? AppColors.accent : null,
      ),
    );
  }
}
