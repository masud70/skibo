import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'bytes.dart';
import 'crypto.dart';
import 'host.dart';
import 'mail.dart';
import 'times.dart';

/// The user's own Google Drive, as far as the mailbox needs it. The app signs
/// in and talks to Google.
abstract interface class LinkDrive {
  /// Makes a file that anyone who knows its ID can read.
  Future<String> create(String name, Uint8List data);

  /// Puts [data] in place of what the file holds. False: the file is gone.
  Future<bool> update(String id, Uint8List data);

  /// Reads a contact's file, without signing in. Null if there is none.
  Future<Uint8List?> read(String id);

  Future<void> remove(String id);
}

class _File {
  final String id;

  /// They said that they know it.
  bool known;
  DateTime? written;
  String? page;
  Set<String> ids = {};
  bool writing = false;
  bool legacy = false;
  _File(this.id, {this.known = false});
}

/// Mail by Google Drive: at once on a network where the phone book does not
/// work, and otherwise once something has been waiting for two minutes.
///
/// Each contact has one stable address file pointing to a disposable
/// encrypted page. Only the pointer is updated in place, so old message
/// bodies do not accumulate as revisions of the shared address file. They hear of the file while we are linked, and read it without signing
/// in. So they need no Google account to get my mail, only to answer the
/// same way.
class DriveBox {
  final LinkHost host;
  final Mail mail;
  final LinkTimes t;

  /// Null: this device cannot reach Drive at all.
  LinkDrive? drive;
  bool _on = false;
  bool Function(String id) linked = (_) => false;
  bool Function(String id, Map<String, dynamic> m) send = (_, _) => false;
  void Function(String msg)? log;

  final _mine = <String, _File>{};
  final _theirs = <String, String>{};
  final _hot = <String, DateTime>{}; // mail went this way lately
  final _read = <String, DateTime>{};
  final _last = <String, String>{}; // what lay there
  final _making = <String>{};
  final _obsolete = <String>{};
  bool _deleting = false;
  final _missing = <String, int>{};
  DateTime? _round, _troubled;
  num _pause = 0;
  bool _stopped = false;

  DriveBox({required this.host, required this.mail, required this.t}) {
    mail.toDrive = write;
    mail.driveChanged = _changed;
  }

  void stop() => _stopped = true;

  Future<void> start() async {
    final saved = await host.loadDoc('drive');
    if (saved is! Map) return;
    (saved['mine'] as Map? ?? const {}).forEach((id, f) {
      if (f is! List || f.length < 2 || f[0] is! String) return;
      final entry = _mine['$id'] = _File(f[0] as String, known: f[1] == true);
      if (f.length >= 5) {
        entry.page = f[2] as String?;
        entry.ids = Set<String>.from(f[3] as List);
        entry.written = DateTime.fromMillisecondsSinceEpoch(f[4] as int);
      } else {
        entry.legacy = true;
      }
    });
    if (_on) _obsolete.addAll((saved['obsolete'] as List? ?? []).whereType<String>());
    if (!_on) _mine.clear(); // turned off: those files are gone
    (saved['theirs'] as Map? ?? const {}).forEach((id, f) => f is String ? _theirs['$id'] = f : null);
  }

  Future<void> _save() => host.saveDoc('drive', {
    'mine': {
      for (final e in _mine.entries)
        e.key: [
          e.value.id,
          e.value.known,
          if (!e.value.legacy) ...[e.value.page, e.value.ids.toList(), e.value.written?.millisecondsSinceEpoch ?? 0],
        ],
    },
    'theirs': _theirs,
    'obsolete': _obsolete.toList(),
  });

  /// [on]: my mail may lie in my Drive. Without it, contacts' files are
  /// still read.
  void use(LinkDrive? drive, {required bool on}) {
    this.drive = drive;
    _pause = 0; // the user may just have signed in again
    _switch(on);
  }

  bool get on => _on;
  void _switch(bool v) {
    if (v == _on) return;
    _on = v;
    for (final p in host.peers) {
      if (!linked(p.id)) continue;
      v ? up(p.id) : send(p.id, const {'k': 'drive', 'f': ''});
    }
    if (v) return;
    // The app removes the files. Contacts who do not hear of it now notice
    // that there is nothing to read any more.
    _mine.clear();
    _obsolete.clear();
    unawaited(_save());
  }

  /// This contact can get my mail from Drive.
  bool ready(String id) => _wants(id) && drive != null && (_mine[id]?.known ?? false);

  /// Contacts whose files I know: for the settings.
  int get files => _mine.length;

