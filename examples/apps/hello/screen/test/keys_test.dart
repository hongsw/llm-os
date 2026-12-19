import 'package:flutter_test/flutter_test.dart';
import 'package:hello_screen/main.dart';

void main() {
  testWidgets('typing, picking a follow-up and the key handling', (tester) async {
    await tester.pumpWidget(HelloScreen(api: HelloApi('http://127.0.0.1:9')));
    final s = tester.state<HelloScreenState>(find.byType(HelloScreen));
    s.onKey('c:', 'h');
    s.onKey('c:', 'i');
    expect(s.line, 'hi');
    s.onKey('k:', 'Backspace');
    expect(s.line, 'h');
    // No turn yet: Up/Down have nothing to pick.
    s.onKey('k:', 'Down');
    expect(s.pick, -1);
    s.turns.add(Turn('q')..followups = ['a', 'b']);
    s.onKey('k:', 'Down');
    expect(s.pick, 0);
    s.onKey('k:', 'Up');
    expect(s.pick, 1);
    s.onKey('k:', 'Down');
    expect(s.pick, -1);
  });
}
