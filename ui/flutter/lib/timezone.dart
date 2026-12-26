// The machine's time zone table as the screen gets it from
// GET /v1/llmos/setup (`timezones`, OpenAPI `TimeZone`), and the same five
// daylight saving rules as LlmOs.TimeZone (docs/timezone.ko.md 5절), so the
// screen computes local time itself. Only for showing it: the clock is UTC.

class Zone {
  Zone({required this.id, required this.offsetMinutes, required this.dst, required this.names});

  final String id;
  final int offsetMinutes;
  final String dst;
  final Map<String, List<String>> names;

  static Zone? fromJson(Object? j) {
    if (j is! Map || j['id'] is! String || j['offset_minutes'] is! int || j['names'] is! Map) return null;
    return Zone(
      id: j['id'] as String,
      offsetMinutes: j['offset_minutes'] as int,
      dst: '${j['dst'] ?? 'none'}',
      names: {
        for (final e in (j['names'] as Map).entries)
          if (e.value is List) '${e.key}': [for (final n in e.value as List) '$n'],
      },
    );
  }

  /// Names to show in [lang] (English when the table has none).
  String namesIn(String lang) => (names[lang] ?? names['en'] ?? const []).take(3).join(', ');

  /// Offset from UTC in minutes at [utc], daylight saving included.
  int offsetAt(DateTime utc) => _dst(utc) ? offsetMinutes + 60 : offsetMinutes;

  bool _dst(DateTime utc) {
    final t = utc.toUtc();
    final y = t.add(Duration(minutes: offsetMinutes)).year;
    switch (dst) {
      case 'eu':
        return !t.isBefore(_at(_lastSunday(y, 3), 60, 0)) && t.isBefore(_at(_lastSunday(y, 10), 60, 0));
      case 'us':
        return !t.isBefore(_at(_nthSunday(y, 3, 2), 120, offsetMinutes)) &&
            t.isBefore(_at(_nthSunday(y, 11, 1), 60, offsetMinutes));
      case 'au':
        return !t.isBefore(_at(_nthSunday(y, 10, 1), 120, offsetMinutes)) ||
            t.isBefore(_at(_nthSunday(y, 4, 1), 120, offsetMinutes));
      case 'nz':
        return !t.isBefore(_at(_lastSunday(y, 9), 120, offsetMinutes)) ||
            t.isBefore(_at(_nthSunday(y, 4, 1), 120, offsetMinutes));
      default:
        return false;
    }
  }

  // [minutes] past midnight of [day] on a clock [std] minutes ahead of UTC.
  static DateTime _at(DateTime day, int minutes, int std) =>
      DateTime.utc(day.year, day.month, day.day).add(Duration(minutes: minutes - std));

  static DateTime _nthSunday(int y, int m, int n) {
    final first = DateTime.utc(y, m, 1);
    return first.add(Duration(days: (7 - first.weekday) % 7 + 7 * (n - 1)));
  }

  static DateTime _lastSunday(int y, int m) {
    final last = DateTime.utc(y, m + 1, 1).subtract(const Duration(days: 1));
    return last.subtract(Duration(days: last.weekday % 7));
  }
}

/// `UTC+09:00`.
String formatOffset(int mins) {
  final a = mins.abs();
  String p(int n) => n.toString().padLeft(2, '0');
  return 'UTC${mins < 0 ? '-' : '+'}${p(a ~/ 60)}:${p(a % 60)}';
}

/// `18:30`: local time in [z] at [utc].
String localClock(Zone z, DateTime utc) {
  final l = utc.toUtc().add(Duration(minutes: z.offsetAt(utc)));
  String p(int n) => n.toString().padLeft(2, '0');
  return '${p(l.hour)}:${p(l.minute)}';
}

String _norm(String s) => s.toLowerCase().replaceAll(RegExp(r'[\s_]+'), '');

/// Zones matching what was typed, as LlmOs.TimeZone.find/2: an offset
/// (`+9`, `UTC+5:45`), else names, ids or the id's last part containing it.
/// Everything when [query] is empty.
List<Zone> findZones(List<Zone> zones, String query, DateTime utc) {
  final q = _norm(query);
  if (q.isEmpty) return zones;
  final m = RegExp(r'^(?:utc|gmt)?([+-])(\d{1,2})(?::?(\d{2}))?$').firstMatch(q);
  if (m != null) {
    final mins = int.parse(m[2]!) * 60 + int.parse(m[3] ?? '0');
    final want = m[1] == '-' ? -mins : mins;
    return [for (final z in zones) if (z.offsetAt(utc) == want) z];
  }
  List<String> keys(Zone z) =>
      [z.id, z.id.split('/').last, for (final l in z.names.values) ...l].map(_norm).toList();
  final exact = [for (final z in zones) if (keys(z).contains(q)) z];
  if (exact.isNotEmpty) return exact;
  return [for (final z in zones) if (keys(z).any((k) => k.contains(q))) z];
}
