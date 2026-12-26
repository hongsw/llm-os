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

  group('a line that starts with a slash', () {
    // The chat, with Korean saved: Hangul is on.
    Future<FakeApi> chat(WidgetTester t) async {
      final api = await start(t, (true, 'ko'));
      api.says = 'ko';
      await key(t, 'k:Enter');
      await key(t, 'k:Escape'); // UTC
      return api;
    }

    void mode(String m) {
      expect(find.text('한'), m == '한' ? findsOneWidget : findsNothing);
      expect(find.text('A'), m == 'A' ? findsOneWidget : findsNothing);
    }

    Future<void> send(WidgetTester t) async {
      await key(t, 'k:Enter');
      await t.pump(const Duration(milliseconds: 50));
    }

    testWidgets('is a command in Latin letters; Hangul is back after it', (t) async {
      final api = await chat(t);
      mode('한');
      await type(t, '/');
      mode('A');
      await type(t, 'key');
      expect(shown('/key'), findsOneWidget);
      await send(t);
      mode('한');
      await key(t, 'a:k7mq-3xwd-9rta-hn5e disk');
      expect(shown('k7mq-3xwd-9rta-hn5e'), findsOneWidget);
      await key(t, 'k:Enter');

      await type(t, '/key new');
      await send(t);
      expect(shown('새 API 키를 만들까요?'), findsOneWidget);
      await key(t, 'k:Escape');
      expect(api.sent, isEmpty);

      await type(t, 'dkssud');
      await send(t);
      expect(api.sent, ['안녕']);
      await end(t);
    });

    testWidgets('gone again, by Backspace or Ctrl+U: Hangul', (t) async {
      final api = await chat(t);
      await type(t, '/k');
      await key(t, 'k:Backspace');
      mode('A');
      await key(t, 'k:Backspace');
      mode('한');
      await type(t, '/key');
      await key(t, 'k:Ctrl+u');
      mode('한');
      await type(t, 'dkssud');
      await send(t);
      expect(api.sent, ['안녕']);
      await end(t);
    });

    testWidgets('Shift+Space in it is for that line only', (t) async {
      final api = await chat(t);
      await type(t, '/');
      await key(t, 'k:HanEng');
      mode('한');
      await type(t, 'sms');
      expect(shown('/는'), findsOneWidget);
      await key(t, 'k:HanEng');
      mode('A');
      await type(t, 'x');
      await send(t);
      expect(api.sent, ['/는x']); // no command: a message, as before
      mode('한');
      await type(t, '/k'); // Latin again, whatever the line before did
      mode('A');
      await key(t, 'k:Ctrl+u');

      await key(t, 'k:HanEng'); // Latin by hand: so before, in and after
      mode('A');
      await type(t, '/');
      await key(t, 'k:HanEng');
      mode('한');
      await key(t, 'k:Backspace');
      mode('A');
      await type(t, 'ok');
      await send(t);
      expect(api.sent.last, 'ok');
      await end(t);
    });

    testWidgets('not one in the middle of a line, nor after a syllable being typed', (t) async {
      final api = await chat(t);
      await type(t, 'rmflrh/');
      mode('한');
      await type(t, 'Ehsms');
      expect(shown('그리고/또는'), findsOneWidget);
      await send(t);
      await type(t, 'rk/');
      mode('한');
      await type(t, 'sk');
      await send(t);
      expect(api.sent, ['그리고/또는', '가/나']);

      await type(t, ' /key'); // spaces before a command do not count
      mode('A');
      await send(t);
      await key(t, 'a:k7mq-3xwd-9rta-hn5e disk');
      await key(t, 'k:Enter');
      expect(api.sent.length, 2);
      await end(t);
    });

    testWidgets('left for the first screen: the time zone search has Hangul', (t) async {
      await chat(t);
      await type(t, '/ke');
      await key(t, 'k:Escape');
      await key(t, 'c:t');
      mode('한');
      await type(t, '/tjdnf');
      expect(shown('/서울'), findsOneWidget);
      mode('한');
      await key(t, 'k:Escape'); // back in the chat, on the line left there
      mode('A');
      await type(t, 'y');
      expect(shown('/key'), findsOneWidget);
      await end(t);
    });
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
