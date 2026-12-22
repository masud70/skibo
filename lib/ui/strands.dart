import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import '../core/node.dart';
import 'photos.dart';
import 'widgets.dart';

/// Backgrounds for text strands. A strand stores the index, so keep the order.
const kStrandColors = [
  [Color(0xFF1F5C99), Color(0xFF0B1530)], // midnight
  [Color(0xFF3FA9E8), Color(0xFF1B4F9C)], // clear sky
  [Color(0xFFFF7A59), Color(0xFFC9381B)], // coral, the dot
  [Color(0xFF7C5CFF), Color(0xFF4526B8)],
  [Color(0xFFE5486A), Color(0xFF9E1A3E)],
  [Color(0xFFF59E0B), Color(0xFFD9480F)],
  [Color(0xFF2B2F36), Color(0xFF111316)],
  [Color(0xFFEC4899), Color(0xFFF97316)],
];

LinearGradient strandGradient(int bg) => LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: kStrandColors[bg.clamp(0, kStrandColors.length - 1)],
    );

/// Strands: a photo or a few words shared with all your contacts for 24
/// hours. They go from phone to phone like messages: no server holds them.
class StrandsTab extends StatelessWidget {
  final AppState app;
  const StrandsTab({super.key, required this.app});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([app, app.changes]),
        builder: (context, _) {
          final node = app.node;
          final cs = Theme.of(context).colorScheme;
          final t = Theme.of(context).textTheme;
          final owners = node.strandOwners;
          bool fresh(String o) => node.strandsOf(o).any((s) => !node.strandSeen(o, s.id));
          final unseen = owners.where(fresh).toList(), seen = owners.where((o) => !fresh(o)).toList();
          return Scaffold(
            appBar: AppBar(title: const Text('Strands', style: TextStyle(fontWeight: FontWeight.w800))),
            body: ListView(padding: const EdgeInsets.only(bottom: 160), children: [
              _Mine(app: app),
              if (owners.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 40, 24, 0),
                  child: Column(children: [
                    Icon(Icons.web_stories_outlined, size: 44, color: cs.outline),
                    const SizedBox(height: 14),
                    Text('Nothing new from your contacts', style: t.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
                    const SizedBox(height: 6),
                    Text('When they share a strand, it shows up here for 24 hours.',
                        textAlign: TextAlign.center, style: t.bodyMedium?.copyWith(color: cs.onSurfaceVariant)),
                  ]),
                ),
              if (unseen.isNotEmpty) ...[
                const _Header('New'),
                for (final o in unseen) _OwnerTile(app: app, owner: o, all: [...unseen, ...seen]),
              ],
              if (seen.isNotEmpty) ...[
                const _Header('Seen'),
                for (final o in seen) _OwnerTile(app: app, owner: o, all: [...unseen, ...seen]),
              ],
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 28, 24, 0),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Icon(Icons.lock_outline, size: 16, color: cs.onSurfaceVariant),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text('Strands go straight to your contacts’ phones and disappear after 24 hours. '
                        'A contact gets yours when their phone and yours are both online.',
                        style: t.bodySmall?.copyWith(color: cs.onSurfaceVariant)),
                  ),
                ]),
              ),
            ]),
            floatingActionButton: Column(mainAxisSize: MainAxisSize.min, children: [
              FloatingActionButton.small(
                heroTag: 'strand-text',
                tooltip: 'Write a strand',
                backgroundColor: cs.secondaryContainer,
                foregroundColor: cs.onSecondaryContainer,
                onPressed: () => writeStrand(context, app),
                child: const Icon(Icons.edit_outlined),
              ),
              const SizedBox(height: 14),
              FloatingActionButton(
                heroTag: 'strand-photo',
                tooltip: 'Share a photo',
                onPressed: () => photoStrand(context, app),
                child: const Icon(Icons.photo_camera_outlined),
              ),
            ]),
          );
        },
      );
}

Future<void> writeStrand(BuildContext context, AppState app) =>
    Navigator.of(context).push(MaterialPageRoute(fullscreenDialog: true, builder: (_) => TextStrandScreen(app: app)));

