import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:youtube_player_iframe/youtube_player_iframe.dart' as yt;

const jamendoClientId = 'a50f4338';
const ytKey = String.fromEnvironment('YT_KEY');

// Video mode (YouTube, latest hits, no download)
const ytChips = {
  'Latest India': 'chart',
  'New Hindi': 'hindi',
  'New Punjabi': 'punjabi',
  'New Haryanvi': 'haryanvi',
  'New Bhojpuri': 'bhojpuri',
};

// Audio mode (Jamendo, free music, download allowed)
const categories = {
  'New': 'order=releasedate_desc',
  'Trending': 'order=popularity_week',
  'Hindi': 'search=hindi&order=popularity_total',
  'Punjabi': 'search=punjabi&order=popularity_total',
  'Pop': 'tags=pop&order=popularity_week',
  'Lofi': 'tags=lofi&order=popularity_week',
};

final player = AudioPlayer();
final queue = ValueNotifier<List<Song>>([]);
final queueIndex = ValueNotifier<int>(0);
final current = ValueNotifier<Song?>(null);
final localPaths = <String, String>{};
final downloadsVersion = ValueNotifier<int>(0);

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

class YtVideo {
  final String id, title, channel, thumb;
  YtVideo(this.id, this.title, this.channel, this.thumb);
}

// ---------- Data ----------
Future<List<Song>> fetchSongs(String params) async {
  final uri = Uri.parse('https://api.jamendo.com/v3.0/tracks/'
      '?client_id=$jamendoClientId&format=json&limit=30'
      '&audioformat=mp31&imagesize=300&$params');
  final res = await http.get(uri);
  final body = jsonDecode(res.body);
  if (body['headers']['status'] != 'success') {
    throw Exception(body['headers']['error_message']);
  }
  return (body['results'] as List).map((e) => Song.fromApi(e)).toList();
}

String _clean(String s) => s
    .replaceAll('&amp;', '&')
    .replaceAll('&#39;', "'")
    .replaceAll('&quot;', '"');

Future<List<YtVideo>> fetchYt(String mode) async {
  if (ytKey.isEmpty) {
    throw Exception('YouTube key nahi mili (GitHub secret YT_KEY check karo)');
  }
  final Uri uri;
  if (mode == 'chart') {
    uri = Uri.https('www.googleapis.com', '/youtube/v3/videos', {
      'part': 'snippet,status',
      'chart': 'mostPopular',
      'regionCode': 'IN',
      'videoCategoryId': '10',
      'maxResults': '50',
      'key': ytKey,
    });
  } else {
    final after = DateTime.now()
        .toUtc()
        .subtract(const Duration(days: 45))
        .toIso8601String();
    uri = Uri.https('www.googleapis.com', '/youtube/v3/search', {
      'part': 'snippet',
      'type': 'video',
      'videoCategoryId': '10',
      'videoEmbeddable': 'true',
      'regionCode': 'IN',
      'order': 'viewCount',
      'publishedAfter': after,
      'q': 'new $mode song',
      'maxResults': '40',
      'key': ytKey,
    });
  }
  final body = jsonDecode((await http.get(uri)).body);
  if (body['error'] != null) throw Exception(body['error']['message']);
  final out = <YtVideo>[];
  for (final e in (body['items'] as List)) {
    if (e['status'] != null && e['status']['embeddable'] == false) continue;
    final id = e['id'] is String ? e['id'] : e['id']['videoId'];
    final sn = e['snippet'];
    out.add(YtVideo(id, _clean(sn['title']), _clean(sn['channelTitle']),
        sn['thumbnails']?['medium']?['url'] ?? ''));
  }
  return out;
}

Future<List<Song>> loadDownloads() async {
  final p = await SharedPreferences.getInstance();
  final raw = p.getStringList('downloads') ?? [];
  final songs = raw
      .map((s) => Song.fromJson(jsonDecode(s)))
      .where((s) => s.localPath != null && File(s.localPath!).existsSync())
      .toList();
  for (final s in songs) {
    localPaths[s.id] = s.localPath!;
  }
  return songs;
}

