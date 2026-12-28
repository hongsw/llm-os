// The screen of the example app "hello" (docs/apps/README.md).
//
// llm-os runs it with the same embedder and engine as the home screen
// (LlmOs.Display), so it gets keys the same way: messages on the "llmos/key"
// channel ("c:<text>", "k:Enter", "k:Escape", ...). It talks to its own
// server part, Hello.Router, at /apps/hello/ on the machine's API socket.
// Every request carries the token llm-os started this screen with
// (LLMOS_APP_TOKEN). Esc ends the process, and the home screen comes back.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const _bg = Color(0xFF101418);
const _panel = Color(0xFF1B2229);
const _fg = Color(0xFFE6EDF3);
const _dim = Color(0xFF8B98A5);
const _accent = Color(0xFFFFB74D);

void main() {
  const target = String.fromEnvironment('LLMOS_API', defaultValue: 'unix:/tmp/llmos.sock');
  runApp(HelloScreen(api: HelloApi(target)));
}

/// HTTP to the machine: over the Unix socket in the image, or http://host:port elsewhere.
class HelloApi {
  HelloApi(String target) : base = target.startsWith('unix:') ? Uri.parse('http://llmos') : Uri.parse(target) {
    if (target.startsWith('unix:')) {
      final sock = InternetAddress(target.substring(5), type: InternetAddressType.unix);
      _http.connectionFactory = (uri, proxyHost, proxyPort) => Socket.startConnect(sock, 0);
    }
  }

  final Uri base;
  final HttpClient _http = HttpClient();
  final String? _token = Platform.environment['LLMOS_APP_TOKEN'];

  Future<HttpClientRequest> _open(String method, String path) async {
    final req = await _http.openUrl(method, base.resolve(path));
    if (_token != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    return req;
  }

  Future<Map<String, dynamic>> post(String path, Object body) async {
    final req = await _open('POST', path);
    req.headers.contentType = ContentType.json;
    req.add(utf8.encode(jsonEncode(body)));
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    final j = jsonDecode(text);
    if (j is! Map<String, dynamic>) throw const FormatException('not a JSON object');
    if (res.statusCode != 200) throw HttpException('${j['error'] ?? res.statusCode}');
    return j;
  }

  /// Answer and follow-up questions from the app's own server part.
  Future<(String, List<String>)> ask(String question) async {
    final j = await post('/apps/hello/ask', {'question': question});
    return ('${j['answer'] ?? ''}', [for (final f in (j['followups'] as List? ?? const [])) '$f']);
  }

  /// What the app's server part reports about itself (GET /apps/hello/).
  Future<String> about() async {
    try {
      final req = await _open('GET', '/apps/hello/');
      final res = await req.close();
      final j = jsonDecode(await res.transform(utf8.decoder).join()) as Map;
      final c = (j['checks'] as Map?) ?? const {};
      String ok(Object? v) => v == true ? 'ok' : 'no';
      return 'app ${j['app']} · API socket ${ok(c['socket'])} · loopback ${ok(c['loopback'])}';
    } catch (e) {
      return 'app server not answering ($e)';
    }
  }

  /// The OS shows the home screen when this process ends.
  void home() => exit(0);
}

class Turn {
  Turn(this.question);
  final String question;
  String answer = '';
  List<String> followups = const [];
  String? error;
}

class HelloScreen extends StatefulWidget {
  const HelloScreen({super.key, required this.api});
  final HelloApi api;

  @override
  State<HelloScreen> createState() => HelloScreenState();
}

class HelloScreenState extends State<HelloScreen> {
  static const _keys = BasicMessageChannel<String>('llmos/key', StringCodec());

  final List<Turn> turns = [];
  String line = '';
  int pick = -1; // selected follow-up of the last turn, -1 = the input line
  bool busy = false;
  String about = '';

  @override
  void initState() {
    super.initState();
    widget.api.about().then((a) {
      print('hello $a');
      if (mounted) setState(() => about = a);
    });
    _keys.setMessageHandler((m) async {
      if (m != null && m.length >= 2) setState(() => onKey(m.substring(0, 2), m.substring(2)));
      return '';
    });
  }

  List<String> get choices => turns.isEmpty ? const [] : turns.last.followups;

  /// Keys: type a question, Enter asks; Up/Down pick a follow-up, Enter asks it; Esc goes home.
  void onKey(String kind, String v) {
    if (kind == 'c:') {
      line += v;
      pick = -1;
      return;
    }
    switch (v) {
      case 'Backspace':
        if (line.isNotEmpty) line = String.fromCharCodes(line.runes.toList()..removeLast());
      case 'Up':
        if (choices.isNotEmpty) pick = pick <= 0 ? choices.length - 1 : pick - 1;
      case 'Down' || 'Tab':
        if (choices.isNotEmpty) pick = pick >= choices.length - 1 ? -1 : pick + 1;
      case 'Enter':
        final q = pick >= 0 ? choices[pick] : line.trim();
        if (q.isNotEmpty && !busy) ask(q);
      case 'Escape':
        widget.api.home();
    }
  }

  Future<void> ask(String q) async {
    final t = Turn(q);
    turns.add(t);
    line = '';
    pick = -1;
    busy = true;
    print('hello ask "$q"');
    try {
      final (a, f) = await widget.api.ask(q);
      t.answer = a;
      t.followups = f;
      print('hello followups ${f.length}');
    } catch (e) {
      t.error = '$e';
    }
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: DefaultTextStyle(
        style: const TextStyle(fontFamily: 'NanumGothic', fontSize: 16, color: _fg, height: 1.4),
        child: ColoredBox(
          color: _bg,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Container(
              color: _panel,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              child: Row(children: [
                const Text('hello · an app on llm-os',
                    style: TextStyle(fontWeight: FontWeight.w700, color: _accent)),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(about,
                      overflow: TextOverflow.ellipsis, style: const TextStyle(color: _dim, fontSize: 13)),
                ),
              ]),
            ),
            Expanded(
              child: ListView(padding: const EdgeInsets.all(16), children: [
                if (turns.isEmpty)
                  const Text('Ask something. The answer comes with follow-up questions to pick from.',
                      style: TextStyle(color: _dim)),
                for (final (i, t) in turns.indexed) _turn(t, i == turns.length - 1),
              ]),
            ),
            Container(
              margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: _panel,
                border: Border.all(color: pick < 0 ? _accent : const Color(0xFF2A3440), width: 1.5),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(busy ? '…' : '$line▏'),
            ),
            Container(
              color: _panel,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: const Text('Enter ask · ↑ ↓ pick a follow-up · Esc home',
                  style: TextStyle(color: _dim, fontSize: 13)),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _turn(Turn t, bool last) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(t.question, style: const TextStyle(fontWeight: FontWeight.w700)),
      const SizedBox(height: 4),
      Text(t.error ?? (t.answer.isEmpty ? '…' : t.answer),
          style: TextStyle(color: t.error != null ? const Color(0xFFFF8A80) : _fg)),
      const SizedBox(height: 8),
      Wrap(spacing: 8, runSpacing: 8, children: [
        for (final (j, f) in t.followups.indexed)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: last && j == pick ? const Color(0xFF3D2E12) : _panel,
              border: Border.all(color: last && j == pick ? _accent : const Color(0xFF2A3440), width: 1.5),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Text(f, style: const TextStyle(fontSize: 14)),
          ),
      ]),
      const SizedBox(height: 16),
    ]);
  }
}