Future<void> photoStrand(BuildContext context, AppState app) async {
  final from = await askPhotoSource(context, title: 'Share a photo');
  if (from == null || !context.mounted) return;
  final image = await pickPhoto(context, from, maxSide: 1440, quality: 78);
  if (image == null || !context.mounted) return;
  await Navigator.of(context)
      .push(MaterialPageRoute(fullscreenDialog: true, builder: (_) => PhotoStrandScreen(app: app, image: image)));
}

class _Header extends StatelessWidget {
  final String text;
  const _Header(this.text);
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 4),
        child: Text(text,
            style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w700, fontSize: 14)),
      );
}

class _Mine extends StatelessWidget {
  final AppState app;
  const _Mine({required this.app});

  @override
  Widget build(BuildContext context) {
    final node = app.node, me = node.me!;
    final cs = Theme.of(context).colorScheme;
    final mine = node.strandsOf('');
    final views = {for (final s in mine) ...node.viewersOf(s.id)}.length;
    return ListTile(
      contentPadding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
      leading: SizedBox(
        width: 58,
        height: 58,
        child: Stack(clipBehavior: Clip.none, children: [
          Avatar(name: me.name, seed: me.id, photo: node.myPhoto, size: 58,
              ring: mine.isEmpty ? StrandRing.none : StrandRing.seen),
          if (mine.isEmpty)
            Positioned(
              right: -2,
              bottom: -2,
              child: Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(color: cs.primary, shape: BoxShape.circle,
                    border: Border.all(color: cs.surface, width: 2.5)),
                child: Icon(Icons.add, size: 16, color: cs.onPrimary),
              ),
            ),
        ]),
      ),
      title: const Text('My strand', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 17)),
      subtitle: Text(mine.isEmpty
          ? 'Share a photo or a few words for 24 hours'
          : '${mine.length == 1 ? '1 update' : '${mine.length} updates'} · ${ago(mine.last.ts)}'
              '${views > 0 ? ' · seen by $views' : ''}'),
      trailing: mine.isEmpty
          ? null
          : IconButton(
              tooltip: 'Add to my strand',
              icon: const Icon(Icons.add_circle_outline),
              onPressed: () => photoStrand(context, app),
            ),
      onTap: () => mine.isEmpty
          ? photoStrand(context, app)
          : Navigator.of(context).push(MaterialPageRoute(builder: (_) => StrandViewer(app: app, owners: const ['']))),
    );
  }
}

class _OwnerTile extends StatelessWidget {
  final AppState app;
  final String owner;
  final List<String> all;
  const _OwnerTile({required this.app, required this.owner, required this.all});

  @override
  Widget build(BuildContext context) {
    final node = app.node;
    final c = node.contacts[owner];
    if (c == null) return const SizedBox.shrink();
    final list = node.strandsOf(owner);
    final fresh = list.any((s) => !node.strandSeen(owner, s.id));
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Avatar(name: c.name, seed: c.id, photo: node.photos[c.id], size: 54,
          ring: fresh ? StrandRing.fresh : StrandRing.seen),
      title: Text(c.name, style: const TextStyle(fontWeight: FontWeight.w600)),
      subtitle: Text('${list.length == 1 ? '1 update' : '${list.length} updates'} · ${ago(list.last.ts)}'),
      onTap: () => Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => StrandViewer(app: app, owners: all, start: all.indexOf(owner)))),
    );
  }
}

// --------------------------------------------------------------- composing

class TextStrandScreen extends StatefulWidget {
  final AppState app;
  const TextStrandScreen({super.key, required this.app});
  @override
  State<TextStrandScreen> createState() => _TextStrandScreenState();
}

