import 'package:flutter_test/flutter_test.dart';
import 'package:llmos_ui/api_key.dart';

void main() {
  test('the line from the BEAM', () {
    final disk = KeyCard.parse('k7mq-3xwd-9rta-hn5e disk')!;
    expect(disk.key, 'k7mq-3xwd-9rta-hn5e');
    expect(disk.onDisk, isTrue);
    expect(KeyCard.parse('k7mq-3xwd-9rta-hn5e memory')!.onDisk, isFalse);
    expect(KeyCard.parse('')!.key, isNull);
    expect(KeyCard.parse('k7mq-3xwd-9rta-hn5e'), isNull);
    expect(KeyCard.parse('k7mq-3xwd-9rta-hn5e elsewhere'), isNull);
  });

  test('/key and /key new, nothing else', () {
    expect(keyCommand('/key'), KeyCommand.show);
    expect(keyCommand(' /key  new '), KeyCommand.renew);
    expect(keyCommand('/keys'), isNull);
    expect(keyCommand('/key old'), isNull);
    expect(keyCommand('what is /key'), isNull);
  });
}
