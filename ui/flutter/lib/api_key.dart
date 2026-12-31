// The network API key the machine made itself (docs/first-boot-key.ko.md 4절).
// It comes from the BEAM on this process's stdin (`a:` lines, through
// native/flutter_fb), not over HTTP, where every app could read it.
import 'dart:io';

class KeyCard {
  const KeyCard(this.key, {required this.onDisk});

  /// Null: the machine could not make one.
  final String? key;

  /// Kept on the data disk; else it changes when the machine is switched off.
  final bool onDisk;

  /// What follows `a:` on the line: `<key> disk`, `<key> memory` or nothing.
  /// Null for anything else.
  static KeyCard? parse(String v) {
    final w = v.trim().split(' ').where((s) => s.isNotEmpty).toList();
    if (w.isEmpty) return const KeyCard(null, onDisk: false);
    if (w.length != 2 || (w[1] != 'disk' && w[1] != 'memory')) return null;
    return KeyCard(w[0], onDisk: w[1] == 'disk');
  }
}

/// `/key` and `/key new` typed in the chat; null for any other line.
enum KeyCommand { show, renew }

KeyCommand? keyCommand(String line) => switch (line.trim().split(RegExp(r'\s+'))) {
      ['/key'] => KeyCommand.show,
      ['/key', 'new'] => KeyCommand.renew,
      _ => null,
    };

/// A line whose first word is a slash and letters only, and no command here: a
/// mistyped one (`/kye`), or one of the text console (`/setup`). `/etc/hosts`
/// and `/usr는` are no such words.
bool unknownCommand(String line) =>
    keyCommand(line) == null && RegExp(r'^/[A-Za-z]+(\s|$)').hasMatch(line.trim());

/// Asks the BEAM, which reads this process's stdout line by line
/// (LlmOs.Display). It answers with an `a:` line, or not at all.
void requestKey({bool renew = false}) => stdout.writeln(renew ? 'llmos-req:key new' : 'llmos-req:key');

/// Where a browser finds this machine's chat page.
Future<List<String>> pageAddresses() async {
  var port = '8080';
  try {
    final m = RegExp(r'(?:^|\s)llmos\.port=(\d+)').firstMatch(File('/proc/cmdline').readAsStringSync());
    if (m != null) port = m[1]!;
  } catch (_) {}
  try {
    final found = [
      for (final i in await NetworkInterface.list(type: InternetAddressType.IPv4))
        for (final a in i.addresses) 'http://${a.address}:$port/',
    ];
    if (found.isNotEmpty) return found;
  } catch (_) {}
  return ['http://<IP>:$port/'];
}
