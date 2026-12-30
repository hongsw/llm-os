// The question before an app runs unconfined (docs/security-layers.ko.md 5).
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:llmos_ui/api.dart';
import 'package:llmos_ui/main.dart';
import 'package:llmos_ui/timezone.dart';

class FakeApi extends Api {
  FakeApi() : super('http://unused');
  final List<String> opened = [];

  @override
  Future<Status> status() async => Status(backend: 'builtin', state: 'ready', model: 'm');
  @override
  Future<List<AppInfo>> apps() async => [
        AppInfo(id: 'broken', name: 'Broken', state: 'failed', screen: true),
        AppInfo(id: 'paint', name: 'Trusted by llm-os', state: 'failed', screen: true, waits: true),
        AppInfo(id: 'clock', name: 'Clock', state: 'running', screen: true),
      ];
  @override
  Future<String?> openApp(String id) async {
    opened.add(id);
    return null;
  }

  @override
  Future<(String?, List<Zone>)?> timeZones() async => null;
  @override
  Future<(bool, String?)?> language() async => (false, 'en');
}

class Out implements Stdout {
  final List<String> lines = [];
  @override
  void writeln([Object? o = '']) => lines.add('$o');
  @override
  dynamic noSuchMethod(Invocation i) => null;
}

void main() {
  Future<void> key(WidgetTester t, String m) async {
    await t.binding.defaultBinaryMessenger
        .handlePlatformMessage('llmos/key', const StringCodec().encodeMessage(m), (_) {});
    await t.pump();
    await t.pump();
  }

  testWidgets('an app that waits is asked about, with its id; only Y allows it', (t) async {
    final api = FakeApi(), out = Out();
    await IOOverrides.runZoned(() async {
      await t.pumpWidget(LlmOsApp(api: api));
      await t.pump();
      await t.pump();
      expect(find.text('Broken'), findsNothing);
      expect(find.textContaining('needs your permission'), findsOneWidget);

      for (final back in ['k:Escape', 'k:Enter']) {
        await key(t, 'c:4');
        expect(find.text('paint'), findsOneWidget);
        expect(find.textContaining('everything on this machine'), findsOneWidget);
        await key(t, back);
        expect(find.textContaining('everything on this machine'), findsNothing);
      }
      expect(out.lines.where((l) => l.startsWith('llmos-req')), isEmpty);

      await key(t, 'c:4');
      await key(t, 'c:y');
      expect(out.lines, ['llmos-req:allow - paint']);
      expect(api.opened, isEmpty);

      await key(t, 'c:3');
      expect(api.opened, ['clock']);
    }, stdout: () => out);
    await t.pumpWidget(const SizedBox());
  });
}
