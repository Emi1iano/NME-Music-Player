import 'package:flutter/material.dart';

import '../models/track.dart';
import '../screens/now_playing_screen.dart';
import '../services/library.dart';
import '../services/player.dart';
import '../theme.dart';
import 'artwork.dart';
import 'glass.dart';

/// The mini player floating at the bottom of a page that has no tab bar
/// (album, artist and playlist pages), so Now Playing is one tap away there
/// too. Use as the Scaffold's bottomNavigationBar, with extendBody: true.
class FloatingMiniPlayer extends StatelessWidget {
  const FloatingMiniPlayer({super.key});

  @override
  Widget build(BuildContext context) => const SafeArea(
    top: false,
    minimum: EdgeInsets.fromLTRB(12, 0, 12, 2),
    child: MiniPlayer(),
  );
}

/// Small bar above the tabs: tap it to open Now Playing.
class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context) {
    final player = Player.instance;
    // Rebuilds whenever the song changes.
    return StreamBuilder<Track?>(
      stream: player.currentTrackStream,
      initialData: player.currentTrack,
      builder: (context, snapshot) {
        final track = snapshot.data;
        // Nothing loaded yet -> take up no space at all.
        if (track == null) return const SizedBox.shrink();
        // A floating rounded frosted card above the tab bar.
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: GlassPill(radius: 22, child: _bar(context, player, track)),
        );
      },
    );
  }

  Widget _bar(BuildContext context, Player player, Track track) {
    return Material(
      color: Colors.transparent, // the glass shape behind provides the color
      child: InkWell(
        // The only way to open Now Playing (it slides up).
        onTap: () => openNowPlaying(context),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // Thin bar along the top: how far into the song we are.
            StreamBuilder<Duration>(
              stream: player.audio.positionStream,
              builder: (context, snap) {
                final total = player.audio.duration ?? Duration.zero;
                final pos = snap.data ?? Duration.zero;
                final value = total.inMilliseconds > 0
                    ? (pos.inMilliseconds / total.inMilliseconds).clamp(
                        0.0,
                        1.0,
                      )
                    : 0.0;
                return LinearProgressIndicator(
                  value: value,
                  minHeight: 2,
                  backgroundColor: Colors.transparent,
                  color: AppColors.accent,
                );
              },
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
              child: Row(
                children: [
                  Artwork(
                    imagePath: track.artworkPath,
                    size: 40,
                    radius: 4,
                    name: track.title,
                    playing:
                        true, // the mini player always shows the playing song
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        Text(
                          Library.instance.artistName(track.artistId),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: AppColors.textSecondary,
                            fontSize: 13,
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Play/pause icon follows whether audio is actually playing.
                  StreamBuilder<bool>(
                    stream: player.audio.playingStream,
                    initialData: player.audio.playing,
                    builder: (context, snap) => IconButton(
                      iconSize: 32,
                      onPressed: player.togglePlay,
                      icon: Icon(
                        snap.data!
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: player.next,
                    icon: const Icon(Icons.skip_next_rounded),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
