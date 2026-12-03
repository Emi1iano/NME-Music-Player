# Our copy of just_audio_background 0.0.1-beta.17

This is the just_audio_background package from pub.dev (MIT license, see
LICENSE), copied here so we can change one thing. pubspec.yaml points to it
under `dependency_overrides`.

What we changed (search the code for "NME Music change"):

- Android notification / lock screen controls are previous / play-pause /
  next like Spotify, always all three, with no stop button. The original
  shows a big stop button and hides previous/next at the ends of the queue.
- Previous on the first song starts it over (Android), since the button is
  always there now.

iPhone and other platforms behave exactly like the original.
