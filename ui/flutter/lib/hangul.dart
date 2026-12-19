// Dubeolsik (2-set) Hangul composition on a US keyboard.
//
// The framebuffer has no input method, so the app composes syllables itself:
// keys arrive as Latin characters (native/flutter_fb), and in Hangul mode
// each one is mapped to a jamo and folded into the syllable being typed.

const _keys = {
  'q': 'ㅂ', 'w': 'ㅈ', 'e': 'ㄷ', 'r': 'ㄱ', 't': 'ㅅ', 'y': 'ㅛ', 'u': 'ㅕ',
  'i': 'ㅑ', 'o': 'ㅐ', 'p': 'ㅔ', 'a': 'ㅁ', 's': 'ㄴ', 'd': 'ㅇ', 'f': 'ㄹ',
  'g': 'ㅎ', 'h': 'ㅗ', 'j': 'ㅓ', 'k': 'ㅏ', 'l': 'ㅣ', 'z': 'ㅋ', 'x': 'ㅌ',
  'c': 'ㅊ', 'v': 'ㅍ', 'b': 'ㅠ', 'n': 'ㅜ', 'm': 'ㅡ',
  'Q': 'ㅃ', 'W': 'ㅉ', 'E': 'ㄸ', 'R': 'ㄲ', 'T': 'ㅆ', 'O': 'ㅒ', 'P': 'ㅖ',
};

const _cho = 'ㄱㄲㄴㄷㄸㄹㅁㅂㅃㅅㅆㅇㅈㅉㅊㅋㅌㅍㅎ';
const _jung = 'ㅏㅐㅑㅒㅓㅔㅕㅖㅗㅘㅙㅚㅛㅜㅝㅞㅟㅠㅡㅢㅣ';
// Index 0 is "no final"; a space keeps the indices aligned.
const _jong = ' ㄱㄲㄳㄴㄵㄶㄷㄹㄺㄻㄼㄽㄾㄿㅀㅁㅂㅄㅅㅆㅇㅈㅊㅋㅌㅍㅎ';

const _vowelPairs = {
  'ㅗㅏ': 'ㅘ', 'ㅗㅐ': 'ㅙ', 'ㅗㅣ': 'ㅚ', 'ㅜㅓ': 'ㅝ', 'ㅜㅔ': 'ㅞ', 'ㅜㅣ': 'ㅟ', 'ㅡㅣ': 'ㅢ',
};
const _finalPairs = {
  'ㄱㅅ': 'ㄳ', 'ㄴㅈ': 'ㄵ', 'ㄴㅎ': 'ㄶ', 'ㄹㄱ': 'ㄺ', 'ㄹㅁ': 'ㄻ', 'ㄹㅂ': 'ㄼ',
  'ㄹㅅ': 'ㄽ', 'ㄹㅌ': 'ㄾ', 'ㄹㅍ': 'ㄿ', 'ㄹㅎ': 'ㅀ', 'ㅂㅅ': 'ㅄ',
};

String? _split(Map<String, String> pairs, String compound, int part) {
  for (final e in pairs.entries) {
    if (e.value == compound) return e.key[part];
  }
  return null;
}

bool _isVowel(String j) => _jung.contains(j);

/// Mapped jamo for a Latin key in Hangul mode, or null (digits, punctuation).
String? jamoFor(String key) => _keys[key] ?? _keys[key.toLowerCase()];

class HangulComposer {
  String _c = '', _v = '', _t = '';

  bool get composing => _c.isNotEmpty || _v.isNotEmpty;

  /// The syllable (or lone jamo) being typed.
  String get preedit {
    if (_c.isNotEmpty && _v.isNotEmpty) {
      final c = _cho.indexOf(_c), v = _jung.indexOf(_v);
      final t = _t.isEmpty ? 0 : _jong.indexOf(_t);
      return String.fromCharCode(0xAC00 + (c * 21 + v) * 28 + t);
    }
    return _c + _v;
  }

  /// Ends composition; returns the finished text.
  String commit() {
    final s = preedit;
    _c = _v = _t = '';
    return s;
  }

  /// Feeds one jamo; returns text that became final (possibly empty).
  String input(String j) {
    if (_isVowel(j)) {
      if (_t.isNotEmpty) {
        // The final consonant moves to the next syllable.
        final keep = _split(_finalPairs, _t, 0);
        final move = keep != null ? _split(_finalPairs, _t, 1)! : _t;
        _t = keep ?? '';
        final done = commit();
        _c = move;
        _v = j;
        return done;
      }
      if (_v.isNotEmpty) {
        final pair = _vowelPairs[_v + j];
        if (pair != null) {
          _v = pair;
          return '';
        }
        final done = commit();
        _v = j;
        return done;
      }
      _v = j;
      return '';
    }
    // consonant
    if (_c.isNotEmpty && _v.isNotEmpty) {
      if (_t.isEmpty && _jong.contains(j) && j != ' ') {
        _t = j;
        return '';
      }
      final pair = _finalPairs[_t + j];
      if (_t.isNotEmpty && pair != null) {
        _t = pair;
        return '';
      }
    }
    final done = commit();
    _c = j;
    return done;
  }

  /// Removes the last jamo. False when nothing was being composed.
  bool backspace() {
    if (_t.isNotEmpty) {
      _t = _split(_finalPairs, _t, 0) ?? '';
    } else if (_v.isNotEmpty) {
      _v = _split(_vowelPairs, _v, 0) ?? '';
    } else if (_c.isNotEmpty) {
      _c = '';
    } else {
      return false;
    }
    return true;
  }
}
