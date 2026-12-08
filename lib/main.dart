import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const jamendoClientId = 'YOUR_CLIENT_ID';
const genres = ['trending', 'pop', 'rock', 'lofi', 'electronic', 'hiphop', 'jazz'];

final player = AudioPlayer();
final current = ValueNotifier<Song?>(null);

class Song {
  final String id, name, artist, image, url;
  String? localPath;
  Song(this.id, this.name, this.artist, this.image, this.url, {this.localPath});

  factory Song.fromApi(Map<String, dynamic> j) =>
      Song('${j['id']}', j['name'], j['artist_name'], j['image'] ?? '', j['audio']);

  factory Song.fromJson(Map<String, dynamic> j) => Song(
      j['id'], j['name'], j['artist'], j['image'], j['url'],
      localPath: j['localPath']);

  Map<String, dynamic> toJson() => {
        'id': id, 'name': name, 'artist': artist,
        'image': image, 'url': url, 'localPath': localPath,
      };
}

Future<List<Song>> fetchSongs(String genre) async {
  final tag = genre == 'trending' ? '' : '&tags=$genre';
  final uri = Uri.parse('https://api.jamendo.com/v3.0/tracks/'
      '?client_id=$jamendoClientId&format=json&limit=30'
      '&order=popularity_week&audioformat=mp31&imagesize=100$tag');
  final res = await http.get(uri);
  final data = jsonDecode(res.body)['results'] as List;
  return data.map((e) => Song.fromApi(e)).toList();
}

Future<List<Song>> loadDownloads() async {
  final p = await SharedPreferences.getInstance();
  final raw = p.getStringList('downloads') ?? [];
  return raw.map((s) => Song.fromJson(jsonDecode(s))).toList();
}

Future<void> downloadSong(Song s) async {
  final dir = await getApplicationDocumentsDirectory();
  final file = File('${dir.path}/${s.id}.mp3');
  final res = await http.get(Uri.parse(s.url));
  await file.writeAsBytes(res.bodyBytes);
  s.localPath = file.path;
  final p = await SharedPreferences.getInstance();
  final list = p.getStringList('downloads') ?? [];
  list.removeWhere((e) => jsonDecode(e)['id'] == s.id);
  list.add(jsonEncode(s.toJson()));
  await p.setStringList('downloads', list);
}

Future<void> playSong(Song s) async {
  current.value = s;
  final local = s.localPath;
  if (local != null && File(local).existsSync()) {
    await player.setFilePath(local);
  } else {
    await player.setUrl(s.url);
  }
  player.play();
}

void main() => runApp(const MusicApp());

class MusicApp extends StatelessWidget {
  const MusicApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Music',
        theme: ThemeData.dark(useMaterial3: true),
        home: const HomePage(),
      );
}

class HomePage extends StatelessWidget {
  const HomePage({super.key});
  @override
  Widget build(BuildContext context) {
    final tabs = [...genres, 'downloads'];
    return DefaultTabController(
      length: tabs.length,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Music'),
          bottom: TabBar(
            isScrollable: true,
            tabs: tabs.map((t) => Tab(text: t.toUpperCase())).toList(),
          ),
        ),
        body: TabBarView(
          children: tabs.map((t) => SongList(genre: t)).toList(),
        ),
        bottomNavigationBar: const MiniPlayer(),
      ),
    );
  }
}

class SongList extends StatefulWidget {
  final String genre;
  const SongList({super.key, required this.genre});
  @override
  State<SongList> createState() => _SongListState();
}

class _SongListState extends State<SongList>
    with AutomaticKeepAliveClientMixin {
  late Future<List<Song>> future = widget.genre == 'downloads'
      ? loadDownloads()
      : fetchSongs(widget.genre);

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return RefreshIndicator(
      onRefresh: () async => setState(() {
        future = widget.genre == 'downloads'
            ? loadDownloads()
            : fetchSongs(widget.genre);
      }),
      child: FutureBuilder<List<Song>>(
        future: future,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snap.hasError || (snap.data ?? []).isEmpty) {
            return ListView(children: const [
              SizedBox(height: 120),
              Center(child: Text('No songs found')),
            ]);
          }
          final songs = snap.data!;
          return ListView.builder(
            itemCount: songs.length,
            itemBuilder: (_, i) {
              final s = songs[i];
              return ListTile(
                leading: s.image.isEmpty
                    ? const Icon(Icons.music_note)
                    : Image.network(
                        s.image,
                        width: 48,
                        height: 48,
                        errorBuilder: (_, __, ___) =>
                            const Icon(Icons.music_note),
                      ),
                title: Text(s.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                subtitle: Text(s.artist),
                trailing: IconButton(
                  icon: Icon(s.localPath != null
                      ? Icons.download_done
                      : Icons.download),
                  onPressed: () async {
                    await downloadSong(s);
                    if (mounted) setState(() {});
                  },
                ),
                onTap: () => playSong(s),
              );
            },
          );
        },
      ),
    );
  }
}

class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Song?>(
      valueListenable: current,
      builder: (_, s, __) {
        if (s == null) return const SizedBox.shrink();
        return Container(
          color: Colors.grey.shade900,
          child: SafeArea(
            child: ListTile(
              title: Text(s.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(s.artist),
              trailing: StreamBuilder<PlayerState>(
                stream: player.playerStateStream,
                builder: (_, snap) {
                  final playing = snap.data?.playing ?? false;
                  return IconButton(
                    icon: Icon(playing ? Icons.pause : Icons.play_arrow),
                    onPressed: () => playing ? player.pause() : player.play(),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}
