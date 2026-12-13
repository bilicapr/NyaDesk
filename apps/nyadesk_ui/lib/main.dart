import 'dart:io' show Platform;

import 'desktop/main.dart' as desktop;
import 'mobile/main.dart' as mobile;

/// One Flutter project, two shells.
///
/// `flutter build windows` / `linux` / `macos` start the desktop shell (a Rust
/// window around this engine), `flutter build apk` / `ios` start the phone
/// shell (the Kotlin/Swift host that owns the channel). Both share everything
/// under lib/ except the per-platform adapters.
void main() {
  if (Platform.isAndroid || Platform.isIOS) {
    mobile.main();
  } else {
    desktop.main();
  }
}
