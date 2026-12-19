import 'package:flutter_test/flutter_test.dart';
import 'package:llmos_ui/hangul.dart';

String type(String keys) {
  final ime = HangulComposer();
  var out = '';
  for (final k in keys.split('')) {
    final j = jamoFor(k);
    out += j == null ? ime.commit() + k : ime.input(j);
  }
  return out + ime.commit();
}

void main() {
  test('syllables', () {
    expect(type('dkssudgktpdy'), '안녕하세요');
    expect(type('gksrmf'), '한글');
    expect(type('dhkd'), '왕');
    expect(type('rkqt'), '값');
    expect(type('rkqtdl'), '값이');
    expect(type('dlfrdj'), '읽어');
    expect(type('Tkd'), '쌍');
    expect(type('rk rk'), '가 가');
    expect(type('k'), 'ㅏ');
  });

  test('backspace removes one jamo', () {
    final ime = HangulComposer();
    for (final k in 'rkqt'.split('')) {
      ime.input(jamoFor(k)!);
    }
    expect(ime.preedit, '값');
    ime.backspace();
    expect(ime.preedit, '갑');
    ime.backspace();
    expect(ime.preedit, '가');
    ime.backspace();
    expect(ime.preedit, 'ㄱ');
    ime.backspace();
    expect(ime.composing, false);
    expect(ime.backspace(), false);
  });
}