class _TextStrandScreenState extends State<TextStrandScreen> {
  final _text = TextEditingController();
  int _bg = 0;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _text.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _share() async {
    if (_text.text.trim().isEmpty || _busy) return;
    setState(() => _busy = true);
    await widget.app.postStrand(kind: 'text', text: _text.text, bg: _bg);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        resizeToAvoidBottomInset: true,
        body: AnimatedContainer(
          duration: const Duration(milliseconds: 250),
          decoration: BoxDecoration(gradient: strandGradient(_bg)),
          child: SafeArea(
            child: Column(children: [
              Row(children: [
                IconButton(
                  tooltip: 'Close',
                  icon: const Icon(Icons.close, color: Colors.white),
                  onPressed: () => Navigator.of(context).pop(),
                ),
                const Spacer(),
                IconButton(
                  tooltip: 'Change colour',
                  icon: const Icon(Icons.palette_outlined, color: Colors.white),
                  onPressed: () => setState(() => _bg = (_bg + 1) % kStrandColors.length),
                ),
              ]),
              Expanded(
                child: Center(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 28),
                    child: TextField(
                      controller: _text,
                      autofocus: true,
                      maxLength: 700,
                      maxLines: null,
                      textAlign: TextAlign.center,
                      textCapitalization: TextCapitalization.sentences,
                      cursorColor: Colors.white,
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: _text.text.length > 160 ? 22 : 30,
                          fontWeight: FontWeight.w700,
                          height: 1.25),
                      decoration: const InputDecoration(
                        hintText: 'Type a strand',
                        hintStyle: TextStyle(color: Colors.white60),
                        filled: false,
                        border: InputBorder.none,
                        counterText: '',
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
                child: Row(children: [
                  const Expanded(
                    child: Text('Your contacts see this for 24 hours',
                        style: TextStyle(color: Colors.white70, fontSize: 13)),
                  ),
                  FloatingActionButton(
                    heroTag: null,
                    tooltip: 'Share',
                    backgroundColor: Colors.white,
                    foregroundColor: Colors.black87,
                    onPressed: _text.text.trim().isEmpty || _busy ? null : _share,
                    child: const Icon(Icons.send_rounded),
                  ),
                ]),
              ),
            ]),
          ),
        ),
      );
}

class PhotoStrandScreen extends StatefulWidget {
  final AppState app;
  final Uint8List image;
  const PhotoStrandScreen({super.key, required this.app, required this.image});
  @override
  State<PhotoStrandScreen> createState() => _PhotoStrandScreenState();
}

class _PhotoStrandScreenState extends State<PhotoStrandScreen> {
  final _caption = TextEditingController();
  bool _busy = false;

  @override
  void dispose() {
    _caption.dispose();
    super.dispose();
  }

  Future<void> _share() async {
    if (_busy) return;
    setState(() => _busy = true);
    await widget.app.postStrand(kind: 'photo', text: _caption.text, image: widget.image);
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Column(children: [
            Row(children: [
              IconButton(
                tooltip: 'Close',
                icon: const Icon(Icons.close, color: Colors.white),
                onPressed: () => Navigator.of(context).pop(),
              ),
            ]),
            Expanded(child: Center(child: Image.memory(widget.image, fit: BoxFit.contain))),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
              child: Row(children: [
                Expanded(
                  child: TextField(
                    controller: _caption,
                    maxLength: 300,
                    minLines: 1,
                    maxLines: 3,
                    textCapitalization: TextCapitalization.sentences,
                    style: const TextStyle(color: Colors.white),
                    decoration: InputDecoration(
                      hintText: 'Add a caption',
                      hintStyle: const TextStyle(color: Colors.white54),
                      fillColor: Colors.white.withValues(alpha: 0.14),
                      counterText: '',
                      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FloatingActionButton(
                  heroTag: null,
                  tooltip: 'Share',
                  onPressed: _busy ? null : _share,
                  child: const Icon(Icons.send_rounded),
                ),
              ]),
            ),
          ]),
        ),
      );
}

// ----------------------------------------------------------------- viewing

/// Plays strands full screen, one owner after another ('' is me). Tap the
/// right side for the next, the left for the one before; hold to pause;
/// swipe down to close.
class StrandViewer extends StatefulWidget {
  final AppState app;
  final List<String> owners;
  final int start;
  const StrandViewer({super.key, required this.app, required this.owners, this.start = 0});
  @override
  State<StrandViewer> createState() => _StrandViewerState();
}

class _StrandViewerState extends State<StrandViewer> with SingleTickerProviderStateMixin {
  late final _clock = AnimationController(vsync: this, duration: const Duration(seconds: 6))
    ..addStatusListener((s) {
      if (s == AnimationStatus.completed) _step(1);
    });
  late int _o = widget.start.clamp(0, widget.owners.length - 1);
  int _i = 0;
  Future<Uint8List?>? _image;
  StreamSubscription<KEvent>? _sub;
  bool _held = false;