  /// This contact was deleted or blocked: my file for them goes. Where theirs
  /// is stays known for someone who is only blocked.
  void forget(String id) {
    _last.remove(id);
    _hot.remove(id);
    _read.remove(id);
    final f = _mine.remove(id), gone = host.peer(id) == null && _theirs.remove(id) != null;
    if (f != null) {
      _obsolete.add(f.id);
      if (f.page != null) _obsolete.add(f.page!);
      unawaited(_purge());
    }
    if (f != null || gone) unawaited(_save());
  }

  /// Google could not be reached, or said no: longer pauses each time.
  bool get _resting => _pause > 0 && t.within(_troubled, _pause);
  void _trouble(String what) {
    _troubled = DateTime.now();
    _pause = min(3600, max(60, _pause * 2));
    log?.call(what);
  }

  bool _wants(String id) => _on && _trusted(id);

  bool _trusted(String id) {
    final p = host.peer(id);
    return !_stopped && p != null && !p.blocked && p.known;
  }

  /// A link came up: tell them where my mail for them will be. Every time,
  /// as they may have lost it.
  void up(String id) {
    if (!_wants(id)) return;
    final f = _mine[id];
    if (f != null) {
      send(id, {'k': 'drive', 'f': f.id});
      _changed(id);
    } else if (drive != null && !_resting && _making.add(id)) {
      // Many links can come up at once: one file after another.
      _line = _line.then((_) => _make(id));
    }
  }

  Future<void> _line = Future.value();

  Future<void> _make(String id) async {
    try {
      if (!_wants(id) || !linked(id) || _mine.containsKey(id) || _resting) return;
      final d = drive!;
      final f = await d.create('skibo-${newId(6)}', Uint8List(0));
      _pause = 0;
      if (!_wants(id) || d != drive) return unawaited(d.remove(f).catchError((_) {}));
      _mine[id] = _File(f);
      await _save();
      if (_wants(id) && _mine[id]?.id == f && linked(id)) send(id, {'k': 'drive', 'f': f});
    } catch (e) {
      _trouble('Drive: no file made: $e');
    } finally {
      _making.remove(id);
    }
  }

  /// 'drive' messages over a link. True if it was one.
  Future<bool> onLink(String from, Map<String, dynamic> m) async {
    if (!_trusted(from)) return m['k'] == 'drive' || m['k'] == 'drive-ok';
    final f = m['f'];
    switch (m['k']) {
      case 'drive':
        if (f is! String || (f.isNotEmpty && !_fits.hasMatch(f))) return true;
        if (f != (_theirs[from] ?? '')) {
          f.isEmpty ? _theirs.remove(from) : _theirs[from] = f;
          _missing.remove(from);
          _last.remove(from);
          await _save();
        }
        send(from, {'k': 'drive-ok', 'f': f});
        return true;
      case 'drive-ok':
        final mine = _mine[from];
        if (mine != null && f == mine.id && !mine.known) {
          mine.known = true;
          await _save();
        }
        return true;
    }
    return false;
  }

  static final _fits = RegExp(r'^[A-Za-z0-9_-]{10,80}$');

  static const _prefix = 'skibo-page/2/';

  // Only delete IDs returned by create() on this account. A peer-supplied
  // pointer can cause a public read, never a deletion.
  Future<void> _purge() async {
    final d = drive;
    if (!_on || d == null || _deleting || _resting || _obsolete.isEmpty) return;
    _deleting = true;
    try {
      for (final id in _obsolete.toList()) {
        if (!_on || _stopped || drive != d) break;
        await d.remove(id);
        _obsolete.remove(id);
        await _save();
      }
    } catch (_) {
      _trouble('Drive: will retry mailbox cleanup');
    } finally {
      _deleting = false;
    }
  }

  bool _stale(String to, _File f) =>
      f.legacy ||
      (f.page != null &&
          (f.ids.isEmpty ? linked(to) || !t.within(f.written, 86400) : f.ids.any((id) => !mail.pending(to, id))));

  void _changed(String to) {
    final f = _mine[to];
    if (f == null || !ready(to) || f.writing || _resting || !_stale(to, f)) return;
    unawaited(_replace(to, f, refresh: true));
  }

  Future<bool> write(String to, Uint8List page, [Set<String> ids = const {}]) async {
    final d = drive, f = _mine[to];
    if (d == null || f == null || !ready(to) || _resting) return false;
    if (f.written case final at? when t.within(at, 5)) {
      await Future<void>.delayed(t.s(5) - DateTime.now().difference(at));
      if (!ready(to) || _mine[to] != f || d != drive || linked(to)) return false;
    }
    if (f.writing) return false;
    return _replace(to, f, next: (page, ids));
  }

