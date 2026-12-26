// The API key on the screen and the conversation (docs/first-boot-key.ko.md
// 4절): neither the key nor the commands for it are ever sent to who answers,
// and a new conversation on a change of the answering side (switch_test.dart)
// goes on working around them.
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

const first = 'k7mq-3xwd-9rta-hn5e', second = 'zhn3-fbfv-8kgt-sjj9';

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

  Finder shown(String text) => find.textContaining(text, findRichText: true);

  testWidgets('the key is on the screen and never in the conversation', (t) async {
    final api = FakeApi();
    await t.pumpWidget(LlmOsApp(api: api));
    await t.pump();

    // The first boot: the key before anything else, until Enter.
    await key(t, 'a:$first disk');
    expect(shown(first), findsOneWidget);
    await key(t, 'c:x'); // goes nowhere
    await key(t, 'k:Enter');
    expect(shown(first), findsNothing);

    await key(t, 'k:Enter'); // the first screen: start
    await say(t, 'one');
    expect(api.sent, [
      ['one']
    ]);

    // Asked for in the middle of a conversation, which then goes on.
    await say(t, '/key');
    await key(t, 'a:$first disk');
    expect(shown(first), findsOneWidget);
    await key(t, 'k:Enter');
    expect(api.sent.length, 1);
    await say(t, 'two');
    expect(api.sent.last, ['one', 'ok', 'two']);

    // A new one: asked first, and the same.
    await say(t, '/key new');
    await key(t, 'k:Enter');
    await key(t, 'a:$second memory');
    expect(shown(second), findsOneWidget);
    expect(shown(first), findsNothing);
    await key(t, 'k:Enter');
    expect(api.sent.length, 2);
    await say(t, 'three');
    expect(api.sent.last, ['one', 'ok', 'two', 'ok', 'three']);

    for (final text in api.sent.expand((m) => m)) {
      for (final secret in [first, second, '/key', ...first.split('-'), ...second.split('-')]) {
        expect(text.contains(secret), isFalse);
      }
    }
    await t.pump(const Duration(seconds: 7)); // the wait for an answer is over
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('the answering side changes while the key is on the screen', (t) async {
    final api = FakeApi();
    await t.pumpWidget(LlmOsApp(api: api));
    await t.pump();
    await key(t, 'k:Enter');
    await say(t, 'secret');

    await say(t, '/key');
    await key(t, 'a:$first disk');
    api.now = Status(backend: 'gateway', state: 'ready', upstream: 'http://a/v1');
    await t.pump(const Duration(seconds: 2)); // the poll sees it
    await t.pump();
    expect(shown(first), findsOneWidget); // the key stays until Enter
    await key(t, 'k:Enter');
    expect(shown('secret'), findsNothing);
    await say(t, 'hello');
    expect(api.sent.last, ['hello']);

    // And between /key and the next question, before a poll.
    await say(t, '/key');
    await key(t, 'a:$first disk');
    await key(t, 'k:Enter');
    api.now = Status(backend: 'gateway', state: 'ready', upstream: 'http://b/v1');
    await say(t, 'new');
    expect(api.sent.last, ['new']);
    await t.pumpWidget(const SizedBox());
  });
}
