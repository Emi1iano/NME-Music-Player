import 'package:flutter/material.dart';

import '../models/track.dart';
import '../services/appearance.dart';
import '../services/library.dart';
import '../theme.dart';
import 'artwork.dart';
import 'common.dart';

/// How tall a song row is for each size in Settings → Appearance → Song rows.
double trackRowHeight(RowSize size) => switch (size) {
  RowSize.small => 60,
  RowSize.medium => 72,
  RowSize.large => 84,
};

/// One song row: cover, title, artist, length. Reused by the Songs tab,
/// artist pages, and anywhere else a list of songs is shown. Its height
/// follows Settings → Appearance → Song rows.
class TrackTile extends StatelessWidget {
  final Track track;
  final bool isCurrent; // highlights the title if this song is playing
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Widget? trailing; // replaces the song length, e.g. "3 plays"

  const TrackTile({
    super.key,
    required this.track,
    required this.onTap,
    this.isCurrent = false,
    this.onLongPress,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    final size = Appearance.instance.rowSize;
    return SizedBox(
      height: trackRowHeight(size),
      child: ListTile(
        onTap: onTap,
        onLongPress: onLongPress,
        dense: size == RowSize.small,
        visualDensity: size == RowSize.small
            ? VisualDensity.compact
            : VisualDensity.standard,
        minTileHeight: trackRowHeight(size),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
        leading: Artwork(
          imagePath: track.artworkPath,
          playing: isCurrent,
          size: switch (size) {
            RowSize.small => 40,
            RowSize.medium => 48,
            RowSize.large => 60,
          },
          name: track.title,
        ),
        title: Text(
          track.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontWeight: FontWeight.w600,
            fontSize: size == RowSize.large ? 17 : null,
            color: isCurrent ? AppColors.accent : AppColors.textPrimary,
          ),
        ),
        // Track only stores artistId, so look up the name to display.
        subtitle: Text(
          Library.instance.artistName(track.artistId),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: AppColors.textSecondary),
        ),
        trailing:
            trailing ??
            (track.durationSeconds > 0
                ? Text(
                    formatSeconds(track.durationSeconds),
                    style: TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 13,
                    ),
                  )
                : null),
      ),
    );
  }
}