Future<void> downloadSong(Song s) async {
  final dir = await getApplicationDocumentsDirectory();
  final file = File('${dir.path}/${s.id}.mp3');
  final res = await http.get(Uri.parse(s.url));
  await file.writeAsBytes(res.bodyBytes);
  s.localPath = file.path;
  localPaths[s.id] = file.path;
  final p = await SharedPreferences.getInstance();
  final list = p.getStringList('downloads') ?? [];
  list.removeWhere((e) => jsonDecode(e)['id'] == s.id);
  list.add(jsonEncode(s.toJson()));
  await p.setStringList('downloads', list);
  downloadsVersion.value++;
}

Future<void> doDownload(BuildContext context, Song s) async {
  final m = ScaffoldMessenger.of(context);
  m.hideCurrentSnackBar();
  if (localPaths.containsKey(s.id)) {
    m.showSnackBar(const SnackBar(content: Text('Already downloaded')));
    return;
  }
  m.showSnackBar(const SnackBar(content: Text('Downloading...')));
  try {
    await downloadSong(s);
    m.hideCurrentSnackBar();
    m.showSnackBar(SnackBar(content: Text('Saved offline: ${s.name}')));
  } catch (e) {
    m.hideCurrentSnackBar();
    m.showSnackBar(const SnackBar(content: Text('Download failed')));
  }
}

// ---------- Playback ----------
Future<void> playQueue(List<Song> list, int i) async {
  queue.value = list;
  queueIndex.value = i;
  await _playCurrent();
}

Future<void> _playCurrent() async {
  final s = queue.value[queueIndex.value];
  current.value = s;
  try {
    final local = localPaths[s.id];
    if (local != null && File(local).existsSync()) {
      await player.setFilePath(local);
    } else {
      await player.setUrl(s.url);
    }
    player.play();
  } catch (_) {}
}

Future<void> nextSong() async {
  if (queueIndex.value + 1 < queue.value.length) {
    queueIndex.value++;
    await _playCurrent();
  }
}

String fmt(Duration d) =>
    '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await loadDownloads();
  player.processingStateStream.listen((st) {
    if (st == ProcessingState.completed) nextSong();
  });
  runApp(const MusicApp());
}

void openFeed(BuildContext context, List<Song> songs, int start,
    {bool autoStart = true}) {
  Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => Scaffold(
      appBar: AppBar(),
      body: FeedPage(songs: songs, start: start, autoStart: autoStart),
    ),
  ));
}

// ---------- App ----------
class MusicApp extends StatelessWidget {
  const MusicApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'Music',
        theme: ThemeData.dark(useMaterial3: true),
        home: const Root(),
      );
}

class Root extends StatefulWidget {
  const Root({super.key});
  @override
  State<Root> createState() => _RootState();
}

class _RootState extends State<Root> {
  int tab = 0;
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(
        index: tab,
        children: const [HomeTab(), SearchTab(), DownloadsTab()],
      ),
      bottomNavigationBar: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (tab != 0) const MiniBar(),
          NavigationBar(
            selectedIndex: tab,
            onDestinationSelected: (i) => setState(() => tab = i),
            destinations: const [
              NavigationDestination(icon: Icon(Icons.home), label: 'Home'),
              NavigationDestination(icon: Icon(Icons.search), label: 'Search'),
              NavigationDestination(
                  icon: Icon(Icons.download_done), label: 'Downloads'),
            ],
          ),
        ],
      ),
    );
  }
}

// ---------- Home (Audio | Video) ----------
class HomeTab extends StatefulWidget {
  const HomeTab({super.key});
  @override
  State<HomeTab> createState() => _HomeTabState();
}

class _HomeTabState extends State<HomeTab> {
  bool video = true;
  String vcat = 'Latest India';
  String acat = 'New';
  late Future<List<Song>> future = fetchSongs(categories[acat]!);

