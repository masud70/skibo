part of 'call.dart';

/// A call of a whole group: everyone in it with a face, who is speaking, and
/// who has not come. While a camera is on, everyone has a picture instead.
class GroupCallScreen extends StatefulWidget {
  final AppState app;
  final RoomCall s;
  const GroupCallScreen({super.key, required this.app, required this.s});
  @override
  State<GroupCallScreen> createState() => _GroupCallScreenState();
}

class _GroupCallScreenState extends State<GroupCallScreen> with WidgetsBindingObserver {
  late final _tick = Timer.periodic(const Duration(seconds: 1), (_) => mounted ? setState(() {}) : null);

  /// Whose picture was made large by a tap.
  String? _large;

  /// I wanted my camera on, and there are too many people for it.
  bool _asked = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _tick;
    widget.app.rtc!.listen(true);
  }

  /// Who is speaking only matters while someone looks.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      widget.app.rtc?.listen(state == AppLifecycleState.resumed || state == AppLifecycleState.inactive);

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _tick.cancel();
    widget.app.rtc?.listen(false);
    super.dispose();
  }

  static String _seat(Seat s) => switch (s) {
    Seat.away => 'Calling…',
    Seat.ringing => 'Ringing…',
    Seat.declined => 'Declined',
    Seat.busy => 'On another call',
    Seat.silent => 'No answer',
    Seat.unreached => 'Not reachable',
    Seat.joining => 'Connecting…',
    Seat.apart => 'Can’t connect',
    Seat.talking => '',
    Seat.lost => 'Reconnecting…',
    Seat.left => 'Left',
  };

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.s, widget.app.rtc]),
    builder: (context, _) {
      final s = widget.s, app = widget.app, node = app.node, rtc = app.rtc!, g = node.groups[s.cid];
      final pad = MediaQuery.paddingOf(context);
      final name = g?.name ?? 'Group';
      String nameOf(String id) => g == null ? 'Someone' : node.nameIn(g, id);
      final rings = s.phase == 'ringing', mine = s.picture;
      int byName(Talker a, Talker b) => fold(nameOf(a.id)).compareTo(fold(nameOf(b.id)));
      final there = s.inside.toList()..sort(byName), count = there.length + 1;
      // Something to look at: pictures instead of faces, and the names out of their way.
      final watching = !rings && (mine != null || there.any((p) => p.camera));
      if (!watching) _large = null;
      if (!s.crowded) _asked = false;
      final status = switch (s.phase) {
        'calling' => s.rings ? 'Ringing…' : 'Calling…',
        'ringing' => app.callerOf(s) ?? 'Incoming ${s.video ? 'video' : 'voice'} call',
        'connecting' => 'Connecting…',
        'active' => '${count == 1 ? 'Only you' : '$count people'} · ${_elapsed(s.started)}',
        _ => 'Call ended',
      };
      final note = s.noCamera
          ? 'Skibo can’t use the camera. Allow it in Android’s settings.'
          : s.crowded && (s.video || _asked)
          ? 'Cameras work with up to ${Rooms.cameras} people in the call'
          : null;
      return Material(
        color: kCallDark,
        child: Stack(
          fit: StackFit.expand,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(0, -0.35),
                  radius: 1.1,
                  colors: [Color.lerp(kCallDark, kSky, 0.22)!, kCallDark],
                ),
              ),
            ),
            // It rings: what my camera would show, only here, and dimmed.
            if (rings && mine != null) ...[
              RTCVideoView(mine, mirror: s.front, objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover),
              ColoredBox(color: kCallDark.withValues(alpha: 0.6)),
            ],
            Padding(
              padding: watching
                  ? EdgeInsets.fromLTRB(8, pad.top + 8, 8, pad.bottom + 24)
                  : EdgeInsets.fromLTRB(16, pad.top + 14, 16, pad.bottom + 36),
              child: Column(
                children: [
                  if (!watching) ...[const _Private(), const SizedBox(height: 22)],
                  Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: rings ? 30 : (watching ? 18 : 24),
                      fontWeight: watching ? FontWeight.w600 : FontWeight.w700,
                    ),
                  ),
                  SizedBox(height: watching ? 2 : 6),
                  Text(
                    status,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.78),
                      fontSize: watching ? 13.5 : 16,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  // With many people, whoever speaks may be further down.
                  if (!rings && count > 16)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        [
                          for (final p in there)
                            if (p.speaking) nameOf(p.id),
                        ].take(3).join(', '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: kAccept, fontSize: 14, fontWeight: FontWeight.w600),
                      ),
                    ),
                  SizedBox(height: watching ? 8 : 16),
                  Expanded(
                    child: rings
                        ? _who(name, nameOf)
                        : watching
                        ? _pictures(there, nameOf)
                        : _people(there, nameOf),
                  ),
                  if (note != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: _Chip(icon: Icons.videocam_off_outlined, text: note, dark: false, lines: 2),
                    ),
                  const SizedBox(height: 16),
                  rings ? _answer(rtc) : _buttons(rtc),
                ],
              ),
            ),
          ],
        ),
      );
    },
  );

  /// It rings: the group, and who is in the call already.
  Widget _who(String name, String Function(String) nameOf) {
    final s = widget.s, node = widget.app.node;
    final others = [
      for (final id in widget.app.rtc!.inGroupCall(s.cid))
        if (id != s.by) nameOf(id),
    ];
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        _Pulse(
          on: true,
          child: Avatar(name: name, seed: s.cid, size: 136, group: true, photo: node.photos[s.cid]),
        ),
        const SizedBox(height: 40),
        // The line keeps its place, so nothing jumps when someone comes in.
        Text(
          others.isEmpty ? '' : 'Also in the call: ${others.join(', ')}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(color: Colors.white.withValues(alpha: 0.78), fontSize: 14),
        ),
      ],
    );
  }

  /// Those who were asked and may still come; and everyone else of the group:
  /// they said no, left, or never heard of it.
  (List<Talker>, List<String>) _missing(String Function(String) nameOf) {
    final s = widget.s;
    int byName(String a, String b) => fold(nameOf(a)).compareTo(fold(nameOf(b)));
    return (
      [
        for (final p in s.people.values)
          if (p.seat.awaited) p,
      ]..sort((a, b) => byName(a.id, b.id)),
      [
        for (final id in widget.app.node.callable(s.cid))
          if (!(s.people[id]?.seat.inside ?? false) && !(s.people[id]?.seat.awaited ?? false)) id,
      ]..sort(byName),
    );
  }

  Widget _people(List<Talker> there, String Function(String) nameOf) {
    final s = widget.s, node = widget.app.node, rtc = widget.app.rtc!;
    final (coming, others) = _missing(nameOf);
    return LayoutBuilder(
      builder: (context, box) {
        // Two in a row, three, or four: whoever is there should be seen at once.
        final n = there.length + coming.length + 1, row = n <= 4 ? 2 : (n <= 9 ? 3 : 4);
        final width = min(box.maxWidth / row, 128.0).floorToDouble(), face = const [84.0, 68.0, 56.0][row - 2];
        final me = node.me!;
        Widget tile(String id, {String under = '', bool speaks = false, bool muted = false}) => _Face(
          key: ValueKey(id),
          width: width,
          size: face,
          name: id == me.id ? me.name : nameOf(id),
          label: id == me.id ? 'You' : nameOf(id),
          seed: id,
          photo: id == me.id ? node.myPhoto : node.photos[id],
          under: under,
          speaks: speaks,
          muted: muted,
          faint: under.isNotEmpty,
        );
        return SingleChildScrollView(
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: box.maxHeight, minWidth: box.maxWidth),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Wrap(
                  alignment: WrapAlignment.center,
                  runSpacing: row == 4 ? 4 : 14,
                  children: [
                    tile(me.id, speaks: s.speaking, muted: s.muted),
                    for (final p in there) tile(p.id, under: _seat(p.seat), speaks: p.speaking, muted: p.muted),
                    for (final p in coming) tile(p.id, under: _seat(p.seat)),
                  ],
                ),
                if (others.isNotEmpty) ...[
                  const SizedBox(height: 26),
                  Text('Not in the call', style: TextStyle(color: Colors.white.withValues(alpha: 0.6), fontSize: 13)),
                  const SizedBox(height: 10),
                  Wrap(
                    alignment: WrapAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (final id in others)
                        _Absent(
                          name: nameOf(id),
                          why: s.people[id] == null ? '' : _seat(s.people[id]!.seat),
                          onRing: () => rtc.ringInGroup(id),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  /// With pictures: everyone in the call has a tile, and I have the last one.
  /// A tap makes one large, and another brings them all back.
  Widget _pictures(List<Talker> there, String Function(String) nameOf) {
    final s = widget.s, node = widget.app.node, rtc = widget.app.rtc!, me = node.me!;
    final (coming, others) = _missing(nameOf);
    final ids = [for (final p in there) p.id, me.id];
    if (!ids.contains(_large) || ids.length == 1) _large = null;
    return Column(
      children: [
        Expanded(
          child: LayoutBuilder(
            builder: (context, box) {
              final spots = tilesFor(ids.length, box.biggest, _large == null ? null : ids.indexOf(_large!));
              return Stack(
                children: [
                  for (final (i, id) in ids.indexed)
                    AnimatedPositioned.fromRect(
                      key: ValueKey(id),
                      rect: spots[i],
                      duration: const Duration(milliseconds: 300),
                      curve: Curves.easeInOutCubic,
                      child: _Tile(
                        name: id == me.id ? me.name : nameOf(id),
                        label: id == me.id ? 'You' : nameOf(id),
                        seed: id,
                        photo: id == me.id ? node.myPhoto : node.photos[id],
                        picture: id == me.id ? s.picture : there[i].picture,
                        mirror: id == me.id && s.front,
                        under: id == me.id ? '' : _seat(there[i].seat),
                        speaks: id == me.id ? s.speaking : there[i].speaking,
                        muted: id == me.id ? s.muted : there[i].muted,
                        large: id == _large,
                        onTap: ids.length == 1 ? null : () => setState(() => _large = _large == id ? null : id),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
        if (coming.isNotEmpty || others.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: SizedBox(
              height: 44,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: coming.length + others.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, i) {
                  final comes = i < coming.length, id = comes ? coming[i].id : others[i - coming.length];
                  return _Absent(
                    name: nameOf(id),
                    why: s.people[id] == null ? '' : _seat(s.people[id]!.seat),
                    onRing: comes ? null : () => rtc.ringInGroup(id),
                  );
                },
              ),
            ),
          ),
      ],
    );
  }

  Widget _answer(Rtc rtc) {
    final video = widget.s.video && rtc.canFilm(widget.s.cid);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: video ? 8 : 24),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _Round(icon: Icons.call_end, label: 'Decline', color: kHangup, onTap: rtc.decline),
          if (video) _Round(icon: Icons.call, label: 'Voice only', onTap: () => rtc.accept(withVideo: false)),
          _Round(
            icon: video ? Icons.videocam : Icons.call,
            label: 'Accept',
            color: kAccept,
            onTap: () => rtc.accept(withVideo: video),
          ),
        ],
      ),
    );
  }

  Widget _buttons(Rtc rtc) {
    final s = widget.s;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
      children: [
        _Round(
          icon: s.muted ? Icons.mic_off : Icons.mic,
          label: s.muted ? 'Unmute' : 'Mute',
          active: s.muted,
          onTap: rtc.toggleMute,
        ),
        _Round(
          icon: s.camera ? Icons.videocam : Icons.videocam_off,
          label: 'Camera',
          active: s.camera,
          onTap: () => !s.camera && s.crowded ? setState(() => _asked = true) : rtc.toggleCamera(),
        ),
        if (s.camera)
          _Round(icon: Icons.cameraswitch_outlined, label: 'Flip', onTap: rtc.switchCamera)
        else
          _Round(
            icon: s.speaker ? Icons.volume_up : Icons.hearing,
            label: 'Speaker',
            active: s.speaker,
            onTap: rtc.toggleSpeaker,
          ),
        _Round(icon: Icons.call_end, label: 'Leave', color: kHangup, onTap: rtc.hangup),
      ],
    );
  }
}

/// Where [n] tiles go in this [room]: in as many columns as make them the
/// largest, for pictures from phones held upright. With a [large] one, the
/// others stand in a row under it.
List<Rect> tilesFor(int n, Size room, [int? large]) {
  const gap = 8.0;
  if (large != null) {
    final w = min(84.0, (room.width - gap * (n - 2)) / (n - 1)), h = min(w * 1.4, room.height / 3);
    final left = (room.width - w * (n - 1) - gap * (n - 2)) / 2;
    return [
      for (var i = 0; i < n; i++)
        i == large
            ? Offset.zero & Size(room.width, room.height - h - gap)
            : Offset(left + (i < large ? i : i - 1) * (w + gap), room.height - h) & Size(w, h),
    ];
  }
  Size tile(int columns) {
    final rows = (n / columns).ceil();
    return Size(max(0, (room.width - gap * (columns - 1)) / columns), max(0, (room.height - gap * (rows - 1)) / rows));
  }

  double worth(int columns) => min(tile(columns).width, tile(columns).height * 0.75);
  var columns = 1;
  for (var c = 2; c <= n; c++) {
    if (worth(c) > worth(columns)) columns = c;
  }
  final size = tile(columns), last = n - (n - 1) ~/ columns * columns;
  return [
    for (var i = 0; i < n; i++)
      Offset(
            i % columns * (size.width + gap) +
                // A last row that is not full stands in the middle.
                (i >= n - last ? (columns - last) * (size.width + gap) / 2 : 0),
            i ~/ columns * (size.height + gap),
          ) &
          size,
  ];
}

/// Someone in a group call.
class _Face extends StatelessWidget {
  final double width, size;
  final String name, label, seed, under;
  final Uint8List? photo;
  final bool speaks, muted, faint;
  const _Face({
    super.key,
    required this.width,
    required this.size,
    required this.name,
    required this.label,
    required this.seed,
    required this.photo,
    required this.under,
    required this.speaks,
    required this.muted,
    required this.faint,
  });

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: Semantics(
      label: [if (speaks) 'speaking', if (muted) 'muted'].join(', '),
      child: SizedBox(
        width: width,
        child: Column(
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  padding: const EdgeInsets.all(3),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: speaks ? kAccept : Colors.transparent, width: 3),
                  ),
                  child: Opacity(
                    opacity: faint ? 0.5 : 1,
                    child: Avatar(name: name, seed: seed, size: size, photo: photo),
                  ),
                ),
                if (muted)
                  const Positioned(
                    right: 0,
                    bottom: 0,
                    child: CircleAvatar(
                      radius: 12,
                      backgroundColor: Color(0xFF39415A),
                      child: Icon(Icons.mic_off, size: 14, color: Colors.white),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
            ),
            Text(
              under,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: Colors.white.withValues(alpha: 0.7), fontSize: 12),
            ),
          ],
        ),
      ),
    ),
  );
}

