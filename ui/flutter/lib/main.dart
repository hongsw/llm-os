// llm-os screen: a first screen (who answers) and a text chat, drawn by
// Flutter onto the framebuffer through native/flutter_fb. Keys arrive on the
// "llmos/key" channel, not through a text field: there is no input method
// and no window system, so the app owns the line editor (and Hangul).
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'api.dart';
import 'api_key.dart';
import 'hangul.dart';
import 'timezone.dart';

const _bg = Color(0xFF0B0F14);
const _panel = Color(0xFF131A22);
const _fg = Color(0xFFE6EDF3);
const _dim = Color(0xFF8B98A5);
const _accent = Color(0xFF4FC3F7);
const _user = Color(0xFF1F3A4D);
const _err = Color(0xFFFF8A80);

// Same keys as LlmOs.Lang.strings/0 where they overlap; the language starts
// as chosen (docs/language.ko.md) and follows the conversation
// (x-llmos-lang), see docs/UX.md.
const _strings = {
  'en': {
    'title': 'llm-os',
    'choose': 'Who should answer?',
    'builtin': 'Model on this machine',
    'gateway': 'External API (gateway)',
    'hint_home': '↑ ↓ to choose, Enter to start · T time zone · L 언어/Language',
    'lang_failed': 'Language not saved: %s',
    'tz_title': 'Where are you?',
    'tz_sub': 'Type a country or a city (Seoul, Germany, New York) or an offset (+9)',
    'tz_hint': 'Type to search · ↑ ↓ choose · Enter set · Esc skip (UTC) · Shift+Space 한/A',
    'tz_none': 'Not in this machine\'s list: try a nearby city or an offset like +9',
    'tz_failed': 'Time zone not saved: %s',
    'apps': 'Apps',
    'hint_chat': 'Enter send · Esc stop / back · Shift+Space 한/A',
    'placeholder': 'Type a message',
    'loading': 'loading',
    'ready': 'ready',
    'offline': 'API not answering yet',
    'in_use': 'in use on this boot',
    'cannot_switch': 'This boot is set to %s (llmos.backend=). Starting the chat with it.',
    'needs_upstream': 'No gateway address yet: enter it once on the console (/setup). Starting the chat with %s.',
    'key_title': 'API key of this machine',
    'key_open': 'Open this address in a browser on the same network and enter the key (with the dashes):',
    'key_disk': 'Kept on the data disk: it stays the same after a restart.',
    'key_memory': 'There is no data disk that keeps this key: it changes when the machine is switched off. '
        'For one that stays, attach a data disk, or give API_KEY= when making the USB image.',
    'key_again': 'To see it again, type /key in the chat.',
    'key_none_title': 'This machine has no API key',
    'key_none': 'It has nothing to make a random key from (no RDRAND in the CPU, no /dev/hwrng), so its network API '
        'answers nobody. This screen works. To use it over the network, make the USB image again with API_KEY=, '
        'or put a key into /data/llmos/api_key on the data disk.',
    'key_hint': 'Enter to go on',
    'key_new_title': 'Make a new API key?',
    'key_new': 'The old one stops working at once, for every device that uses it.',
    'key_new_hint': 'Enter make a new key · Esc keep the old one',
    'key_no_answer': 'This machine does not show a key here: it makes none itself, or the kernel command line sets it.',
    'key_not_new': 'The API key was not changed.',
    'no_command': 'There is no such command here, so the line was not sent. Commands: /key (API key), '
        '/key new (new API key)\nTo ask about something like /usr, put a word before it: what is /usr',
    'app_waits': 'cannot be confined: needs your permission',
    'app_allow_title': 'Let this app run unconfined?',
    'app_allow': 'This app can reach everything on this machine, including the microphone, the keys and your '
        'conversations.\nIt keeps this permission until you take it back with /disallow on the text console.',
    'app_allow_hint': 'Y let it run · Esc back',
    'app_starting': '%s: allowed, starting',
    'thinking': '…',
  },
  'ko': {
    'title': 'llm-os',
    'choose': '누가 답할까요?',
    'builtin': '이 기계의 모델',
    'gateway': '외부 API (게이트웨이)',
    'hint_home': '↑ ↓ 로 고르고 Enter 로 시작 · T 시간대 · L 언어/Language',
    'lang_failed': '언어를 저장하지 못했습니다: %s',
    'tz_title': '어디에 계세요?',
    'tz_sub': '나라나 도시(서울, 독일, 뉴욕) 또는 오프셋(+9)을 입력하세요',
    'tz_hint': '입력해서 찾기 · ↑ ↓ 고르기 · Enter 정하기 · Esc 건너뛰기(UTC) · Shift+Space 한/A',
    'tz_none': '이 기계의 목록에 없습니다. 가까운 도시나 +9 같은 오프셋으로 찾아 보세요',
    'tz_failed': '시간대를 저장하지 못했습니다: %s',
    'apps': '앱',
    'hint_chat': 'Enter 보내기 · Esc 중지/뒤로 · Shift+Space 한/A',
    'placeholder': '메시지를 입력하세요',
    'loading': '불러오는 중',
    'ready': '준비됨',
    'offline': 'API 응답 대기 중',
    'in_use': '이번 부팅에서 사용 중',
    'cannot_switch': '이번 부팅은 %s 로 설정되어 있습니다 (llmos.backend=). 그대로 대화를 시작합니다.',
    'needs_upstream': '게이트웨이 주소가 아직 없습니다. 콘솔의 /setup에서 한 번 입력하세요. %s 로 대화를 시작합니다.',
    'key_title': '이 기계의 API 키',
    'key_open': '같은 네트워크의 브라우저에서 이 주소를 열고 키를 넣으세요. - 도 함께 넣습니다.',
    'key_disk': '데이터 디스크에 두었습니다. 다시 켜도 그대로입니다.',
    'key_memory': '데이터 디스크가 없어 이 키는 전원을 끄면 바뀝니다. 바뀌지 않게 하려면 데이터 디스크를 붙이거나, '
        'USB를 만들 때 API_KEY=를 주세요.',
    'key_again': '다시 보려면 채팅에 /key를 입력하세요.',
    'key_none_title': '이 기계에는 API 키가 없습니다',
    'key_none': '무작위 키를 만들 재료가 없어(CPU에 RDRAND가 없고 /dev/hwrng도 없음) 네트워크 API를 닫아 두었습니다. '
        '이 화면은 그대로 쓸 수 있습니다. 네트워크로 쓰려면 API_KEY=를 주고 USB 이미지를 다시 만들거나, '
        '데이터 디스크의 /data/llmos/api_key에 키를 넣으세요.',
    'key_hint': 'Enter를 누르면 계속합니다',
    'key_new_title': '새 API 키를 만들까요?',
    'key_new': '옛 키는 그것을 쓰던 모든 기기에서 바로 멈춥니다.',
    'key_new_hint': 'Enter 새 키 만들기 · Esc 그대로 두기',
    'key_no_answer': '이 기계는 여기서 키를 보여 주지 않습니다. 스스로 만든 키가 없거나 커널 명령줄이 키를 정했습니다.',
    'key_not_new': 'API 키를 바꾸지 않았습니다.',
    'no_command': '여기에 없는 명령이라 보내지 않았습니다. 쓸 수 있는 명령: /key (API 키 보기), '
        '/key new (새 API 키)\n/usr 같은 것을 물으려면 앞에 말을 붙이세요. 예: 경로 /usr 설명해 줘',
    'app_waits': '가둘 수 없는 앱: 허락이 필요합니다',
    'app_allow_title': '이 앱을 가두지 않고 띄울까요?',
    'app_allow': '이 앱은 마이크, 키, 대화를 포함해 이 기계의 모든 것에 닿을 수 있습니다.\n'
        '텍스트 콘솔에서 /disallow로 거둘 때까지 이 허락이 남습니다.',
    'app_allow_hint': 'Y 띄우기 · Esc 뒤로',
    'app_starting': '%s: 허락했습니다. 띄우는 중입니다',
    'thinking': '…',
  },
};

