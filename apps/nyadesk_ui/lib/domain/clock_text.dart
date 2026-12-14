/// Zero-padded clock and calendar text shared by both shells.
///
/// Every caller used to hand-roll `padLeft`, which made the widths drift
/// between the device list, the recents label and the session timer.
library;

String _pad(int value, int width) => value.toString().padLeft(width, '0');

/// `HH:MM`, or `HH:MM:SS` when [seconds] is set.
String clockText(DateTime at, {bool seconds = false}) => seconds
    ? '${_pad(at.hour, 2)}:${_pad(at.minute, 2)}:${_pad(at.second, 2)}'
    : '${_pad(at.hour, 2)}:${_pad(at.minute, 2)}';

/// `HH:MM:SS` for a running duration; hours keep counting past 99.
String elapsedText(int seconds) =>
    '${_pad(seconds ~/ 3600, 2)}:${_pad(seconds ~/ 60 % 60, 2)}:${_pad(seconds % 60, 2)}';

/// `YYYYMMDD`, the day stamp the log file names sort by.
String dayStamp(DateTime at) =>
    '${_pad(at.year, 4)}${_pad(at.month, 2)}${_pad(at.day, 2)}';
