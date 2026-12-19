// llm-os screen: a first screen (who answers) and a text chat, drawn by
// Flutter onto the framebuffer through native/flutter_fb. Keys arrive on the
// "llmos/key" channel, not through a text field: there is no input method
// and no window system, so the app owns the line editor (and Hangul).
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'api.dart';
import 'hangul.dart';

const _bg = Color(0xFF0B0F14);
const _panel = Color(0xFF131A22);
const _fg = Color(0xFFE6EDF3);
const _dim = Color(0xFF8B98A5);
const _accent = Color(0xFF4FC3F7);
const _user = Color(0xFF1F3A4D);
const _err = Color(0xFFFF8A80);

// Same keys as LlmOs.Lang.strings/0 where they overlap; the language follows
// the conversation (x-llmos-lang), see docs/UX.md.
const _strings = {
  'en': {
    'title': 'llm-os',
    'choose': 'Who should answer?',
    'builtin': 'Model on this machine',
    'gateway': 'External API (gateway)',
    'hint_home': '↑ ↓ to choose, Enter to start',
    'apps': 'Apps',
    'hint_chat': 'Enter send · Esc stop / back · Shift+Space 한/A',
    'placeholder': 'Type a message',
    'loading': 'loading',
    'ready': 'ready',
    'offline': 'API not answering yet',
    'in_use': 'in use on this boot',
    'cannot_switch': 'This boot is set to %s (llmos.backend=). Starting the chat with it.',
    'needs_upstream': 'No gateway address yet: enter it once on the console (/setup). Starting the chat with %s.',
    'thinking': '…',
  },
  'ko': {
    'title': 'llm-os',
    'choose': '누가 답할까요?',
    'builtin': '이 기계의 모델',
    'gateway': '외부 API (게이트웨이)',
    'hint_home': '↑ ↓ 로 고르고 Enter 로 시작',
    'apps': '앱',
    'hint_chat': 'Enter 보내기 · Esc 중지/뒤로 · Shift+Space 한/A',
    'placeholder': '메시지를 입력하세요',
    'loading': '불러오는 중',
    'ready': '준비됨',
    'offline': 'API 응답 대기 중',
    'in_use': '이번 부팅에서 사용 중',
    'cannot_switch': '이번 부팅은 %s 로 설정되어 있습니다 (llmos.backend=). 그대로 대화를 시작합니다.',
    'needs_upstream': '게이트웨이 주소가 아직 없습니다. 콘솔의 /setup에서 한 번 입력하세요. %s 로 대화를 시작합니다.',
    'thinking': '…',
  },
};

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
  Status status = Status.offline('starting');
  bool home = true;
  int choice = 0; // 0 builtin, 1 gateway, 2.. apps with a screen
  String? note;
  List<AppInfo> apps = const [];

  List<AppInfo> get screenApps => [for (final a in apps) if (a.screen && a.state == 'running') a];

  final List<Msg> msgs = [];
  String line = '';
  bool hangul = false;
  final HangulComposer ime = HangulComposer();
  StreamSubscription<Delta>? reply;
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
    poll = Timer.periodic(const Duration(seconds: 2), (_) => _refresh());
  }

  Future<void> _refresh() async {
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
      if (first) choice = s.backend == 'gateway' ? 1 : 0;
      if (choice >= 2 + screenApps.length) choice = 0;
    });
  }

  // ------------------------------------------------------------------ keys

  void _onKey(String m) {
    final kind = m.substring(0, 2), v = m.substring(2);
    setState(() => home ? _homeKey(kind, v) : _chatKey(kind, v));
  }

  void _homeKey(String kind, String v) {
    final n = 2 + screenApps.length;
    if (kind == 'k:') {
      if (v == 'Down' || v == 'Tab') choice = (choice + 1) % n;
      if (v == 'Up') choice = (choice + n - 1) % n;
      if (v == 'Enter') choice < 2 ? _start() : _openApp(screenApps[choice - 2]);
    } else {
      final i = int.tryParse(v);
      if (i != null && i >= 1 && i <= n) {
        choice = i - 1;
        choice < 2 ? _start() : _openApp(screenApps[choice - 2]);
      }
    }
  }

  // The OS replaces this screen with the app's (LlmOs.Display); this process
  // is asked to quit and comes back when the app's screen exits.
  Future<void> _openApp(AppInfo app) async {
    print('open app ${app.id}');
    final err = await widget.api.openApp(app.id);
    if (err != null && mounted) setState(() => note = '${app.name}: $err');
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
    setState(() => home = false);
  }

  void _chatKey(String kind, String v) {
    if (kind == 'c:') {
      final j = hangul ? jamoFor(v) : null;
      if (j != null) {
        line += ime.input(j);
      } else {
        line += ime.commit() + v;
      }
      return;
    }
    switch (v) {
      case 'HanEng':
        line += ime.commit();
        hangul = !hangul;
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
          home = true;
        }
      case 'Ctrl+l':
        _stop();
        msgs.clear();
      case 'Ctrl+u':
        ime.commit();
        line = '';
    }
  }

  // ------------------------------------------------------------------ chat

  void _send() {
    final text = line.trim();
    if (text.isEmpty || reply != null) return;
    line = '';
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
              Expanded(child: home ? _home() : _chat()),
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
        if (!home)
          Text(hangul ? '한' : 'A',
              style: const TextStyle(color: _accent, fontWeight: FontWeight.w700, fontSize: 14)),
      ]),
    );
  }

  Widget _footer() => Container(
        color: _panel,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
        child: Text(home ? t('hint_home') : t('hint_chat'), style: const TextStyle(color: _dim, fontSize: 13)),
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
          const SizedBox(height: 4),
          // The other language's line, until the conversation picks one.
          Text(lang == 'ko' ? 'Who should answer?' : '누가 답할까요?',
              style: const TextStyle(color: _dim, fontSize: 14)),
          const SizedBox(height: 24),
          option(0, t('builtin'), sub('builtin')),
          option(1, t('gateway'), sub('gateway')),
          if (screenApps.isNotEmpty) ...[
            const SizedBox(height: 12),
            Text(t('apps'), style: const TextStyle(color: _dim, fontSize: 14, fontWeight: FontWeight.w700)),
            const SizedBox(height: 8),
            for (final (i, a) in screenApps.indexed) option(2 + i, a.name, a.id),
          ],
          if (home && note != null && choice >= 2)
            Text(note!, style: const TextStyle(color: _err, fontSize: 13)),
        ]),
      ),
    );
  }

  Widget _chat() {
    final pre = ime.preedit;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (note != null)
        Container(
          color: const Color(0xFF2A2412),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: Text(note!, style: const TextStyle(color: Color(0xFFFFE082), fontSize: 13)),
        ),
      Expanded(
        child: ListView.builder(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          itemCount: msgs.length,
          itemBuilder: (_, i) => _bubble(msgs[i]),
        ),
      ),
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