// Each in its own words: whoever is asked may read only one of them.
const _languages = [('ko', '한국어'), ('en', 'English')];

void main() {
  const target = String.fromEnvironment('LLMOS_API', defaultValue: 'unix:/tmp/llmos.sock');
  runApp(LlmOsApp(api: Api(target)));
}

class Msg {
  Msg(this.role, this.text, {this.error = false});
  final String role;
  String text;
  bool error;
}

class LlmOsApp extends StatefulWidget {
  const LlmOsApp({super.key, required this.api});
  final Api api;

  @override
  State<LlmOsApp> createState() => _LlmOsAppState();
}

class _LlmOsAppState extends State<LlmOsApp> {
  static const _keys = BasicMessageChannel<String>('llmos/key', StringCodec());

  String lang = 'en';
  // The language screen (docs/language.ko.md 2절): before anything else but
  // the API key when none is chosen yet, or L on the home screen. Until the
  // machine has said whether to ask, there is no first screen to type at.
  String? chosen;
  bool langKnown = false;
  bool langAsk = false;
  int langChoice = 0;
  String? langNote;
  Status status = Status.offline('starting');
  bool home = true;
  // The time zone screen (docs/timezone.ko.md 2절): after the backend is
  // chosen when none is set yet, or T on the home screen.
  bool picking = false;
  String? tz;
  List<Zone> zones = const [];
  String tzQuery = '';
  int tzChoice = 0;

