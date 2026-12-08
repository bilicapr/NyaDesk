# NyaDesk Android

Official Android client and host for **NyaDesk** — low-latency P2P remote desktop built on QUIC TLS 1.3 (SPKI-pinned), IPv6-first UDP hole punching, Cloudflare Worker signaling, and end-to-end encrypted WebSocket Relay fallback.

Supports **dual-role operation** in a single app:
- **Controller (Viewer)**: Hardware H.264/HEVC decoding via `MediaCodec` -> `SurfaceView`, Direct Touch & Trackpad modes, pinch-to-zoom/pan, external mouse & keyboard (USB HID Usage Page `0x07`), soft-keyboard UTF-8 `key_text`, shortcut bar, and live RTT/FPS HUD.
- **Host (Being Controlled)**: Zero-copy `MediaProjection` -> `MediaCodec` H.264/HEVC screen capture inside an Android 14+ compliant `HostForegroundService`, adaptive bitrate control driven by `session.net_feedback`, and remote touch/scroll/key injection via `NyaDeskAccessibilityService`.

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
