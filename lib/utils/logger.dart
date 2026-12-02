import 'dart:developer' as dev;
import 'package:flutter/foundation.dart';

/// Debug-only logging. In release builds this is a no-op — error paths
/// keep their calls, but nothing pollutes logcat.
void rlog(String message, {String tag = 'MusicApp'}) {
  if (kReleaseMode) return;
  final now = DateTime.now();
  final ts = '${now.hour.toString().padLeft(2,'0')}:${now.minute.toString().padLeft(2,'0')}:${now.second.toString().padLeft(2,'0')}.${now.millisecond.toString().padLeft(3,'0')}';
  dev.log('[$ts] $message', name: tag);
}
