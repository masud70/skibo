import 'package:material_ui/material_ui.dart';

import '../app_state.dart';
import 'backup.dart' show sizeText;
import 'chat_media.dart' show clockText;

/// Audio to send: from the list of what is on this phone, or from the phone's
/// file picker when Skibo may not make that list, or when they ask for it.
/// Gives what `Native.pickMedia` gives; null when nothing was chosen.
Future<Object?> pickAudio(BuildContext context, AppState app) async {
  if (await app.native.audioAccess() && context.mounted) {
    final pick = await Navigator.of(context).push<Object>(MaterialPageRoute(builder: (_) => AudioList(app: app)));
    if (pick == null) return null;
    if (pick is int) return app.native.audioOpen(pick);
  }
  return app.native.pickMedia('audio');
}

/// The audio on this phone, newest first. Closes with the id of the one that
/// was tapped, or [files] to look in the phone's files instead.
class AudioList extends StatefulWidget {
  static const files = 'files';
  final AppState app;
  const AudioList({super.key, required this.app});
  @override
  State<AudioList> createState() => _AudioListState();
}

class _AudioListState extends State<AudioList> {
  late final Future<List<Map>> _all = widget.app.native.audioList();
  String _find = '';

  void _files() => Navigator.pop(context, AudioList.files);

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Choose audio'),
      actions: [IconButton(icon: const Icon(Icons.folder_open_rounded), tooltip: 'Look in files', onPressed: _files)],
    ),
    body: SafeArea(
      child: FutureBuilder(
        future: _all,
        builder: (context, snapshot) {
          if (snapshot.hasError) return _nothing('Couldn’t list the audio on this phone.');
          final all = snapshot.data;
          if (all == null) return const Center(child: CircularProgressIndicator());
          return all.isEmpty ? _nothing('No audio on this phone yet.') : _list(all);
        },
      ),
    ),
  );

  Widget _nothing(String text) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text, textAlign: TextAlign.center),
          const SizedBox(height: 16),
          OutlinedButton(onPressed: _files, child: const Text('Look in files')),
        ],
      ),
    ),
  );

  Widget _list(List<Map> all) {
    final cs = Theme.of(context).colorScheme;
    final words = _find.toLowerCase().split(' ').where((w) => w.isNotEmpty);
    final shown = words.isEmpty
        ? all
        : all.where((a) {
            final text = '${a['title']} ${a['artist']}'.toLowerCase();
            return words.every(text.contains);
          }).toList();
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: TextField(
            onChanged: (v) => setState(() => _find = v),
            textInputAction: TextInputAction.search,
            decoration: const InputDecoration(hintText: 'Search', prefixIcon: Icon(Icons.search_rounded)),
          ),
        ),
        Expanded(
          child: shown.isEmpty
              ? const Center(child: Text('Nothing found.'))
              : ListView.builder(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  itemCount: shown.length,
                  itemBuilder: (context, i) {
                    final a = shown[i], ms = a['ms'] as int, artist = a['artist'] as String;
                    return ListTile(
                      leading: CircleAvatar(
                        backgroundColor: cs.primary.withValues(alpha: .13),
                        child: Icon(Icons.headphones_rounded, color: cs.primary, size: 21),
                      ),
                      title: Text(a['title'] as String, maxLines: 1, overflow: TextOverflow.ellipsis),
                      subtitle: Text(
                        [
                          if (ms > 0) clockText(ms),
                          sizeText(a['size'] as int),
                          if (artist.isNotEmpty) artist,
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: () => Navigator.pop(context, a['id'] as int),
                    );
                  },
                ),
        ),
      ],
    );
  }
}