  SkiboNode get node => widget.app.node;
  String get _owner => widget.owners[_o];
  List<Strand> get _list => node.strandsOf(_owner);

  @override
  void initState() {
    super.initState();
    // Start at the first one not seen yet.
    final first = _list.indexWhere((s) => !node.strandSeen(_owner, s.id));
    _i = first < 0 ? 0 : first;
    _sub = node.events.listen((e) {
      if (e.type == 'strands' && (e.cid == _owner || e.cid == '') && mounted) {
        if (_list.isEmpty) {
          Navigator.of(context).maybePop();
          return;
        }
        _i = _i.clamp(0, _list.length - 1);
        _show(restart: false);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _show());
  }

  @override
  void dispose() {
    _sub?.cancel();
    _clock.dispose();
    super.dispose();
  }

  void _show({bool restart = true}) {
    if (!mounted) return;
    final list = _list;
    if (list.isEmpty) {
      Navigator.of(context).maybePop();
      return;
    }
    final s = list[_i];
    setState(() => _image = s.kind == 'photo' ? node.strandImage(_owner, s.id) : null);
    unawaited(widget.app.viewStrand(_owner, s.id));
    if (restart) _clock.forward(from: 0);
    // A photo still on its way waits; the clock starts once it is here.
    final img = _image;
    if (img != null) {
      _clock.stop();
      img.then((b) {
        if (mounted && b != null && !_held && _list.isNotEmpty && _list[_i].id == s.id) _clock.forward();
      });
    } else if (!restart && !_held) {
      _clock.forward();
    }
  }

  void _step(int d) {
    final next = _i + d;
    if (next >= 0 && next < _list.length) {
      _i = next;
      _show();
      return;
    }
    final o = _o + d;
    if (d > 0 && o < widget.owners.length && node.strandsOf(widget.owners[o]).isNotEmpty) {
      _o = o;
      _i = 0;
      _show();
    } else if (d < 0 && o >= 0 && node.strandsOf(widget.owners[o]).isNotEmpty) {
      _o = o;
      _i = node.strandsOf(widget.owners[o]).length - 1;
      _show();
    } else if (d > 0) {
      Navigator.of(context).maybePop();
    } else {
      _clock.forward(from: 0);
    }
  }

  void _hold(bool on) {
    _held = on;
    on ? _clock.stop() : _clock.forward();
  }

  @override
  Widget build(BuildContext context) {
    final list = _list;
    if (list.isEmpty) return const Scaffold(backgroundColor: Colors.black);
    final s = list[_i.clamp(0, list.length - 1)];
    final mine = _owner.isEmpty;
    final me = node.me!;
    final c = node.contacts[_owner];
    final name = mine ? 'My strand' : c?.name ?? '';
    final width = MediaQuery.sizeOf(context).width;
    return Scaffold(
      backgroundColor: Colors.black,
      body: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapUp: (d) => _step(d.localPosition.dx < width / 3 ? -1 : 1),
        onLongPressStart: (_) => _hold(true),
        onLongPressEnd: (_) => _hold(false),
        onVerticalDragEnd: (d) {
          if ((d.primaryVelocity ?? 0) > 300) Navigator.of(context).maybePop();
        },
        child: Stack(fit: StackFit.expand, children: [
          if (s.kind == 'text')
            DecoratedBox(
              decoration: BoxDecoration(gradient: strandGradient(s.bg)),
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 32),
                  child: Text(s.text,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: s.text.length > 160 ? 22 : 30,
                          fontWeight: FontWeight.w700,
                          height: 1.25)),
                ),
              ),
            )
          else
            FutureBuilder<Uint8List?>(
              future: _image,
              builder: (context, snap) {
                final b = snap.data;
                if (b != null) return Image.memory(b, fit: BoxFit.contain, gaplessPlayback: true);
                if (snap.connectionState != ConnectionState.done) return const SizedBox.shrink();
                return Center(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const SizedBox(width: 28, height: 28, child: CircularProgressIndicator(color: Colors.white70, strokeWidth: 2.5)),
                    const SizedBox(height: 16),
                    Text('The photo is on its way from $name’s phone',
                        style: const TextStyle(color: Colors.white70)),
                  ]),
                );
              },
            ),
          // Shade so the white header and caption stay readable on any photo.
          const Positioned(top: 0, left: 0, right: 0, height: 140, child: _Shade(top: true)),
          if (s.kind == 'photo' && s.text.isNotEmpty || mine)
            const Positioned(bottom: 0, left: 0, right: 0, height: 180, child: _Shade(top: false)),
          SafeArea(
            child: Column(children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
                child: AnimatedBuilder(
                  animation: _clock,
                  builder: (_, _) => Row(children: [
                    for (var k = 0; k < list.length; k++)
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 2),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(2),
                            child: LinearProgressIndicator(
                              value: k < _i ? 1 : (k == _i ? _clock.value : 0),
                              minHeight: 2.5,
                              color: Colors.white,
                              backgroundColor: Colors.white30,
                            ),
                          ),
                        ),
                      ),
                  ]),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 4, 0),
                child: Row(children: [
                  Avatar(
                      name: mine ? me.name : name,
                      seed: mine ? me.id : _owner,
                      photo: mine ? node.myPhoto : node.photos[_owner],
                      size: 36),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text.rich(
                      TextSpan(children: [
                        TextSpan(text: name, style: const TextStyle(fontWeight: FontWeight.w700)),
                        TextSpan(text: '  ${ago(s.ts)}', style: const TextStyle(color: Colors.white70)),
                      ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 15),
                    ),
                  ),
                  if (mine)
                    IconButton(
                      tooltip: 'Delete this strand',
                      icon: const Icon(Icons.delete_outline, color: Colors.white),
                      onPressed: () => _delete(s),
                    ),
                  IconButton(
                    tooltip: 'Close',
                    icon: const Icon(Icons.close, color: Colors.white),
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                ]),
              ),
              const Spacer(),
              if (s.kind == 'photo' && s.text.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 16),
                  child: Text(s.text,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white, fontSize: 17, height: 1.35)),
                ),
              if (mine) _SeenBy(app: widget.app, id: s.id, onOpen: _hold),
            ]),
          ),
        ]),
      ),
    );
  }

  Future<void> _delete(Strand s) async {
    _hold(true);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete this strand?'),
        content: const Text('It goes from your phone now, and from your contacts’ phones the next time they connect.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Delete')),
        ],
      ),
    );
    if (ok == true) {
      await widget.app.deleteStrand(s.id);
      if (!mounted) return;
      if (_list.isEmpty) {
        Navigator.of(context).maybePop();
        return;
      }
      _i = _i.clamp(0, _list.length - 1);
      _held = false;
      _show();
    } else {
      _hold(false);
    }
  }
}