  Future<bool> _replace(String to, _File f, {bool refresh = false, (Uint8List, Set<String>)? next}) async {
    final d = drive!;
    bool active() => ready(to) && _mine[to] == f && d == drive;
    f.writing = true;
    String? made;
    try {
      final (page, ids) = refresh || next!.$2.any((id) => !mail.pending(to, id))
          ? await mail.drivePage(to, only: refresh ? (f.legacy ? null : f.ids) : next!.$2)
          : next;
      if (!active()) return false;
      if (page.isNotEmpty) {
        made = await d.create('skibo-page-${newId(6)}', page);
        if (!active()) return false;
      }
      final pointer = made == null ? Uint8List(0) : utf8b('$_prefix$made');
      final updated = await d.update(f.id, pointer);
      if (!active()) return false;
      if (f.page != null) _obsolete.add(f.page!);
      if (!updated) {
        _mine.remove(to);
        await _save();
        return false;
      }
      f
        ..written = DateTime.now()
        ..legacy = false
        ..page = made
        ..ids = ids;
      made = null;
      _pause = 0;
      await _save();
      _hot[to] = DateTime.now();
      return page.isNotEmpty;
    } catch (_) {
      _trouble('Drive: will retry mailbox update');
      return false;
    } finally {
      f.writing = false;
      if (made != null) {
        if (active()) {
          _obsolete.add(made);
          await _save();
        } else {
          await d.remove(made).catchError((_) {});
        }
      }
      unawaited(_purge());
      // A receipt can arrive while create/update is in flight.
      _changed(to);
    }
  }

  /// Looks into contacts' files, a few at a time: the ones I wrote with
  /// last, and in turn the others.
  Future<void> tick({required bool foreground, required bool wifi}) async {
    final d = drive;
    if (d == null || _stopped) return;
    // Files that could not be made when the link came up.
    if (_on && !_resting) {
      unawaited(_purge());
      for (final id in _mine.keys.toList()) {
        _changed(id);
      }
      for (final p in host.peers) {
        if (!_mine.containsKey(p.id) && linked(p.id)) up(p.id);
      }
    }
    if (_theirs.isEmpty) return;
    final all = [
      for (final id in _theirs.keys)
        if (host.peer(id) case final p? when p.known && !p.blocked && !linked(id)) p,
    ]..sort((a, b) => b.lastActive - a.lastActive);
    final due = [
      for (final p in all)
        if (t.within(_hot[p.id], 300) && !t.within(_read[p.id], foreground ? 10 : 120)) p.id,
    ];
    if (!t.within(_round, (foreground ? 120 : 900) * (wifi ? 1 : 2))) {
      _round = DateTime.now();
      final rest = [
            for (final p in all)
              if (!due.contains(p.id)) p.id,
          ],
          first = rest.take(4).toList();
      final longest = rest.skip(4).toList()
        ..sort((a, b) => (_read[a] ?? DateTime(0)).compareTo(_read[b] ?? DateTime(0)));
      due.addAll([...first, ...longest.take(4)]);
    }
    await Future.wait([for (final id in due.take(12)) check(id)]);
  }

  /// Looks into one contact's file. True if there was something new.
  Future<bool> check(String id) async {
    final d = drive, f = _theirs[id];
    if (d == null || f == null || !_trusted(id)) return false;
    _read[id] = DateTime.now();
    try {
      var page = await d.read(f);
      if (!_trusted(id) || _theirs[id] != f || d != drive) return false;
      if (page == null && (_missing[id] = (_missing[id] ?? 0) + 1) >= 5) {
        // They turned it off, or removed the file.
        _missing.remove(id);
        _theirs.remove(id);
        await _save();
      }
      if (page == null || _stopped) return false;
      _missing.remove(id);
      if (page.isEmpty) return false;
      if (page.length <= _prefix.length + 80 && String.fromCharCodes(page).startsWith(_prefix)) {
        final idOfPage = String.fromCharCodes(page).substring(_prefix.length);
        if (!_fits.hasMatch(idOfPage)) return false;
        page = await d.read(idOfPage);
        if (page == null || !_trusted(id) || _theirs[id] != f || d != drive) return false;
      }
      final name = b64(Crypto.sha256(page).sublist(0, 9));
      if (_last[id] == name) return false;
      if (!await mail.onBlob(page, from: id)) return false;
      _last[id] = name;
      _hot[id] = DateTime.now();
      return true;
    } catch (_) {
      return false; // no way to Drive from here just now
    }
  }
}
