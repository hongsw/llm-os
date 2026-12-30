// The only way the screen talks to the OS: the same OpenAI-compatible HTTP API
// every other client uses (app/lib/llmos/router.ex). In the image it is
// reached on the Unix socket /tmp/llmos.sock (LlmOs.Display explains why not
// 127.0.0.1); "http://host:port" works too, for running the app elsewhere.
// See docs/flutter-ui.md, "Boundary with the Elixir side".
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'timezone.dart';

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

/// An app installed on the machine (GET /v1/llmos/apps, docs/apps/README.md).
class AppInfo {
  AppInfo({required this.id, required this.name, required this.state, required this.screen, this.waits = false});
  final String id;
  final String name;
  final String state;
  final bool screen;

  /// It does not run: it cannot be confined, and nobody has allowed that yet
  /// (docs/apps/README.md 4).
  final bool waits;
}

/// Tells the BEAM that the person at the machine allowed the app to run
/// unconfined. Not over HTTP, where every app could say it, but on this
/// process's stdout (LlmOs.Display), with a word that only the home screen was
/// given: other text that ends up there is not a permission.
void allowUnconfined(String id) =>
    stdout.writeln('llmos-req:allow ${Platform.environment['LLMOS_SCREEN_REQUEST'] ?? '-'} $id');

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

  // Who this process is, from llm-os when it started it (LlmOs.AppToken).
  // The local API answers nobody without it.
  final String? _token = Platform.environment['LLMOS_APP_TOKEN'];

  Future<HttpClientRequest> _open(String method, String path) async {
    final req = await _http.openUrl(method, base.resolve(path));
    if (_token != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    return req;
  }

  HttpClientRequest? _current;

  Future<Status> status() async {
    try {
      final req = await _open('GET', '/v1/llmos/status');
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

  /// Asks the OS to switch who answers, through the backend choice the
  /// console first screen also uses (`GET`/`POST /v1/llmos/setup`,
  /// LlmOs.SetupApi). Returns null on success, else why not:
  /// `fixed` (the kernel command line chooses, or this image has no run-time
  /// choice), `no_upstream` (gateway wanted but no address is known; the
  /// console's /setup asks for it), or an error text.
  Future<String?> chooseBackend(String backend) async {
    try {
      final (code, setup) = await _json('GET', '/v1/llmos/setup');
      if (code == 404 || code == 501) return 'fixed';
      if (code != 200 || setup is! Map) return 'HTTP $code';
      if (setup['configured_by'] == 'cmdline') return 'fixed';
      final cur = setup['current'] is Map ? setup['current'] as Map : const {};
      final body = <String, Object?>{'backend': backend};
      if (backend == 'gateway') {
        if (cur['backend'] != 'gateway' || cur['upstream'] == null) return 'no_upstream';
        body['upstream'] = cur['upstream'];
        if (cur['model'] != null) body['model'] = cur['model'];
      }
      final (post, _) = await _json('POST', '/v1/llmos/setup', body);
      if (post == 409) return 'fixed';
      return post == 200 ? null : 'HTTP $post';
    } catch (e) {
      return '$e';
    }
  }

  /// Whether this machine asks for a language, and the one chosen (null:
  /// none yet), from GET /v1/llmos/setup (`lang`, docs/language.ko.md). Null
  /// when the API does not answer.
  Future<(bool, String?)?> language() async {
    try {
      final (code, setup) = await _json('GET', '/v1/llmos/setup');
      if (code == 404 || code == 501) return (false, null);
      if (code != 200 || setup is! Map) return null;
      final l = setup['lang'];
      return (setup.containsKey('lang'), l is String ? l : null);
    } catch (_) {
      return null;
    }
  }

  /// Saves the language of the screens alone, as [setTimeZone].
  Future<String?> setLanguage(String lang) => _set({'lang': lang});

  /// The chosen time zone (`current.tz`, null when none) and the machine's
  /// table (`timezones`) from GET /v1/llmos/setup (docs/timezone.ko.md).
  /// Null when the API does not answer.
  Future<(String?, List<Zone>)?> timeZones() async {
    try {
      final (code, setup) = await _json('GET', '/v1/llmos/setup');
      if (code != 200 || setup is! Map) return null;
      final cur = setup['current'] is Map ? setup['current'] as Map : const {};
      final zones = [
        if (setup['timezones'] is List)
          for (final j in setup['timezones'] as List) ?Zone.fromJson(j),
      ];
      // `current` is null before any backend choice (then no zone is
      // shown); with the backend fixed by the command line it carries the
      // zone chosen alone.
      return (cur['tz'] is String ? cur['tz'] as String : null, zones);
    } catch (_) {
      return null;
    }
  }

  /// Saves the time zone alone (`POST /v1/llmos/setup {"tz"}`), keeping the
  /// backend choice. Null on success, else why not.
  Future<String?> setTimeZone(String id) => _set({'tz': id});

  Future<String?> _set(Map<String, Object?> body) async {
    try {
      final (code, _) = await _json('POST', '/v1/llmos/setup', body);
      return code == 200 ? null : 'HTTP $code';
    } catch (e) {
      return '$e';
    }
  }

  /// The apps on this machine. Empty when there are none or the API is down.
  Future<List<AppInfo>> apps() async {
    try {
      final (code, body) = await _json('GET', '/v1/llmos/apps');
      if (code != 200 || body is! Map || body['data'] is! List) return const [];
      final list = body['data'] as List;
      final waits = list.any((a) => a is Map && a['state'] == 'failed') ? await _notAllowed() : const <String>{};
      return [
        for (final a in list)
          if (a is Map)
            AppInfo(
              id: '${a['id']}',
              name: '${a['name'] ?? a['id']}',
              state: '${a['state']}',
              screen: a['screen'] == true,
              waits: a['state'] == 'failed' && waits.contains('${a['id']}'),
            ),
      ];
    } catch (_) {
      return const [];
    }
  }

  /// The apps that ask to run unconfined and may not.
  Future<Set<String>> _notAllowed() async {
    final (code, body) = await _json('GET', '/v1/llmos/devices/grants');
    if (code != 200 || body is! Map || body['data'] is! List) return const {};
    return {
      for (final g in body['data'] as List)
        if (g is Map && g['permission'] == 'unconfined' && g['granted'] == false) '${g['app']}',
    };
  }

  /// Asks the OS to show an app's screen in place of this one. On success
  /// this process is told to quit; the home screen comes back when the app's
  /// screen exits. Returns null on success, else why not.
  Future<String?> openApp(String id) async {
    try {
      final (code, body) = await _json('POST', '/v1/llmos/apps/$id/open', const {});
      if (code == 200) return null;
      try {
        return ((body as Map)['error'] as Map)['message'].toString();
      } catch (_) {
        return 'HTTP $code';
      }
    } catch (e) {
      return '$e';
    }
  }

  Future<(int, Object?)> _json(String method, String path, [Object? body]) async {
    final req = await _open(method, path);
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.add(utf8.encode(jsonEncode(body)));
    }
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join();
    Object? data;
    try {
      data = jsonDecode(text);
    } catch (_) {}
    return (res.statusCode, data);
  }

  /// Streams one answer. Cancel with [cancel]; the server stops generating
  /// when the connection closes.
  Stream<Delta> chat(List<Map<String, String>> messages) async* {
    HttpClientResponse res;
    try {
      final req = await _open('POST', '/v1/chat/completions');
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