class _Shade extends StatelessWidget {
  final bool top;
  const _Shade({required this.top});
  @override
  Widget build(BuildContext context) => IgnorePointer(
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: top ? Alignment.topCenter : Alignment.bottomCenter,
              end: top ? Alignment.bottomCenter : Alignment.topCenter,
              colors: const [Color(0x99000000), Color(0x00000000)],
            ),
          ),
        ),
      );
}

/// Under one of my strands: who has seen it.
class _SeenBy extends StatelessWidget {
  final AppState app;
  final String id;
  final void Function(bool) onOpen;
  const _SeenBy({required this.app, required this.id, required this.onOpen});

  @override
  Widget build(BuildContext context) {
    final who = app.node.viewersOf(id).map((c) => app.node.contacts[c]).nonNulls.toList();
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: TextButton.icon(
        style: TextButton.styleFrom(foregroundColor: Colors.white),
        icon: const Icon(Icons.visibility_outlined),
        label: Text(who.isEmpty ? 'Not seen yet' : 'Seen by ${who.length}'),
        onPressed: who.isEmpty
            ? null
            : () async {
                onOpen(true);
                await showModalBottomSheet<void>(
                  context: context,
                  showDragHandle: true,
                  builder: (ctx) => SafeArea(
                    child: ListView(shrinkWrap: true, children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                        child: Text('Seen by', style: Theme.of(ctx).textTheme.titleLarge),
                      ),
                      for (final c in who)
                        ListTile(
                          leading: Avatar(name: c.name, seed: c.id, photo: app.node.photos[c.id], size: 40),
                          title: Text(c.name),
                        ),
                    ]),
                  ),
                );
                onOpen(false);
              },
      ),
    );
  }
}