  // The machine's API key, until Enter: over whatever was on the screen.
  KeyCard? keyCard;
  bool keyRenew = false; // "make a new one?" is on the screen
  List<String> addresses = const [];
  Timer? keyWait;

  Zone? get zone => tz == null ? null : zones.where((z) => z.id == tz).firstOrNull;
  List<Zone> get tzMatches => findZones(zones, tzQuery + ime.preedit, DateTime.now().toUtc());
  int choice = 0; // 0 builtin, 1 gateway, 2.. apps with a screen and those that wait for a permission
  String? note;
  List<AppInfo> apps = const [];

  List<AppInfo> get listedApps => [
        for (final a in apps) if (a.screen && a.state == 'running') a,
        for (final a in apps) if (a.waits) a,
      ];
  AppInfo? asking; // "let it run unconfined?" is on the screen

  final List<Msg> msgs = [];
  String line = '';
  // The line was held back as a mistyped command; said until the next one goes.
  bool noCommand = false;
  bool hangul = false;
  // Which of the two the next letter is. A chat line that starts with a slash
  // is a command, typed in Latin letters; `hangul` itself stays, for the line
  // after it. Shift+Space in such a line switches it all the same, until the
  // line is no command any more.
  bool slashHangul = false;
  bool get inCommand => line.trimLeft().startsWith('/');
  bool get typesHangul => !home && !picking && inCommand ? slashHangul : hangul;
  final HangulComposer ime = HangulComposer();
  StreamSubscription<Delta>? reply;
  // Who has seen the conversation on the screen: the backend and its address.
  String? sentTo;
  bool sending = false;
  final ScrollController scroll = ScrollController();
  Timer? poll;

  String t(String k) => _strings[lang]?[k] ?? _strings['en']![k]!;