/// Someone in a group call with cameras: their picture, or their photo while
/// their camera is off.
class _Tile extends StatelessWidget {
  final String name, label, seed, under;
  final Uint8List? photo;
  final RTCVideoRenderer? picture;
  final bool mirror, speaks, muted, large;
  final VoidCallback? onTap;
  const _Tile({
    required this.name,
    required this.label,
    required this.seed,
    required this.photo,
    required this.picture,
    required this.mirror,
    required this.under,
    required this.speaks,
    required this.muted,
    required this.large,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) => MergeSemantics(
    child: Semantics(
      button: onTap != null,
      label: [label, if (speaks) 'speaking', if (muted) 'muted', if (under.isNotEmpty) under].join(', '),
      hint: onTap == null ? null : (large ? 'Show everyone' : 'Enlarge'),
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(color: const Color(0xFF1C2338), borderRadius: BorderRadius.circular(16)),
          foregroundDecoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: speaks ? kAccept : Colors.transparent, width: 3),
          ),
          child: LayoutBuilder(
            builder: (context, box) {
              final small = box.maxWidth < 90, side = min(box.maxWidth * 0.55, box.maxHeight * 0.5);
              return Stack(
                fit: StackFit.expand,
                children: [
                  Center(
                    child: Avatar(name: name, seed: seed, size: side.clamp(24, 120), photo: photo),
                  ),
                  // The photo stays until the first picture is there.
                  if (picture case final r?)
                    ValueListenableBuilder<RTCVideoValue>(
                      valueListenable: r,
                      child: RTCVideoView(
                        r,
                        mirror: mirror,
                        objectFit: RTCVideoViewObjectFit.RTCVideoViewObjectFitCover,
                      ),
                      builder: (_, v, view) => Opacity(opacity: v.width == 0 ? 0 : 1, child: view),
                    ),
                  if (!small)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: ExcludeSemantics(
                        child: DecoratedBox(
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.bottomCenter,
                              end: Alignment.topCenter,
                              colors: [Color(0xA6000000), Color(0x00000000)],
                            ),
                          ),
                          child: Padding(
                            padding: EdgeInsets.fromLTRB(10, 16, muted ? 38 : 10, 8),
                            child: Text(
                              under.isEmpty ? label : '$label · $under',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w600),
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (muted)
                    Positioned(
                      right: small ? 4 : 8,
                      bottom: small ? 4 : 7,
                      child: CircleAvatar(
                        radius: small ? 9 : 11,
                        backgroundColor: const Color(0xCC39415A),
                        child: Icon(Icons.mic_off, size: small ? 11 : 13, color: Colors.white),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    ),
  );
}

/// Someone of the group who is not in its call. A tap rings them, unless it
/// rings there already.
class _Absent extends StatelessWidget {
  final String name, why;
  final VoidCallback? onRing;
  const _Absent({required this.name, required this.why, required this.onRing});

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.white.withValues(alpha: 0.1),
    borderRadius: BorderRadius.circular(22),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: onRing,
      child: Semantics(
        button: onRing != null,
        hint: onRing == null ? null : 'Ring',
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44, maxWidth: 260),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(onRing == null ? Icons.ring_volume : Icons.add_call, size: 16, color: Colors.white),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    why.isEmpty ? name : '$name · $why',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 13.5),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
