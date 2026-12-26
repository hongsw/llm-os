// The language of the first boot (docs/language.ko.md): asked before anything
// but the API key, kept by the conversation, and Hangul on with Korean.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:llmos_ui/api.dart';
import 'package:llmos_ui/main.dart';
import 'package:llmos_ui/timezone.dart';

class FakeApi extends Api {
  FakeApi(this.answer) : super('http://unused');
  (bool, String?)? answer;
  final List<String> saved = [];
  final List<String> sent = [];
  String? fails;
  String says = 'en';

  @override
  Future<Status> status() async => Status(backend: 'builtin', state: 'ready', model: 'm');
  @override
  Future<List<AppInfo>> apps() async => const [];
  @override
  Future<(bool, String?)?> language() async => answer;
  @override
  Future<String?> setLanguage(String lang) async {
    saved.add(lang);
    return fails;
  }

  @override
  Future<(String?, List<Zone>)?> timeZones() async => (
        null,
        [
          Zone(id: 'Asia/Seoul', offsetMinutes: 540, dst: 'none', names: {'en': ['Korea', 'Seoul'], 'ko': ['한국', '서울']}),
          Zone(id: 'UTC', offsetMinutes: 0, dst: 'none', names: {'en': ['UTC']}),
        ]
      );
  @override
  Future<String?> setTimeZone(String id) async => null;
  @override
  Future<String?> chooseBackend(String backend) async => null;
  @override
  void cancel() {}
  @override
  Stream<Delta> chat(List<Map<String, String>> messages) {
    sent.add(messages.last['content']!);
    return Stream.fromIterable([Delta(lang: says), Delta(text: '.'), Delta(done: true)]);
  }
}

void main() {
  Future<void> key(WidgetTester t, String m) async {
    await t.binding.defaultBinaryMessenger
        .handlePlatformMessage('llmos/key', const StringCodec().encodeMessage(m), (_) {});
    await t.pump();
    await t.pump();
  }

  Future<void> type(WidgetTester t, String text) async {
    for (final c in text.split('')) {
      await key(t, 'c:$c');
    }
  }

  Future<FakeApi> start(WidgetTester t, (bool, String?)? answer) async {
    // The guest's screen; anything that does not fit fails the test.
    t.view.physicalSize = const Size(800, 600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final api = FakeApi(answer);
    await t.pumpWidget(LlmOsApp(api: api));
    await t.pump();
    return api;
  }

  Future<void> end(WidgetTester t) async => t.pumpWidget(const SizedBox());
  Finder shown(String text) => find.textContaining(text, findRichText: true);

  testWidgets('Korean: every screen after it, with Hangul on', (t) async {
    final api = await start(t, (true, null));
    expect(find.text('한국어'), findsOneWidget);
    expect(find.text('English'), findsOneWidget);
    await key(t, 'k:Escape'); // no way around it
    await type(t, '3xT');
    expect(find.text('English'), findsOneWidget);
    await key(t, 'k:Enter');
    expect(api.saved, ['ko']);
    expect(shown('누가 답할까요?'), findsOneWidget);
    expect(shown('Who should answer?'), findsNothing);

    await key(t, 'k:Enter');
    expect(shown('어디에 계세요?'), findsOneWidget);
    await type(t, 'tjdnf');
    expect(shown('서울'), findsWidgets);
    expect(shown('Asia/Seoul'), findsOneWidget);
    await key(t, 'k:Enter');
    await type(t, 'dkssud');
    await key(t, 'k:Enter');
    expect(api.sent, ['안녕']);
    await end(t);
  });

  testWidgets('English with the arrows, and by number', (t) async {
    var api = await start(t, (true, null));
    await key(t, 'k:Down');
    await key(t, 'k:Enter');
    expect(api.saved, ['en']);
    expect(shown('Who should answer?'), findsOneWidget);
    expect(shown('누가 답할까요?'), findsNothing);
    await key(t, 'k:Enter');
    await type(t, 'seoul');
    expect(shown('Asia/Seoul'), findsOneWidget);
    await end(t);

    api = await start(t, (true, null));
    await key(t, 'c:2');
    expect(api.saved, ['en']);
    await end(t);
  });

  testWidgets('a saved language is not asked for; Korean has Hangul on', (t) async {
    final api = await start(t, (true, 'ko'));
    expect(shown('누가 답할까요?'), findsOneWidget);
    await key(t, 'k:Enter');
    await type(t, 'tjdnf');
    expect(shown('서울'), findsWidgets);
    expect(api.saved, isEmpty);
    await end(t);
  });

  testWidgets('L asks again; the conversation changes the screen, not the choice', (t) async {
    final api = await start(t, (true, 'ko'));
    await key(t, 'k:Enter');
    await key(t, 'k:Escape'); // UTC
    await key(t, 'k:HanEng');
    await type(t, 'hello there');
    await key(t, 'k:Enter');
    await t.pump(const Duration(milliseconds: 50));
    await key(t, 'k:Escape');
    expect(shown('Who should answer?'), findsOneWidget);
    expect(api.saved, isEmpty);

    await key(t, 'c:l');
    expect(find.text('한국어'), findsOneWidget);
    await key(t, 'k:Escape');
    expect(shown('Who should answer?'), findsOneWidget);
    await key(t, 'c:L');
    await key(t, 'k:Enter'); // on the chosen one
    expect(api.saved, ['ko']);
    expect(shown('누가 답할까요?'), findsOneWidget);
    await end(t);
  });

  testWidgets('the key first, in both languages; then the language', (t) async {
    final api = await start(t, (true, null));
    for (final card in ['a:k7mq-3xwd-9rta-hn5e memory', 'a:']) {
      await key(t, card);
      expect(find.text('English'), findsNothing);
      expect(shown(card == 'a:' ? 'This machine has no API key' : 'API key of this machine'), findsOneWidget);
      expect(shown(card == 'a:' ? '이 기계에는 API 키가 없습니다' : '이 기계의 API 키'), findsOneWidget);
      await key(t, 'k:Enter');
      expect(find.text('English'), findsOneWidget);
    }
    expect(api.saved, isEmpty);
    await key(t, 'c:2');
    await key(t, 'a:k7mq-3xwd-9rta-hn5e disk');
    expect(shown('이 기계의 API 키'), findsNothing);
    await end(t);
  });

  testWidgets('nothing is asked before the machine answers, nor by one that does not ask', (t) async {
    final api = await start(t, null);
    expect(shown('Who should answer?'), findsNothing);
    await key(t, 'k:Enter');
    expect(api.saved, isEmpty);
    api.answer = (false, null);
    await t.pump(const Duration(seconds: 2));
    await t.pump();
    expect(shown('Who should answer?'), findsOneWidget);
    await end(t);
  });

  testWidgets('a language that was not saved holds, and the screen says so', (t) async {
    final api = await start(t, (true, null));
    api.fails = 'HTTP 503';
    await key(t, 'c:1');
    await t.pump();
    expect(shown('언어를 저장하지 못했습니다: HTTP 503'), findsOneWidget);
    expect(shown('누가 답할까요?'), findsOneWidget);
    await end(t);
  });
}
