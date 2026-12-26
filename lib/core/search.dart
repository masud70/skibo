import 'dart:typed_data';

const _from = 'àáâãäåāăąçćĉċčďđèéêëēĕėęěĝğġģĥħìíîïĩīĭįıĵķĺļľŀłñńņňòóôõöøōŏőŕŗřśŝşšșţťŧțùúûüũūŭůűųŵýÿŷźżž‘’“”';
const _to = 'aaaaaaaaacccccddeeeeeeeeegggghhiiiiiiiiijklllllnnnnooooooooorrrsssssttttuuuuuuuuuuwyyyzzz\'\'""';
final _plain = {for (var i = 0; i < _from.length; i++) _from.codeUnitAt(i): _to.codeUnitAt(i)};

/// [s] as it is compared in a search: "José’s" as "jose's". Always as long as
/// [s], so a place in one is the same place in the other.
String fold(String s) {
  var low = s.toLowerCase();
  if (low.length != s.length) {
    // Turkish İ becomes two characters. Those stay as they are.
    low = String.fromCharCodes([
      for (final c in s.codeUnits)
        if (String.fromCharCode(c).toLowerCase() case final l) l.length == 1 ? l.codeUnitAt(0) : c,
    ]);
  }
  Uint16List? out;
  for (var i = 0; i < low.length; i++) {
    final c = low.codeUnitAt(i);
    if (c < 0xC0) continue;
    if (_plain[c] case final p?) (out ??= Uint16List.fromList(low.codeUnits))[i] = p;
  }
  return out == null ? low : String.fromCharCodes(out);
}

/// Whether every word of [query] is in one of [names], in any order: "work
/// ana" finds "Ana (work)".
bool namesMatch(String query, Iterable<String> names) {
  final all = names.map(fold).join('\n');
  return fold(query).split(RegExp(r'\s+')).every(all.contains);
}

/// Where [find], already folded, is in [text]: start and end of each.
List<(int, int)> placesOf(String find, String text) {
  if (find.isEmpty) return const [];
  final t = fold(text), out = <(int, int)>[];
  for (var at = t.indexOf(find); at >= 0; at = t.indexOf(find, at + find.length)) {
    out.add((at, at + find.length));
  }
  return out;
}
