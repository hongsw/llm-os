// The conversation on the screen belongs to who answered it: when the
// answering side changes, nothing said before goes to the new one.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:llmos_ui/api.dart';
import 'package:llmos_ui/main.dart';
import 'package:llmos_ui/timezone.dart';

class FakeApi extends Api {
  FakeApi() : super('http://unused');
  Status now = Status(backend: 'builtin', state: 'ready', model: 'm');
  final List<List<String>> sent = [];

  @override
  Future<Status> status() async => now;
  @override
  Future<List<AppInfo>> apps() async => const [];
  @override
  Future<(String?, List<Zone>)?> timeZones() async => null;
  @override
  Future<(bool, String?)?> language() async => (true, 'en');
  @override
  Future<String?> chooseBackend(String backend) async => null;
  @override
  void cancel() {}
  @override
  Stream<Delta> chat(List<Map<String, String>> messages) {
    sent.add([for (final m in messages) m['content']!]);
    return Stream.fromIterable([Delta(text: 'ok'), Delta(done: true)]);
  }
}

void main() {
  Future<void> key(WidgetTester t, String m) async {
    await t.binding.defaultBinaryMessenger
        .handlePlatformMessage('llmos/key', const StringCodec().encodeMessage(m), (_) {});
    await t.pump();
    await t.pump();
  }

  Future<void> say(WidgetTester t, String text) async {
    for (final c in text.split('')) {
      await key(t, 'c:$c');
    }
    await key(t, 'k:Enter');
    await t.pump(const Duration(milliseconds: 50));
  }

  testWidgets('a change of the answering side starts a new conversation', (t) async {
    final api = FakeApi();
    await t.pumpWidget(LlmOsApp(api: api));
    await t.pump();
    await key(t, 'k:Enter'); // the first screen: start
    await say(t, 'secret');
    await say(t, 'more');
    expect(api.sent.last, ['secret', 'ok', 'more']); // same side: it goes on

    // Changed elsewhere, and a question before the next poll sees it.
    api.now = Status(backend: 'gateway', state: 'ready', upstream: 'http://a/v1');
    await say(t, 'hello');
    expect(api.sent.last, ['hello']);
    await say(t, 'again');
    expect(api.sent.last, ['hello', 'ok', 'again']);

    // The API not answering for a moment is not a change; another address is.
    api.now = Status.offline('x');
    await t.pump(const Duration(seconds: 2));
    api.now = Status(backend: 'gateway', state: 'ready', upstream: 'http://a/v1');
    await t.pump(const Duration(seconds: 2));
    await say(t, 'still');
    expect(api.sent.last, ['hello', 'ok', 'again', 'ok', 'still']);
    api.now = Status(backend: 'gateway', state: 'ready', upstream: 'http://b/v1');
    await say(t, 'new');
    expect(api.sent.last, ['new']);
    await t.pumpWidget(const SizedBox()); // stops the poll timer
  });
}
