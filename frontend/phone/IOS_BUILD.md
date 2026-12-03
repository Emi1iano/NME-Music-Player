# Putting NME Music on an iPhone (Mac checklist)

Everything that can be done on Windows is already done on the `feat/ios`
branch: the app code works on iPhone, Emiliano's backend is already compiled
for iPhone (`ios/backend/*.a`), and the Xcode project links it in. On the Mac
you only install the tools, sign the app with your Apple ID and install it.
First time: about an hour, most of it downloads.

You need: a Mac (Apple silicon or Intel), your iPhone and its cable, your
Apple ID password.

## 1. Tools (skip what the Mac already has)

1. **Xcode** from the Mac App Store (big download). Open it once, accept the
   license, and let it install its extra components. In Xcode → Settings →
   Components, install the iOS platform if it asks.
2. **Flutter 3.47.x** (what the app is built with on Windows): download the
   macOS zip from flutter.dev (Apple silicon or Intel), unzip it into your home
   folder, then in Terminal:
   ```
   export PATH="$HOME/flutter/bin:$PATH"
   flutter --version
   ```
   (On a school Mac with no admin rights this works as is: it is all in your
   home folder. Add the `export` line to `~/.zshrc` to keep it.)
3. **CocoaPods** (installs the app's iPhone plugins). No admin rights needed:
   ```
   gem install --user-install cocoapods
   export PATH="$(ruby -e 'print Gem.user_dir')/bin:$PATH"
   pod --version
   ```
   If the Mac has Homebrew, `brew install cocoapods` also works.
4. Run `flutter doctor`. The Xcode and CocoaPods lines must be green; Android
   lines don't matter here.

## 2. Get the code

```
git clone https://github.com/Emi1iano/NME-Music-Player.git
cd NME-Music-Player
git checkout feat/ios
cd frontend/phone
flutter pub get
```

## 3. Sign with your Apple ID (once per Mac)

1. `open ios/Runner.xcworkspace` (the **.xcworkspace**, not .xcodeproj).
2. In Xcode: click **Runner** (top left) → target **Runner** → **Signing &
   Capabilities**.
3. **Team** → Add an Account → sign in with your Apple ID → pick
   "<your name> (Personal Team)".
4. If Xcode says the bundle identifier is not available, change
   `com.nmeteam.nmemusic` to something only you would use, e.g.
   `com.<yourname>.nmemusic`.
5. Close Xcode.

## 4. Install on the iPhone

1. Plug in the iPhone, unlock it, tap **Trust** on the phone.
2. iPhone: Settings → Privacy & Security → **Developer Mode** → on (it
   restarts). If you don't see the switch yet, do step 3 first; it appears
   after the first install attempt.
3. On the Mac:
   ```
   flutter devices          # your iPhone should be listed
   flutter run --release
   ```
   Use **--release**: a debug build can't be opened from the home screen
   once the cable is out.
4. First launch, if the iPhone says "Untrusted Developer": Settings → General
   → VPN & Device Management → your Apple ID → **Trust**.

With a free Apple ID the app stops opening after **7 days**; plug in and run
`flutter run --release` again (your songs and stats stay).

## 5. Check that it works

1. Add songs: Files app → On My iPhone → NME Music → testing2 → app → music
   (or Settings → Import songs in the app).
2. Play a song for 30+ seconds; lock the phone: music should keep playing.
3. Settings → Debug log should say `Backend: loaded the built-in backend`.
4. Sync with Emiliano's PC with the same sync key, as on Android.

## If something fails

| Error | Fix |
| --- | --- |
| `pod install` fails / "CocoaPods not installed" | Redo step 1.3; `pod --version` must work in the same Terminal |
| "No profiles for ..." / signing error | Step 3: pick your Personal Team; change the bundle identifier |
| Link error mentioning `libbackend.a` or undefined symbols | Send the error to Nedved; on any Mac you can rebuild the backend with `bash tool/build_backend_ios.sh` (needs Zig 0.17.0) |
| App opens, Debug log says it couldn't find `clientAPI` | In Xcode, Runner target → Build Settings → Strip Style must be "Non-Global Symbols" |
| Simulator on an Intel Mac won't link | Only Apple-silicon simulators are built; use a real iPhone |

## How it's put together (for the report)

- `tool/build_backend_ios.sh` compiles `backend/simple1/api.zig` with Zig into
  static libraries, one for iPhones (`aarch64-ios`) and one for the simulator.
  Zig 0.17.0's standard library has an iOS bug (`NullFile` has no `fd`), so the
  script compiles against a temporary patched copy of Zig's library; the
  backend's own code is unchanged.
- The Xcode project force-loads the right library (`OTHER_LDFLAGS`) and keeps
  its global symbols (`STRIP_STYLE = non-global`).
- `lib/services/backend.dart` finds `clientAPI` inside the app itself
  (`DynamicLibrary.process()`) on iPhone, instead of loading `libbackend.so`
  as on Android.
