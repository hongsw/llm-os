// The only way the screen talks to the OS: the same OpenAI-compatible HTTP API
// every other client uses (app/lib/llmos/router.ex). In the image it is
// reached on the Unix socket /tmp/llmos.sock (LlmOs.Display explains why not
// 127.0.0.1); "http://host:port" works too, for running the app elsewhere.
// See docs/flutter-ui.md, "Boundary with the Elixir side".
import 'dart:async';
import 'dart:convert';
import 'dart:io';

class Status {
  Status({required this.backend, required this.state, this.model, this.upstream, this.error});

  /// "builtin" or "gateway".
  final String backend;

  /// "loading", "ready", "error", or "offline" when the API does not answer.
  final String state;
  final String? model;
  final String? upstream;
  final String? error;

  static Status offline(String why) => Status(backend: '?', state: 'offline', error: why);
}

class Delta {
  Delta({this.text = '', this.lang, this.done = false, this.error});
  final String text;
  final String? lang;
  final bool done;
  final String? error;
}

class Api {
  /// [target] is "unix:/path/to.sock" or an http:// base URL.
  Api(String target)
      : base = target.startsWith('unix:') ? Uri.parse('http://llmos') : Uri.parse(target) {
    _http.connectionTimeout = const Duration(seconds: 3);
    if (target.startsWith('unix:')) {
      final sock = InternetAddress(target.substring(5), type: InternetAddressType.unix);
      _http.connectionFactory = (uri, proxyHost, proxyPort) => Socket.startConnect(sock, 0);
    }
  }

  final Uri base;
  final HttpClient _http = HttpClient();
  HttpClientRequest? _current;

  Future<Status> status() async {
    try {
      final req = await _http.getUrl(base.resolve('/v1/llmos/status'));
      final res = await req.close().timeout(const Duration(seconds: 3));
      final body = jsonDecode(await res.transform(utf8.decoder).join()) as Map<String, dynamic>;
      final engine = (body['engine'] as Map?) ?? {};
      final model = (engine['model'] as Map?) ?? {};
      final gateway = model['engine'] == 'gateway';
      return Status(
        backend: gateway ? 'gateway' : 'builtin',
        state: '${engine['status'] ?? 'unknown'}',
        model: (model['name'] ?? model['file'] ?? model['path'])?.toString(),
        upstream: model['upstream']?.toString(),
        error: engine['error']?.toString(),
      );
    } catch (e) {
      return Status.offline('$e');
    }
  }

  /// Asks the OS to switch who answers. The route is the one agreed with the
  /// console first screen (docs/flutter-ui.md); a 404 means this image cannot
  /// switch at run time and the boot setting (llmos.backend=) decides.
  Future<String?> chooseBackend(String backend) async {
    try {
      final req = await _http.postUrl(base.resolve('/v1/llmos/backend'));
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode({'backend': backend}));
      final res = await req.close();
      await res.drain<void>();
      if (res.statusCode >= 200 && res.statusCode < 300) return null;
      return 'HTTP ${res.statusCode}';
    } catch (e) {
      return '$e';
    }
  }

  /// Streams one answer. Cancel with [cancel]; the server stops generating
  /// when the connection closes.
  Stream<Delta> chat(List<Map<String, String>> messages) async* {
    HttpClientResponse res;
    try {
      final req = await _http.postUrl(base.resolve('/v1/chat/completions'));
      _current = req;
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode({'messages': messages, 'stream': true})));
      res = await req.close();
    } catch (e) {
      yield Delta(error: '$e', done: true);
      return;
    }
    final lang = res.headers.value('x-llmos-lang');
    if (res.statusCode != 200) {
      final body = await res.transform(utf8.decoder).join();
      String msg = 'HTTP ${res.statusCode}';
      try {
        msg = ((jsonDecode(body) as Map)['error'] as Map)['message'].toString();
      } catch (_) {}
      yield Delta(error: msg, lang: lang, done: true);
      return;
    }
    yield Delta(lang: lang);
    try {
      await for (final line in res.transform(utf8.decoder).transform(const LineSplitter())) {
        if (!line.startsWith('data:')) continue;
        final data = line.substring(5).trim();
        if (data == '[DONE]') break;
        try {
          final j = jsonDecode(data) as Map<String, dynamic>;
          final choices = j['choices'] as List?;
          if (choices == null || choices.isEmpty) continue;
          final delta = (choices[0] as Map)['delta'] as Map?;
          final t = delta?['content'];
          if (t is String && t.isNotEmpty) yield Delta(text: t);
        } catch (_) {}
      }
    } catch (e) {
      if (_current != null) yield Delta(error: '$e', done: true);
      return;
    } finally {
      _current = null;
    }
    yield Delta(done: true);
  }

  void cancel() {
    final r = _current;
    _current = null;
    r?.abort();
  }
}
