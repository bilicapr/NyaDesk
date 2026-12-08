# NyaDesk Android

Official Android client and host for **NyaDesk** — low-latency P2P remote desktop built on QUIC TLS 1.3 (SPKI-pinned), IPv6-first UDP hole punching, Cloudflare Worker signaling, and end-to-end encrypted WebSocket Relay fallback.

Supports **dual-role operation** in a single app:
- **Controller (Viewer)**: Hardware H.264/HEVC decoding via `MediaCodec` -> `SurfaceView`, Direct Touch & Trackpad modes, pinch-to-zoom/pan, external mouse & keyboard (USB HID Usage Page `0x07`), soft-keyboard UTF-8 `key_text`, shortcut bar, and live RTT/FPS HUD.
- **Host (Being Controlled)**: Zero-copy `MediaProjection` -> `MediaCodec` H.264/HEVC screen capture inside an Android 14+ compliant `HostForegroundService`, adaptive bitrate control driven by `session.net_feedback`, and remote touch/scroll/key injection via `NyaDeskAccessibilityService`.

## Language and favorite devices

Open **Me → Settings → App language** to choose 简体中文, 繁體中文, English or 日本語, or keep the system default. The language changes immediately. On Android 13 and later, the app and system per-app language selectors share the same preference. Device IDs, pairing codes and diagnostics from the networking engine are not translated.

Use **Assist** to connect, **Devices** to browse saved device IDs, or **Share** to manage local sharing and its permissions. Under **Assist → Favorites → Add**, save a device ID with an optional display name. Saved devices do not appear in recent connections until used. Session passwords are not stored in favorites.

Tap the star beside a recent device ID to keep it at the top of the list. Clearing recent devices keeps favorites; removing a device explicitly removes its favorite as well. Temporary pairing codes cannot be favorited.

## Remote controls and live settings

In a connected session, tap the status pill, then the actions button to open the control panel. It docks on the right in landscape and at the bottom in portrait. Quality chips send only the selected parameter. The optional key tray includes common keys, combinations, F1–F12 and navigation keys; it is unavailable in view-only mode.

Settings do not have a Save step. Switches and choices are applied immediately; network text and bitrate changes are briefly debounced. Rejected engine writes restore the affected setting and show an error. `LOGO.png` in the repository root is the source for the launcher icon and the logo on the Me page.

## Appearance and architecture

**Me → Settings → Appearance** defaults to the system setting. Light and Dark overrides apply immediately and survive restart. Screen sharing permissions are requested when sharing starts rather than on first launch.

- `ui/screens` renders state and emits user actions; `ui/navigation` binds actions to the ViewModel and owns session navigation and global effects.
- `domain/devices` holds ID validation and favorite/history policies; `data/devices` persists them using the existing storage format. `domain/appearance` resolves theme preferences independently of Android.
- `core` defines transport and session contracts. `net`, `host` and `controller` implement them; the Compose UI does not implement the signaling backend.

## Protocol Compatibility

Implements **NyaDesk Protocol v0.2** (`NyaDesk/proto/protocol.md`), reusing the Go `nyadesk-net` networking stack (`NyaDesk/net/mobile`) compiled as a shared native library (`libnyadesk_net.so`) bridged through JNI.

## Project Structure

```text
NyaDesk_Android/
├── app/src/main/
│   ├── AndroidManifest.xml
│   ├── cpp/                        # Thin JNI wrapper for libnyadesk_net.so
│   ├── jniLibs/                    # Cross-compiled Go native libraries (generated)
│   ├── res/                        # Strings, themes, icons, accessibility config
│   └── java/com/nyadesk/android/
│       ├── NyaDeskApplication.kt   # Application entry & AppContainer bootstrap
│       ├── core/                   # Shared protocol models, 30B VideoFrame, InputEvent, HidKeyMap, NetTransport, AppContainer
│       ├── net/                    # Go JNI NetTransport implementation & AndroidNetworkMonitor
│       ├── controller/             # MediaCodec VideoDecoder, RemoteSurfaceView, Touch/Keyboard input, ControllerSessionManager
│       ├── host/                   # HostForegroundService, ScreenCaptureEncoder, ABR, AccessibilityService, HostSessionManager
│       └── ui/                     # Jetpack Compose Material 3 screens, theme, ViewModel, MainActivity
└── scripts/                        # Native Go cross-compilation scripts
```

## Build Prerequisites

- **JDK 17 or JDK 21** (recommended: JDK 21; AGP 8.7.x is not yet compatible with JDK 25)
- **Android SDK** (`compileSdk 35`, `build-tools 35.0.0`)
- **Android NDK** (`28.2.13676358`) & **CMake** (`3.22.1`)
- **Go 1.24+** (for building `libnyadesk_net.so` from `../NyaDesk/net/mobile`)

## Building & Testing

1. Build the Go native library (optional for pure-JVM unit tests, required for APK packaging):
   ```powershell
   .\scripts\build-go-net.ps1
   ```
2. Run JVM unit tests:
   ```powershell
   .\gradlew.bat testDebugUnitTest
   ```
3. Assemble Debug APK:
   ```powershell
   .\gradlew.bat assembleDebug
   ```

## APK versioning

Download versioned APKs and their SHA-256 checksums from [GitHub Releases](https://github.com/bilicapr/NyaDesk_Android/releases). Debug-signed builds are marked as pre-releases.

For each completed product change, increment both `versionName` and `versionCode` in `app/build.gradle.kts`. Run `.\scripts\package-debug.ps1` to run tests, rebuild, and produce a versioned APK and SHA-256 file under `dist/`. Verify the package manifest, commit and push the source, then tag the exact source commit as `v<versionName>` and publish the APK and checksum on GitHub Releases (see `AGENTS.md`). Build outputs are intentionally not committed to Git history.
