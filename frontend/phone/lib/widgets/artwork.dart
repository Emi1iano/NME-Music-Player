import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../models/track.dart';
import '../services/appearance.dart';
import '../theme.dart';

/// Cover art from an image file on disk (the picture embedded in the song,
/// pulled out during the library scan). Without one, a plain music note.
/// Used everywhere a picture appears: song rows, album grid, Now Playing...
/// Pass a big [radius] (half the size) to make it a circle, like on Artists.
class Artwork extends StatelessWidget {
  final String? imagePath;
  final double size;
  final double radius;
  final String? name; // song / album / artist / playlist name (not shown)
  // This is the song playing now: without cover art, its music note is drawn
  // in the accent color instead of grey.
  final bool playing;

  const Artwork({
    super.key,
    required this.imagePath,
    required this.size,
    this.radius = 6,
    this.name,
    this.playing = false,
  });

  @override
  Widget build(BuildContext context) {
    final path = imagePath;
    final placeholder = _Placeholder(size: size, playing: playing);

    // ClipRRect rounds the corners of whatever is inside it (rounder in
    // Glass style; a circle stays a circle).
    return ClipRRect(
      borderRadius: BorderRadius.circular(rounded(radius)),
      child: path == null
          ? placeholder
          : Image.file(
              File(path),
              width: size,
              height: size,
              fit: BoxFit.cover,
              // Decode at display size so big covers don't eat memory.
              cacheWidth: (size * MediaQuery.devicePixelRatioOf(context))
                  .round(),
              gaplessPlayback: true, // keep the old image until the new one loads (no flicker)
              errorBuilder: (_, _, _) =>
                  placeholder, // file missing/corrupt -> placeholder
            ),
    );
  }
}

/// A playlist's picture: a 2x2 grid of its first four songs' covers (or
/// music notes). With fewer than four songs, the first cover (or a note).
class PlaylistCover extends StatelessWidget {
  final List<Track> tracks;
  final String name;
  final double size;
  final double radius;
  const PlaylistCover({
    super.key,
    required this.tracks,
    required this.name,
    required this.size,
    this.radius = 6,
  });

  @override
  Widget build(BuildContext context) {
    // Four different songs (a playlist can't hold one twice, but be safe).
    final four = {for (final t in tracks) t.id: t}.values.take(4).toList();
    // Fewer than four songs, or "Playlist cover grid" off: one cover.
    if (four.length < 4 || !Appearance.instance.playlistGrid) {
      final cover = tracks.where((t) => t.artworkPath != null).firstOrNull;
      return Artwork(
        imagePath: cover?.artworkPath,
        size: size,
        radius: radius,
        name: name,
      );
    }
    final half = size / 2;
    Widget cell(Track t) =>
        Artwork(imagePath: t.artworkPath, size: half, radius: 0, name: t.title);
    return ClipRRect(
      borderRadius: BorderRadius.circular(rounded(radius)),
      child: SizedBox(
        width: size,
        height: size,
        child: Column(
          children: [
            Row(children: [cell(four[0]), cell(four[1])]),
            Row(children: [cell(four[2]), cell(four[3])]),
          ],
        ),
      ),
    );
  }
}

/// Shown when there's no cover art: a plain music note on a grey tile (the
/// note in the accent color for the song playing now).
class _Placeholder extends StatelessWidget {
  final double size;
  final bool playing;
  const _Placeholder({required this.size, required this.playing});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      color: AppColors.surfaceHigh,
      child: Icon(
        Icons.music_note_rounded,
        size: size * 0.45,
        color: playing ? AppColors.accent : AppColors.textSecondary,
      ),
    );
  }
}

/// The main color of a song's look, for tinting Now Playing: the most
/// colorful part of its cover art (no art: the grey of the music-note tile).
/// Results are kept in memory, so each cover is only read once.
Future<Color> coverColor({
  required String? imagePath,
  required String name,
}) async {
  if (imagePath == null) {
    return AppColors.surfaceHigh;
  }
  final cached = _coverColors[imagePath];
  if (cached != null) return cached;
  Color result;
  try {
    // A tiny 24x24 copy of the image is plenty to find its main color.
    final bytes = await File(imagePath).readAsBytes();
    final codec = await ui.instantiateImageCodec(
      bytes,
      targetWidth: 24,
      targetHeight: 24,
    );
    final image = (await codec.getNextFrame()).image;
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    result = data == null ? AppColors.surfaceHigh : _vividAverage(data);
  } catch (_) {
    result = AppColors.surfaceHigh; // unreadable image
  }
  _coverColors[imagePath] = result;
  return result;
}

final _coverColors = <String, Color>{};

/// Average of the pixels, weighted toward colorful ones, so a blue cover with
/// a black border comes out blue rather than grey.
Color _vividAverage(ByteData rgba) {
  double r = 0, g = 0, b = 0, total = 0;
  for (var i = 0; i + 3 < rgba.lengthInBytes; i += 4) {
    final pr = rgba.getUint8(i),
        pg = rgba.getUint8(i + 1),
        pb = rgba.getUint8(i + 2);
    final hi = [pr, pg, pb].reduce((a, c) => a > c ? a : c);
    final lo = [pr, pg, pb].reduce((a, c) => a < c ? a : c);
    final weight =
        1 +
        (hi - lo); // chroma: grey pixels count a little, colorful ones a lot
    r += pr * weight;
    g += pg * weight;
    b += pb * weight;
    total += weight;
  }
  if (total == 0) return AppColors.surfaceHigh;
  return Color.fromARGB(
    255,
    (r / total).round(),
    (g / total).round(),
    (b / total).round(),
  );
}
