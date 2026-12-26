import 'package:flutter_test/flutter_test.dart';
import 'package:llmos_ui/timezone.dart';

Zone z(String id, int off, String dst, [List<String> en = const [], List<String> ko = const []]) =>
    Zone(id: id, offsetMinutes: off, dst: dst, names: {'en': en, 'ko': ko});

void main() {
  // The same switches as app/test/time_zone_test.exs.
  final cases = [
    (z('Europe/Berlin', 60, 'eu'), '2026-03-29T01:00:00Z', 60, 120),
    (z('Europe/Berlin', 60, 'eu'), '2026-10-25T01:00:00Z', 120, 60),
    (z('America/New_York', -300, 'us'), '2026-03-08T07:00:00Z', -300, -240),
    (z('America/New_York', -300, 'us'), '2026-11-01T06:00:00Z', -240, -300),
    (z('Australia/Sydney', 600, 'au'), '2026-04-04T16:00:00Z', 660, 600),
    (z('Australia/Sydney', 600, 'au'), '2026-10-03T16:00:00Z', 600, 660),
    (z('Pacific/Auckland', 720, 'nz'), '2026-04-04T14:00:00Z', 780, 720),
    (z('Pacific/Auckland', 720, 'nz'), '2026-09-26T14:00:00Z', 720, 780),
  ];

  test('daylight saving switches at the right second', () {
    for (final (zone, at, before, after) in cases) {
      final t = DateTime.parse(at);
      expect(zone.offsetAt(t.subtract(const Duration(seconds: 1))), before, reason: '${zone.id} before $at');
      expect(zone.offsetAt(t), after, reason: '${zone.id} at $at');
    }
  });

  test('local clock and offsets', () {
    final seoul = z('Asia/Seoul', 540, 'none', ['Korea', 'Seoul'], ['한국', '서울']);
    expect(localClock(seoul, DateTime.parse('2026-12-25T09:30:00Z')), '18:30');
    expect(formatOffset(540), 'UTC+09:00');
    expect(formatOffset(-300), 'UTC-05:00');
    expect(formatOffset(345), 'UTC+05:45');
    expect(seoul.namesIn('ko'), '한국, 서울');
    expect(seoul.namesIn('fr'), 'Korea, Seoul');
  });

  test('finding by name or offset', () {
    final all = [
      z('Asia/Seoul', 540, 'none', ['Korea', 'Seoul'], ['한국', '서울']),
      z('Asia/Tokyo', 540, 'none', ['Japan', 'Tokyo'], ['일본', '도쿄']),
      z('Europe/Berlin', 60, 'eu', ['Germany', 'Berlin'], ['독일', '베를린']),
    ];
    final t = DateTime.parse('2026-07-01T00:00:00Z');
    expect(findZones(all, '서울', t).map((e) => e.id), ['Asia/Seoul']);
    expect(findZones(all, 'berl', t).map((e) => e.id), ['Europe/Berlin']);
    expect(findZones(all, '+9', t).map((e) => e.id), ['Asia/Seoul', 'Asia/Tokyo']);
    expect(findZones(all, '+2', t).map((e) => e.id), ['Europe/Berlin']);
    expect(findZones(all, '', t).length, 3);
    expect(Zone.fromJson({'id': 'UTC', 'offset_minutes': 0, 'dst': 'none', 'names': {'en': ['UTC']}})!.id, 'UTC');
    expect(Zone.fromJson({'id': 1}), isNull);
  });
}
