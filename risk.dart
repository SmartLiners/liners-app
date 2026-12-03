import 'package:flutter/material.dart';

/// רמות הסיכון: ירוק / כתום / אדום (ואפור כשאין נתונים).
enum Level {
  unknown('אין נתונים', Color(0xFF9E9E9E), Icons.help_outline),
  ok('תקין', Color(0xFF2E7D32), Icons.check_circle),
  warning('אזהרה', Color(0xFFEF6C00), Icons.warning_amber_rounded),
  high('סיכון גבוה', Color(0xFFC62828), Icons.error);

  const Level(this.label, this.color, this.icon);
  final String label;
  final Color color;
  final IconData icon;

  bool isAtLeast(Level other) => index >= other.index;
}

/// תוצאת בדיקה של מדד אחד.
class Finding {
  const Finding(this.param, this.level, this.detail);
  final String param; // לחץ / טמפרטורה / לחות / זמן לבישה / חיבור
  final Level level;
  final String detail;
}

String two(int n) => n.toString().padLeft(2, '0');

String fmtDuration(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes % 60;
  final s = d.inSeconds % 60;
  return h > 0 ? '${two(h)}:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
}

String fmtTime(DateTime t) => '${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
