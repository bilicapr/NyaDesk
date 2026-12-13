import 'package:nyadesk_ui/strings.dart';

/// Localize settings-specific copy not covered by the shared string catalog.
///
/// The settings screens themselves stay per platform: the desktop renders host
/// options in a tabbed panel, the phone in continuous cards. Only the copy
/// helper and the shared string catalog are common between them.
extension SettingsText on NyaStrings {
  String settingsText(String en, String hans, String hant, String ja) =>
      pick(en, hans, hant, ja);
}