  Widget _audioBody(double top) {
    return FutureBuilder<List<Song>>(
      future: future,
      builder: (context, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return const Center(child: CircularProgressIndicator());
        }
        if (snap.hasError) {
          return Center(
              child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text('Error: ${snap.error}'),
          ));
        }
        final songs = snap.data ?? [];
        if (songs.isEmpty) {
          return const Center(
              child: Text('Is category mein abhi gaane nahi mile'));
        }
        return FeedPage(
            key: ValueKey(acat), songs: songs, autoStart: true, topPad: top);
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final top = MediaQuery.of(context).padding.top + 56 + 52;
    final chips = video ? ytChips.keys.toList() : categories.keys.toList();
    final sel = video ? vcat : acat;
    return Stack(
      children: [
        Positioned.fill(
          child: video
              ? YtFeed(key: ValueKey(vcat), mode: ytChips[vcat]!, topPad: top)
              : _audioBody(top),
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: Container(
            color: Colors.black54,
            child: SafeArea(
              bottom: false,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    height: 56,
                    child: Center(
                      child: SegmentedButton<bool>(
                        segments: const [
                          ButtonSegment<bool>(
                              value: false,
                              icon: Icon(Icons.headphones),
                              label: Text('Audio')),
                          ButtonSegment<bool>(
                              value: true,
                              icon: Icon(Icons.videocam),
                              label: Text('Video')),
                        ],
                        selected: {video},
                        onSelectionChanged: (s) =>
                            setState(() => video = s.first),
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 52,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      children: chips
                          .map((c) => Padding(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 4, vertical: 8),
                                child: ChoiceChip(
                                  label: Text(c),
                                  selected: c == sel,
                                  onSelected: (_) => setState(() {
                                    if (video) {
                                      vcat = c;
                                    } else {
                                      acat = c;
                                      future = fetchSongs(categories[c]!);
                                    }
                                  }),
                                ),
                              ))
                          .toList(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// ---------- YouTube video feed (swipe to change, auto-skip blocked) ----------
class YtFeed extends StatefulWidget {
  final String mode;
  final double topPad;
  const YtFeed({super.key, required this.mode, required this.topPad});
  @override
  State<YtFeed> createState() => _YtFeedState();
}

class _YtFeedState extends State<YtFeed> {
  yt.YoutubePlayerController? ctrl;
  final pc = PageController();
  StreamSubscription? sub;
  List<YtVideo> vids = [];
  int cur = 0;
  int? blockedAt;
  int _checking = -1;
  int _lastEnded = -1;
  String? err;
  bool loading = true;

  @override
  void initState() {
    super.initState();
    player.pause();
    _load();
  }

  Future<void> _load() async {
    try {
      final v = await fetchYt(widget.mode);
      if (!mounted) return;
      if (v.isEmpty) {
        setState(() {
          loading = false;
          err = 'Koi gaana nahi mila';
        });
        return;
      }
      final c = yt.YoutubePlayerController.fromVideoId(
        videoId: v[0].id,
        autoPlay: true,
        params: const yt.YoutubePlayerParams(showFullscreenButton: true),
      );
      sub = c.listen((val) {
        if (val.playerState == yt.PlayerState.ended && _lastEnded != cur) {
          _lastEnded = cur;
          _next();
        }
        if (val.hasError) _blocked();
      });
      setState(() {
        vids = v;
        ctrl = c;
        loading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          loading = false;
          err = '$e';
        });
      }
    }
  }

  // Error aaya? 3 second baad dekho ki gaana sach mein chal raha hai ya nahi.
  void _blocked() {
    if (!mounted || _checking == cur) return;
    final at = cur;
    _checking = at;
    Future.delayed(const Duration(seconds: 3), () {
      if (!mounted || cur != at) return;
      final st = ctrl?.value.playerState;
      final ok =
          st == yt.PlayerState.playing || st == yt.PlayerState.buffering;
      if (ok) return;
      setState(() => blockedAt = at);
      Future.delayed(const Duration(milliseconds: 1500), () {
        if (mounted && cur == at) _next();
      });
    });
  }

  void _onPage(int i) {
    setState(() {
      cur = i;
      blockedAt = null;
      _checking = -1;
    });
    ctrl?.loadVideoById(videoId: vids[i].id);
  }

  void _next() {
    if (cur + 1 < vids.length && pc.hasClients) {
      pc.nextPage(
          duration: const Duration(milliseconds: 300), curve: Curves.easeInOut);
    }
  }

  void _prev() {
    if (cur > 0 && pc.hasClients) {
      pc.previousPage(
          duration: const Duration(milliseconds: 300), curve: Curves.easeInOut);
    }
  }

  @override
  void dispose() {
    sub?.cancel();
    ctrl?.close();
    pc.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (loading) return const Center(child: CircularProgressIndicator());
    if (err != null || ctrl == null) {
      return Center(
          child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text('Error: $err'),
      ));
    }
    return Column(
      children: [
        SizedBox(height: widget.topPad),
        yt.YoutubePlayer(controller: ctrl!, aspectRatio: 16 / 9),
        Expanded(
          child: PageView.builder(
            controller: pc,
            scrollDirection: Axis.vertical,
            itemCount: vids.length,
            onPageChanged: _onPage,
            itemBuilder: (_, i) {
              final v = vids[i];
              return Center(
                child: SingleChildScrollView(
                  physics: const NeverScrollableScrollPhysics(),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(v.title,
                            maxLines: 2,
                            textAlign: TextAlign.center,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context)
                                .textTheme
                                .titleMedium
                                ?.copyWith(fontWeight: FontWeight.bold)),
                        const SizedBox(height: 4),
                        Text('${v.channel}  •  ${i + 1}/${vids.length}',
                            style: const TextStyle(color: Colors.white70)),
                        if (blockedAt == i)
                          const Padding(
                            padding: EdgeInsets.only(top: 6),
                            child: Text(
                                'Ye gaana YouTube ne apps mein band kiya hai. Agla chal raha hai...',
                                textAlign: TextAlign.center,
                                style: TextStyle(color: Colors.orangeAccent)),
                          ),
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            IconButton(
                                iconSize: 36,
                                icon: const Icon(Icons.skip_previous),
                                onPressed: _prev),
                            const SizedBox(width: 16),
                            IconButton(
                                iconSize: 36,
                                icon: const Icon(Icons.skip_next),
                                onPressed: _next),
                          ],
                        ),
                        OutlinedButton.icon(
                          onPressed: () => launchUrl(
                              Uri.parse(
                                  'https://www.youtube.com/watch?v=${v.id}'),
                              mode: LaunchMode.externalApplication),
                          icon: const Icon(Icons.open_in_new, size: 18),
                          label: const Text('YouTube app mein kholo'),
                        ),
                        const Text('Swipe up for next song',
                            style: TextStyle(
                                color: Colors.white38, fontSize: 12)),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

// ---------- Audio feed (Jamendo) ----------
class FeedPage extends StatefulWidget {
  final List<Song> songs;
  final int start;
  final bool autoStart;
  final double topPad;
  const FeedPage(
      {super.key,
      required this.songs,
      this.start = 0,
      this.autoStart = false,
      this.topPad = 0});
  @override
  State<FeedPage> createState() => _FeedPageState();
}

class _FeedPageState extends State<FeedPage> {
  late final PageController ctrl = PageController(initialPage: widget.start);

  @override
  void initState() {
    super.initState();
    queueIndex.addListener(_sync);
    if (widget.autoStart && widget.songs.isNotEmpty) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => playQueue(widget.songs, widget.start));
    }
  }

  void _sync() {
    if (identical(queue.value, widget.songs) && ctrl.hasClients) {
      final page = ctrl.page?.round() ?? 0;
      if (page != queueIndex.value) _go(queueIndex.value);
    }
  }

  void _go(int i) {
    if (i >= 0 && i < widget.songs.length && ctrl.hasClients) {
      ctrl.animateToPage(i,
          duration: const Duration(milliseconds: 300), curve: Curves.easeInOut);
    }
  }

  @override
  void dispose() {
    queueIndex.removeListener(_sync);
    ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return PageView.builder(
      controller: ctrl,
      scrollDirection: Axis.vertical,
      itemCount: widget.songs.length,
      onPageChanged: (i) {
        if (identical(queue.value, widget.songs) && queueIndex.value == i) {
          return;
        }
        playQueue(widget.songs, i);
      },
      itemBuilder: (_, i) => Padding(
        padding: EdgeInsets.only(top: widget.topPad),
        child: SongCard(
          song: widget.songs[i],
          songs: widget.songs,
          i: i,
          onPrev: () => _go(i - 1),
          onNext: () => _go(i + 1),
        ),
      ),
    );
  }
}

class SongCard extends StatelessWidget {
  final Song song;
  final List<Song> songs;
  final int i;
  final VoidCallback onPrev, onNext;
  const SongCard(
      {super.key,
      required this.song,
      required this.songs,
      required this.i,
      required this.onPrev,
      required this.onNext});

  @override
  Widget build(BuildContext context) {
    final placeholder = Container(
      color: Colors.grey.shade800,
      child: const Icon(Icons.music_note, size: 80),
    );
    return ValueListenableBuilder<Song?>(
      valueListenable: current,
      builder: (_, cur, __) {
        final active = cur?.id == song.id;
        return Column(
          children: [
            Expanded(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: AspectRatio(
                      aspectRatio: 1,
                      child: song.image.isEmpty
                          ? placeholder
                          : Image.network(song.image,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => placeholder),
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(song.name,
                  maxLines: 2,
                  textAlign: TextAlign.center,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context)
                      .textTheme
                      .titleLarge
                      ?.copyWith(fontWeight: FontWeight.bold)),
            ),
            const SizedBox(height: 4),
            Text(song.artist, style: const TextStyle(color: Colors.white70)),
            const SizedBox(height: 8),
            SeekBar(active: active),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                ValueListenableBuilder<int>(
                  valueListenable: downloadsVersion,
                  builder: (_, __, ___) => IconButton(
                    icon: Icon(localPaths.containsKey(song.id)
                        ? Icons.download_done
                        : Icons.download),
                    onPressed: () => doDownload(context, song),
                  ),
                ),
                IconButton(
                    iconSize: 40,
                    icon: const Icon(Icons.skip_previous),
                    onPressed: onPrev),
                StreamBuilder<PlayerState>(
                  stream: player.playerStateStream,
                  builder: (_, snap) {
                    final playing = (snap.data?.playing ?? false) && active;
                    return IconButton(
                      iconSize: 64,
                      icon: Icon(playing
                          ? Icons.pause_circle_filled
                          : Icons.play_circle_filled),
                      onPressed: () {
                        if (!active) {
                          playQueue(songs, i);
                        } else if (player.playing) {
                          player.pause();
                        } else {
                          player.play();
                        }
                      },
                    );
                  },
                ),
                IconButton(
                    iconSize: 40,
                    icon: const Icon(Icons.skip_next),
                    onPressed: onNext),
                const SizedBox(width: 48),
              ],
            ),
            const Padding(
              padding: EdgeInsets.only(top: 4, bottom: 12),
              child: Text('Swipe up for next song',
                  style: TextStyle(color: Colors.white38, fontSize: 12)),
            ),
          ],
        );
      },
    );
  }
}

class SeekBar extends StatefulWidget {
  final bool active;
  const SeekBar({super.key, required this.active});
  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  double? _drag;

  @override
  Widget build(BuildContext context) {
    if (!widget.active) {
      return Column(children: const [
        Slider(value: 0, onChanged: null),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: 24),
          child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [Text('0:00'), Text('--:--')]),
        ),
      ]);
    }
    return StreamBuilder<Duration?>(
      stream: player.durationStream,
      builder: (_, ds) {
        final dur = ds.data ?? Duration.zero;
        return StreamBuilder<Duration>(
          stream: player.positionStream,
          builder: (_, ps) {
            final pos = ps.data ?? Duration.zero;
            final hi =
                dur.inMilliseconds > 0 ? dur.inMilliseconds.toDouble() : 1.0;
            final value = (_drag ?? pos.inMilliseconds.toDouble())
                .clamp(0.0, hi)
                .toDouble();
            return Column(
              children: [
                Slider(
                  value: value,
                  max: hi,
                  onChanged: dur.inMilliseconds > 0
                      ? (v) => setState(() => _drag = v)
                      : null,
                  onChangeEnd: (v) {
                    player.seek(Duration(milliseconds: v.toInt()));
                    setState(() => _drag = null);
                  },
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(fmt(Duration(milliseconds: value.toInt()))),
                      Text(fmt(dur)),
                    ],
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

// ---------- Search ----------
class SearchTab extends StatefulWidget {
  const SearchTab({super.key});
  @override
  State<SearchTab> createState() => _SearchTabState();
}

class _SearchTabState extends State<SearchTab> {
  final ctl = TextEditingController();
  Future<List<Song>>? future;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              controller: ctl,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: 'Gaana ya artist search karo',
                prefixIcon: const Icon(Icons.search),
                border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(30)),
              ),
              onSubmitted: (q) {
                if (q.trim().isEmpty) return;
                setState(() => future = fetchSongs(
                    'search=${Uri.encodeQueryComponent(q.trim())}&order=relevance'));
              },
            ),
          ),
          Expanded(
            child: future == null
                ? const Center(child: Text('Koi bhi gaana search karo'))
                : FutureBuilder<List<Song>>(
                    future: future,
                    builder: (context, snap) {
                      if (snap.connectionState != ConnectionState.done) {
                        return const Center(child: CircularProgressIndicator());
                      }
                      if (snap.hasError) {
                        return Center(child: Text('Error: ${snap.error}'));
                      }
                      final songs = snap.data ?? [];
                      if (songs.isEmpty) {
                        return const Center(child: Text('Koi gaana nahi mila'));
                      }
                      return ListView.builder(
                        itemCount: songs.length,
                        itemBuilder: (_, i) => SongTile(
                            song: songs[i],
                            onTap: () => openFeed(context, songs, i)),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class SongTile extends StatelessWidget {
  final Song song;
  final VoidCallback onTap;
  const SongTile({super.key, required this.song, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: song.image.isEmpty
          ? const Icon(Icons.music_note)
          : Image.network(song.image,
              width: 48,
              height: 48,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const Icon(Icons.music_note)),
      title: Text(song.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(song.artist),
      trailing: ValueListenableBuilder<int>(
        valueListenable: downloadsVersion,
        builder: (_, __, ___) => IconButton(
          icon: Icon(localPaths.containsKey(song.id)
              ? Icons.download_done
              : Icons.download),
          onPressed: () => doDownload(context, song),
        ),
      ),
      onTap: onTap,
    );
  }
}

// ---------- Downloads ----------
class DownloadsTab extends StatelessWidget {
  const DownloadsTab({super.key});
  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('Downloads',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
          ),
          Expanded(
            child: ValueListenableBuilder<int>(
              valueListenable: downloadsVersion,
              builder: (_, __, ___) => FutureBuilder<List<Song>>(
                future: loadDownloads(),
                builder: (context, snap) {
                  final songs = snap.data ?? [];
                  if (songs.isEmpty) {
                    return const Center(
                        child: Text('Abhi koi gaana download nahi hua'));
                  }
                  return ListView.builder(
                    itemCount: songs.length,
                    itemBuilder: (_, i) => SongTile(
                        song: songs[i],
                        onTap: () => openFeed(context, songs, i)),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------- Mini player (Search/Downloads tabs) ----------
class MiniBar extends StatelessWidget {
  const MiniBar({super.key});
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Song?>(
      valueListenable: current,
      builder: (_, s, __) {
        if (s == null) return const SizedBox.shrink();
        return Material(
          color: Colors.grey.shade900,
          child: ListTile(
            dense: true,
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
            onTap: () => openFeed(context, queue.value, queueIndex.value,
                autoStart: false),
          ),
        );
      },
    );
  }
}
