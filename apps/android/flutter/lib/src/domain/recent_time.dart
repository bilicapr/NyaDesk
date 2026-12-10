import '../strings.dart';

/// Compact localized label for a recent connection's last use time.
///
/// [now] is injectable so unit tests do not depend on the clock.
String formatLastUsed(NyaStrings t, int lastUsedMs, {DateTime? now}) {
  if (lastUsedMs <= 0) return '';
  final at = DateTime.fromMillisecondsSinceEpoch(lastUsedMs);
  final current = now ?? DateTime.now();
  final diff = current.difference(at);
  if (diff.isNegative || diff.inSeconds < 60) {
    return t.text('lastUsedJustNow');
  }
  if (diff.inMinutes < 60) {
    return t.text('lastUsedMinutesAgo', {'count': diff.inMinutes});
  }
  final today = DateTime(current.year, current.month, current.day);
  final day = DateTime(at.year, at.month, at.day);
  final days = today.difference(day).inDays;
  final time =
      '${at.hour.toString().padLeft(2, '0')}:'
      '${at.minute.toString().padLeft(2, '0')}';
  if (days <= 0) return t.text('lastUsedToday', {'time': time});
  if (days == 1) return t.text('lastUsedYesterday', {'time': time});
  if (days < 7) return t.text('lastUsedDaysAgo', {'count': days});
  final month = at.month.toString().padLeft(2, '0');
  final date = at.day.toString().padLeft(2, '0');
  return '${at.year}-$month-$date';
}