  @override
  void initState() {
    super.initState();
    _keys.setMessageHandler((m) async {
      if (m != null) _onKey(m);
      return '';
    });
    _refresh();
    _loadZones();
    _loadLanguage();
    poll = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  Future<void> _loadLanguage() async {
    final r = await widget.api.language();
    if (r == null || !mounted || langKnown) return;
    final (asks, l) = r;
    setState(() {
      langKnown = true;
      if (_strings.containsKey(l)) {
        _useLanguage(l!);
      } else {
        langAsk = asks;
      }
    });
  }

  // Korean: what is typed next, a place or a message, is most likely Hangul.
  void _useLanguage(String l) {
    lang = chosen = l;
    ime.commit();
    hangul = l == 'ko';
  }

  Future<void> _refresh() async {
    if (!langKnown) _loadLanguage();
    final s = await widget.api.status();
    final a = s.state == 'offline' ? apps : await widget.api.apps();
    if (!mounted) return;
    // One log line per change of state; flutter_fb prints it on the console.
    if (s.state != status.state || s.error != status.error) {
      print('status ${s.backend} ${s.state}${s.error == null ? '' : ' (${s.error})'}');
    }
    setState(() {
      final first = status.state == 'offline' && s.state != 'offline';
      status = s;
      apps = a;
      // Someone else answers from now on (chosen here, on the console or over
      // HTTP): what was said to the one before is not sent to them. The text
      // console starts a new chat on a change too (LlmOs.Console).
      if (s.state != 'offline') {
        final to = '${s.backend} ${s.upstream ?? ''}';
        if (sentTo != null && sentTo != to) {
          _stop();
          msgs.clear();
        }
        sentTo = to;
      }
      if (first) choice = s.backend == 'gateway' ? 1 : 0;
      if (choice >= 2 + listedApps.length) choice = 0;
    });
  }

  Future<void> _loadZones() async {
    final r = await widget.api.timeZones();
    if (r == null || !mounted) return;
    setState(() {
      tz = r.$1;
      zones = r.$2;
    });
  }

  // ------------------------------------------------------------------ keys

  void _onKey(String m) {
    final kind = m.substring(0, 2), v = m.substring(2);
    if (kind == 'a:') return _onKeyCard(v);
    if (keyCard != null || keyRenew) return setState(() => _keyCardKey(kind, v));
    if (!langKnown) return;
    if (asking != null) return setState(() => _askingKey(kind, v));
    if (langAsk) return setState(() => _langKey(kind, v));
    setState(() => picking ? _tzKey(kind, v) : (home ? _homeKey(kind, v) : _chatKey(kind, v)));
  }

  // --------------------------------------------------------------- language

  void _langKey(String kind, String v) {
    if (kind == 'c:') {
      final i = int.tryParse(v);
      if (i != null && i >= 1 && i <= _languages.length) _setLanguage(_languages[i - 1].$1);
      return;
    }
    switch (v) {
      case 'Down' || 'Tab':
        langChoice = (langChoice + 1) % _languages.length;
      case 'Up':
        langChoice = (langChoice + _languages.length - 1) % _languages.length;
      case 'Enter':
        _setLanguage(_languages[langChoice].$1);
      case 'Escape':
        if (chosen != null) langAsk = false;
    }
  }

  void _setLanguage(String l) {
    _useLanguage(l);
    langAsk = false;
    langNote = null;
    widget.api.setLanguage(l).then((err) {
      print('language $l${err == null ? '' : ' ($err)'}');
      if (err != null && mounted) setState(() => langNote = t('lang_failed').replaceFirst('%s', err));
    });
  }

  // ---------------------------------------------------------------- API key

  void _onKeyCard(String v) {
    final card = KeyCard.parse(v);
    if (card == null) return;
    keyWait?.cancel();
    setState(() {
      keyCard = card;
      keyRenew = false;
      note = null;
    });
    pageAddresses().then((a) {
      if (mounted) setState(() => addresses = a);
    });
  }

  void _keyCardKey(String kind, String v) {
    if (kind != 'k:' || (v != 'Enter' && v != 'Escape')) return;
    if (keyRenew) {
      keyRenew = false;
      if (v == 'Enter') {
        _askKey(renew: true);
      } else {
        note = t('key_not_new');
      }
    } else {
      keyCard = null;
    }
  }

  // No answer: no such key on this machine, or it could not be changed.
  void _askKey({bool renew = false}) {
    keyWait?.cancel();
    keyWait = Timer(const Duration(seconds: 6), () {
      if (mounted) setState(() => note = t(renew ? 'key_not_new' : 'key_no_answer'));
    });
    note = null;
    requestKey(renew: renew);
  }

  void _homeKey(String kind, String v) {
    final n = 2 + listedApps.length;
    if (kind == 'k:') {
      if (v == 'Down' || v == 'Tab') choice = (choice + 1) % n;
      if (v == 'Up') choice = (choice + n - 1) % n;
      if (v == 'Enter') choice < 2 ? _start() : _openApp(listedApps[choice - 2]);
    } else if ((v == 't' || v == 'T') && zones.isNotEmpty) {
      _openPicker();
    } else if (v == 'l' || v == 'L') {
      langAsk = true;
      langChoice = _languages.indexWhere((l) => l.$1 == (chosen ?? lang));
    } else {
      final i = int.tryParse(v);
      if (i != null && i >= 1 && i <= n) {
        choice = i - 1;
        choice < 2 ? _start() : _openApp(listedApps[choice - 2]);
      }
    }
  }

  // The OS replaces this screen with the app's (LlmOs.Display); this process
  // is asked to quit and comes back when the app's screen exits.
  Future<void> _openApp(AppInfo app) async {
    note = null;
    if (app.waits) return setState(() => asking = app);
    print('open app ${app.id}');
    final err = await widget.api.openApp(app.id);
    if (err != null && mounted) setState(() => note = '${app.name}: $err');
  }

  // Y and not Enter: Enter is what brought the question up.
  void _askingKey(String kind, String v) {
    final app = asking!;
    if (kind == 'c:' && (v == 'y' || v == 'Y')) {
      allowUnconfined(app.id);
      note = t('app_starting').replaceFirst('%s', app.id);
      asking = null;
    } else if (kind == 'k:' && (v == 'Escape' || v == 'Enter')) {
      asking = null;
    }
  }

  Future<void> _start() async {
    final want = choice == 0 ? 'builtin' : 'gateway';
    note = null;
    // Saved even when it is already the running backend, so that the console
    // and the next boot see the choice too (LlmOs.Setup).
    if (status.state != 'offline') {
      final err = await widget.api.chooseBackend(want);
      if (err != null && !(err == 'fixed' && want == status.backend)) {
        final key = err == 'no_upstream' ? 'needs_upstream' : 'cannot_switch';
        note = t(key).replaceFirst('%s', t(status.backend));
      }
      await _refresh();
    }
    await _loadZones();
    // Once: the time zone next, when none is set and the machine has a table.
    setState(() {
      if (tz == null && zones.isNotEmpty) {
        _openPicker();
      } else {
        home = false;
      }
    });
  }

  void _openPicker() {
    picking = true;
    tzQuery = '';
    ime.commit();
    tzChoice = 0;
  }

  void _tzKey(String kind, String v) {
    if (kind == 'c:') {
      final j = hangul ? jamoFor(v) : null;
      tzQuery += j != null ? ime.input(j) : ime.commit() + v;
      tzChoice = 0;
      return;
    }
    final n = tzMatches.length;
    switch (v) {
      case 'HanEng':
        tzQuery += ime.commit();
        hangul = !hangul;
      case 'Backspace':
        if (!ime.backspace() && tzQuery.isNotEmpty) {
          tzQuery = String.fromCharCodes(tzQuery.runes.toList()..removeLast());
        }
        tzChoice = 0;
      case 'Down' || 'Tab':
        if (n > 0) tzChoice = (tzChoice + 1) % n;
      case 'Up':
        if (n > 0) tzChoice = (tzChoice + n - 1) % n;
      case 'Enter':
        tzQuery += ime.commit();
        final m = tzMatches;
        if (m.isNotEmpty) _setZone(m[tzChoice.clamp(0, m.length - 1)].id);
      case 'Escape':
        ime.commit(); // not into the chat
        _setZone(tz ?? 'UTC');
    }
  }

  Future<void> _setZone(String id) async {
    final err = await widget.api.setTimeZone(id);
    print('time zone $id${err == null ? '' : ' ($err)'}');
    if (!mounted) return;
    setState(() {
      tz = id;
      note = err == null ? null : t('tz_failed').replaceFirst('%s', err);
      picking = false;
      home = false;
    });
  }

  void _chatKey(String kind, String v) {
    if (kind == 'c:') {
      final j = typesHangul ? jamoFor(v) : null;
      if (j != null) {
        line += ime.input(j);
      } else {
        line += ime.commit() + v;
        if (line.trimLeft() == '/') slashHangul = false;
      }
      return;
    }
    switch (v) {
      case 'HanEng':
        line += ime.commit();
        inCommand ? slashHangul = !slashHangul : hangul = !hangul;
      case 'Backspace':
        if (!ime.backspace() && line.isNotEmpty) {
          line = String.fromCharCodes(line.runes.toList()..removeLast());
        }
      case 'Enter':
        line += ime.commit();
        _send();
      case 'Escape':
        if (reply != null) {
          _stop();
        } else {
          line += ime.commit();
          noCommand = false;
          home = true;
        }
      case 'Ctrl+l':
        _stop();
        msgs.clear();
        noCommand = false;
      case 'Ctrl+u':
        ime.commit();
        line = '';
    }
  }

  // ------------------------------------------------------------------ chat

  Future<void> _send() async {
    final text = line.trim();
    if (text.isEmpty || reply != null || sending) return;
    // Not sent, to the model or an external API: the line stays, to be corrected.
    noCommand = unknownCommand(text);
    if (noCommand) return _follow();
    line = '';
    // Never part of the conversation: neither the command nor the key it shows.
    final command = keyCommand(text);
    if (command != null) {
      command == KeyCommand.renew ? keyRenew = true : _askKey();
      return;
    }
    // The answering side may have changed since the last poll.
    sending = true;
    await _refresh();
    sending = false;
    if (!mounted) return;
    setState(() => _ask(text));
  }

  void _ask(String text) {
    msgs.add(Msg('user', text));
    final answer = Msg('assistant', '');
    msgs.add(answer);
    final history = [
      for (final m in msgs)
        if (m != answer && !m.error) {'role': m.role, 'content': m.text},
    ];
    reply = widget.api.chat(history).listen((d) {
      setState(() {
        if (d.lang != null && _strings.containsKey(d.lang)) lang = d.lang!;
        if (d.lang != null && !_strings.containsKey(d.lang)) lang = 'en';
        answer.text += d.text;
        if (d.error != null) {
          answer.text = d.error!;
          answer.error = true;
        }
        if (d.done) reply = null;
      });
      _follow();
    }, onDone: () => setState(() => reply = null));
    _follow();
  }

  void _stop() {
    widget.api.cancel();
    reply?.cancel();
    reply = null;
  }

  void _follow() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (scroll.hasClients) scroll.jumpTo(scroll.position.maxScrollExtent);
    });
  }

  @override
  void dispose() {
    poll?.cancel();
    keyWait?.cancel();
    _stop();
    super.dispose();
  }

  // ------------------------------------------------------------------- view

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: DefaultTextStyle(
        style: const TextStyle(fontFamily: 'NanumGothic', fontSize: 16, color: _fg, height: 1.4),
        child: ColoredBox(
          color: _bg,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _bar(),
              Expanded(child: keyCard != null || keyRenew ? _key() : !langKnown ? const SizedBox() : asking != null ? _allow(asking!) : langAsk ? _language() : picking ? _picker() : (home ? _home() : _chat())),
              _footer(),
            ],
          ),
        ),
      ),
    );
  }

  String _stateText(Status s) => switch (s.state) {
        'ready' => t('ready'),
        'loading' => t('loading'),
        'offline' => t('offline'),
        _ => s.error ?? s.state,
      };

  Widget _bar() {
    final dot = switch (status.state) {
      'ready' => const Color(0xFF66BB6A),
      'loading' => const Color(0xFFFFCA28),
      _ => _err,
    };
    final what = status.backend == 'gateway' ? (status.model ?? status.upstream ?? 'gateway') : (status.model ?? '');
    return Container(
      color: _panel,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(children: [
        const Text('llm-os', style: TextStyle(fontWeight: FontWeight.w700, color: _accent)),
        const SizedBox(width: 12),
        Container(width: 8, height: 8, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
        const SizedBox(width: 6),
        Expanded(
          child: Text('${_stateText(status)}  $what',
              overflow: TextOverflow.ellipsis, style: const TextStyle(color: _dim, fontSize: 14)),
        ),
        if (zone != null)
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Text('${localClock(zone!, DateTime.now().toUtc())}  ${zone!.id}',
                style: const TextStyle(color: _dim, fontSize: 14)),
          ),
        if (!home || picking)
          Text(typesHangul ? '한' : 'A',
              style: const TextStyle(color: _accent, fontWeight: FontWeight.w700, fontSize: 14)),
      ]),
    );
  }

  Widget _footer() => Container(
        color: _panel,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Text(keyRenew ? t('key_new_hint') : keyCard != null ? _both('key_hint') : !langKnown ? '' : asking != null ? t('app_allow_hint') : langAsk ? '↑ ↓ · 1 2 · Enter' : picking ? t('tz_hint') : (home ? t('hint_home') : t('hint_chat')),
            style: const TextStyle(color: _dim, fontSize: 13)),
      );

  Widget _home() {
    Widget option(int i, String label, String sub) {
      final on = choice == i;
      return Container(
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        decoration: BoxDecoration(
          color: on ? _user : _panel,
          border: Border.all(color: on ? _accent : const Color(0xFF243040), width: 2),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(children: [
          Text('${i + 1}', style: TextStyle(color: on ? _accent : _dim, fontWeight: FontWeight.w700, fontSize: 20)),
          const SizedBox(width: 16),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
              if (sub.isNotEmpty) Text(sub, style: const TextStyle(color: _dim, fontSize: 14)),
            ]),
          ),
        ]),
      );
    }

    String sub(String backend) {
      if (status.state == 'offline') return '';
      if (status.backend != backend) return '';
      final what = status.model ?? status.upstream ?? '';
      return '${t('in_use')} · ${_stateText(status)}${what.isEmpty ? '' : ' · $what'}';
    }

    return Center(
      child: SizedBox(
        width: 560,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(t('choose'), style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700)),
          const SizedBox(height: 24),
          option(0, t('builtin'), sub('builtin')),
          option(1, t('gateway'), sub('gateway')),
          if (listedApps.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(t('apps'), style: const TextStyle(color: _dim, fontSize: 14, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            for (final (i, a) in listedApps.indexed)
              option(2 + i, a.name, a.waits ? '${a.id} · ${t('app_waits')}' : a.id),
          ],
          if (home && note != null && choice >= 2)
            Text(note!, style: const TextStyle(color: _err, fontSize: 13)),
          if (langNote != null) Text(langNote!, style: const TextStyle(color: _err, fontSize: 13)),
        ]),
      ),
    );
  }

  // The name is what the app says of itself: the id is there too, and the
  // rest of the words are ours (docs/security-layers.ko.md 5).
  Widget _allow(AppInfo app) => Center(
        child: SizedBox(
          width: 640,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text(t('app_allow_title'), style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700)),
            const SizedBox(height: 18),
            Text(app.id, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: _accent)),
            Text(app.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: _dim, fontSize: 14)),
            const SizedBox(height: 18),
            Text(t('app_allow'), style: const TextStyle(fontSize: 18, height: 1.5)),
          ]),
        ),
      );

  Widget _language() => Center(
        child: SizedBox(
          width: 480,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            for (final (i, (_, name)) in _languages.indexed)
              Container(
                margin: const EdgeInsets.symmetric(vertical: 10),
                padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 26),
                decoration: BoxDecoration(
                  color: langChoice == i ? _user : _panel,
                  border: Border.all(color: langChoice == i ? _accent : const Color(0xFF243040), width: 2),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(children: [
                  Text('${i + 1}',
                      style: TextStyle(
                          color: langChoice == i ? _accent : _dim, fontWeight: FontWeight.w700, fontSize: 24)),
                  const SizedBox(width: 28),
                  Text(name, style: const TextStyle(fontSize: 40, fontWeight: FontWeight.w700)),
                ]),
              ),
          ]),
        ),
      );

  // The page with the key comes before the language is chosen: both then.
  String _both(String k, [String sep = '  ·  ']) =>
      chosen == null ? '${_strings['ko']![k]}$sep${_strings['en']![k]}' : t(k);

  Widget _key() {
    final key = keyCard?.key;
    final two = chosen == null;
    Widget text(String k) => Padding(
          padding: EdgeInsets.only(bottom: two ? 10 : 14),
          child: Text(_both(k, '\n'), style: TextStyle(fontSize: two ? 14 : 16)),
        );
    return Center(
      child: SizedBox(
        width: 640,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(_both(keyRenew ? 'key_new_title' : key == null ? 'key_none_title' : 'key_title', '\n'),
              style: TextStyle(fontSize: two ? 22 : 26, fontWeight: FontWeight.w700)),
          const SizedBox(height: 16),
          if (keyRenew)
            text('key_new')
          else if (key == null)
            text('key_none')
          else ...[
            Container(
              padding: const EdgeInsets.symmetric(vertical: 18),
              margin: const EdgeInsets.only(bottom: 18),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: _panel,
                border: Border.all(color: _accent, width: 2),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(key, style: const TextStyle(fontSize: 34, fontWeight: FontWeight.w700, letterSpacing: 2)),
            ),
            text('key_open'),
            for (final a in addresses)
              Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: Text(a, style: const TextStyle(fontSize: 20, color: _accent)),
              ),
            text(keyCard!.onDisk ? 'key_disk' : 'key_memory'),
            Text(_both('key_again', '\n'), style: const TextStyle(color: _dim, fontSize: 14)),
          ],
        ]),
      ),
    );
  }

  Widget _picker() {
    final now = DateTime.now().toUtc();
    final m = tzMatches;
    final pre = ime.preedit;
    // A window of the list around the highlighted row.
    final start = (tzChoice - 4).clamp(0, (m.length - 9).clamp(0, m.length));
    final shown = m.skip(start).take(9).toList();
    return Center(
      child: SizedBox(
        width: 620,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(t('tz_title'), style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700)),
          Text(t('tz_sub'), style: const TextStyle(color: _dim, fontSize: 14)),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: _panel,
              border: Border.all(color: _accent, width: 1.5),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text.rich(TextSpan(children: [
              TextSpan(text: tzQuery),
              if (pre.isNotEmpty)
                TextSpan(text: pre, style: const TextStyle(decoration: TextDecoration.underline, decorationColor: _accent)),
              const TextSpan(text: '▏', style: TextStyle(color: _accent)),
            ])),
          ),
          const SizedBox(height: 12),
          if (m.isEmpty) Text(t('tz_none'), style: const TextStyle(color: _err, fontSize: 14)),
          for (final (i, z) in shown.indexed)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: start + i == tzChoice ? _user : null,
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(children: [
                SizedBox(width: 92, child: Text(formatOffset(z.offsetAt(now)), style: const TextStyle(color: _accent, fontSize: 14))),
                SizedBox(width: 60, child: Text(localClock(z, now), style: const TextStyle(fontSize: 14))),
                Expanded(
                  child: Text('${z.namesIn(lang)}  ·  ${z.id}',
                      overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15)),
                ),
              ]),
            ),
        ]),
      ),
    );
  }

  Widget _chat() {
    final pre = ime.preedit;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (note != null) _notice(note!),
      Expanded(
        child: ListView.builder(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          itemCount: msgs.length,
          itemBuilder: (_, i) => _bubble(msgs[i]),
        ),
      ),
      if (noCommand) Padding(padding: const EdgeInsets.only(bottom: 8), child: _notice(t('no_command'))),
      Container(
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: _panel,
          border: Border.all(color: _accent, width: 1.5),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text.rich(TextSpan(children: [
          if (line.isEmpty && pre.isEmpty)
            TextSpan(text: t('placeholder'), style: const TextStyle(color: _dim)),
          TextSpan(text: line),
          if (pre.isNotEmpty)
            TextSpan(text: pre, style: const TextStyle(decoration: TextDecoration.underline, decorationColor: _accent)),
          const TextSpan(text: '▏', style: TextStyle(color: _accent)),
        ])),
      ),
    ]);
  }

  Widget _notice(String text) => Container(
        color: const Color(0xFF2A2412),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Text(text, style: const TextStyle(color: Color(0xFFFFE082), fontSize: 13)),
      );

  Widget _bubble(Msg m) {
    final mine = m.role == 'user';
    final text = m.text.isEmpty && !mine ? t('thinking') : m.text;
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 620),
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
        decoration: BoxDecoration(
          color: mine ? _user : _panel,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(text, style: TextStyle(color: m.error ? _err : _fg)),
      ),
    );
  }
}
