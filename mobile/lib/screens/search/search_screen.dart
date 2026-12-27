import 'dart:async';

import 'dart:math' as math;
import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/widgets/discovery_ui.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/blocs/storage/storage_event.dart';
import 'package:ember_flutter/blocs/storage/storage_state.dart';
import 'package:ember_flutter/screens/download/bloc/download_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';
import 'package:ember_flutter/services/python_service.dart';
import 'package:ember_flutter/theme.dart';
import 'package:ember_flutter/utils/search_algorithm.dart';
import 'package:ember_flutter/widgets/shared_ui.dart';

class SearchScreen extends StatefulWidget {
  final FocusNode? focusNode;
  const SearchScreen({super.key, this.focusNode});

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  final TextEditingController _searchController = TextEditingController();
  List<Map<String, String>> _results = [];
  bool _isLoading = false;
  bool _hasSearched = false;
  bool _allRecents = false;
  final _scroll = ScrollController();
  String _currentFilter = 'All';
  int _searchGen = 0;
  Timer? _debounce;
  Timer? _prepareTimer;
  int _previousLength = 0;
  final _activeSearches = <String>{};
  Future<void> Function()? _waitingSearch;
  StorageState? _indexedLibrary;
  List<Map<String, dynamic>>? _indexedDownloads;
  List<Map<String, dynamic>>? _indexedSections;
  late SearchIndex _libraryIndex;
  SearchIndex _homeIndex = SearchIndex(const []);
  String? _error;

  final List<String> _filters = [
    'All',
    'Songs',
    'Artists',
    'Albums',
    'Playlists',
    'Videos',
  ];

  @override
  void dispose() {
    _debounce?.cancel();
    _prepareTimer?.cancel();
    _waitingSearch = null;
    _scroll.dispose();
    _searchController.dispose();
    super.dispose();
  }

  List<Map<String, String>> _libraryMatches(String query, String? filter) {
    final library = context.read<StorageBloc>().state;
    final downloads = context.read<DownloadBloc?>()?.state.downloadedTracks;
    if (!identical(_indexedLibrary?.favorites, library.favorites) ||
        !identical(_indexedLibrary?.playHistory, library.playHistory) ||
        !identical(_indexedLibrary?.playlists, library.playlists) ||
        !identical(_indexedDownloads, downloads)) {
      _indexedLibrary = library;
      _indexedDownloads = downloads;
      _libraryIndex = SearchIndex([
        ...library.favorites,
        ...library.playHistory,
        ...?downloads
            ?.map((d) => d['trackData'])
            .whereType<Map<String, String>>(),
        ...library.playlists.values.expand((tracks) => tracks),
      ]);
    }
    return _libraryIndex.matches(query, filterType: filter);
  }

  List<Map<String, String>> _previewMatches(String query, String? filter) {
    final home = context.read<HomeBloc?>()?.state;
    final sections = home is HomeLoaded ? home.sections : null;
    if (!identical(_indexedSections, sections)) {
      _indexedSections = sections;
      _homeIndex = SearchIndex([
        if (sections != null)
          for (final section in sections)
            for (final row
                in (section['tracks'] as List? ?? const []).whereType<Map>())
              row.map((k, v) => MapEntry(k.toString(), v?.toString() ?? '')),
      ]);
    }
    final recent = PythonService.recentSearchIndex;
    return [
      ...recent.matches(query, filterType: filter),
      ..._homeIndex.matches(query, filterType: filter),
    ];
  }

  void _performSearch(String query,
      {bool saveToHistory = true, bool debounce = false}) {
    _debounce?.cancel();
    _prepareTimer?.cancel();
    _waitingSearch = null;
    if (_scroll.hasClients && _scroll.offset > 0) _scroll.jumpTo(0);
    final gen = ++_searchGen;
    final cleanQuery = query.trim();
    final pasted = cleanQuery.length - _previousLength >= 3;
    _previousLength = cleanQuery.length;
    if (cleanQuery.isEmpty) {
      setState(() {
        _hasSearched = false;
        _isLoading = false;
        _results = [];
        _error = null;
      });
      return;
    }

    final filter =
        _currentFilter == 'All' ? null : _currentFilter.toLowerCase();
    final cached =
        PythonService.getCachedSearch(cleanQuery, filterType: filter);
    final local = _libraryMatches(cleanQuery, filter);
    final preview = cached == null
        ? _previewMatches(cleanQuery, filter)
        : const <Map<String, String>>[];

    void showResults(List<Map<String, String>>? remote, {String? error}) {
      if (!mounted || gen != _searchGen) return;
      final matches = SearchAlgorithm.optimizeResults([
        for (final item in [...(remote ?? preview), ...local])
          if ((canPlay(item) ||
                  const {'artist', 'album', 'playlist', 'podcast'}
                      .contains(item['type'])) &&
              (filter == null || "${item['type'] ?? 'song'}s" == filter))
            item,
      ], cleanQuery);
      if (saveToHistory && remote != null && matches.isNotEmpty) {
        _rememberQuery();
      }
      setState(() {
        _hasSearched = true;
        _isLoading = remote == null && error == null;
        _results = matches;
        _error = error;
      });
      if (remote != null &&
          matches.isNotEmpty &&
          (saveToHistory || cleanQuery.length >= 3)) {
        final top = matches.first;
        if (canPlay(top)) {
          _prepareTimer =
              Timer(Duration(milliseconds: saveToHistory ? 0 : 140), () {
            if (!mounted || gen != _searchGen) return;
            unawaited(
                context.read<AudioBloc>().prepareTrack(top, speculative: true));
          });
        }
      }
    }

    showResults(cached);
    if (cached != null) return;
    final key = PythonService.searchKey(cleanQuery, filter);
    Future<void> fetch() async {
      final started = _activeSearches.add(key);
      try {
        final result = await PythonService.search(
          cleanQuery,
          filterType: filter,
          interactive: true,
        );
        showResults(result.data, error: result.error);
      } finally {
        if (started) {
          _activeSearches.remove(key);
          final next = _waitingSearch;
          _waitingSearch = null;
          if (mounted && next != null) unawaited(next());
        }
      }
    }

    void dispatch() {
      // Android has two search workers. Keep only the latest waiting query
      // here so a burst of prefixes can't fill a native FIFO queue.
      // Submitting a query that's already running joins the same request.
      if (_activeSearches.length < 2 || _activeSearches.contains(key)) {
        unawaited(fetch());
      } else {
        _waitingSearch = fetch;
      }
    }

    if (debounce && !pasted && !_activeSearches.contains(key)) {
      final delay = cleanQuery.length < 3 ? 140 : 75;
      _debounce = Timer(Duration(milliseconds: delay), dispatch);
    } else {
      dispatch();
    }
  }

  void _rememberQuery() {
    final query = _searchController.text.trim();
    final storage = context.read<StorageBloc>();
    if (query.isNotEmpty && storage.state.searchHistory.firstOrNull != query) {
      storage.add(StorageAddSearch(query));
    }
  }

  void _open(DiscoveryTrack track) {
    _prepareTimer?.cancel();
    FocusScope.of(context).unfocus();
    _rememberQuery();
    SharedUI.handleItemTap(context, track, [track], 0);
  }

  void _fill(String query, {bool mood = false}) {
    FocusScope.of(context).unfocus();
    _searchController.value = TextEditingValue(
      text: query,
      selection: TextSelection.collapsed(offset: query.length),
    );
    if (mood) _currentFilter = 'Songs';
    _performSearch(query);
  }

  @override
  Widget build(BuildContext context) {
    context.watch<ThemeCubit>();
    return Material(
      color: YTColors.background,
      child: SafeArea(
          bottom: false,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 840),
              child: LayoutBuilder(builder: (context, constraints) {
                final short = constraints.maxHeight < 260;
                final filters = DiscoveryFilters(
                  labels: _filters,
                  selected: _currentFilter,
                  onSelect: (label) {
                    if (label == _currentFilter) return;
                    _currentFilter = label;
                    _performSearch(_searchController.text,
                        saveToHistory: false);
                  },
                );
                return Column(children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 6),
                    child: TextField(
                      controller: _searchController,
                      focusNode: widget.focusNode,
                      textInputAction: TextInputAction.search,
                      onChanged: (q) => _performSearch(q,
                          saveToHistory: false, debounce: true),
                      onSubmitted: (q) {
                        FocusScope.of(context).unfocus();
                        _performSearch(q);
                      },
                      style: const TextStyle(fontSize: 16, color: Colors.white),
                      cursorColor: YTColors.primary,
                      decoration: InputDecoration(
                        hintText: 'Songs, artists, albums…',
                        hintMaxLines: 1,
                        hintStyle: const TextStyle(color: Colors.white70),
                        prefixIcon: const Icon(Icons.search_rounded,
                            color: Colors.white70),
                        suffixIcon: _searchController.text.isEmpty
                            ? null
                            : IconButton(
                                tooltip: 'Clear search',
                                icon: const Icon(Icons.close_rounded,
                                    color: Colors.white70),
                                onPressed: () {
                                  _searchController.clear();
                                  _performSearch('');
                                  widget.focusNode?.requestFocus();
                                },
                              ),
                        filled: true,
                        fillColor: YTColors.surfaceLight,
                        contentPadding:
                            const EdgeInsets.symmetric(vertical: 14),
                        border: OutlineInputBorder(
                            borderSide: BorderSide.none,
                            borderRadius: BorderRadius.circular(28)),
                        focusedBorder: OutlineInputBorder(
                            borderSide: BorderSide(color: YTColors.primary),
                            borderRadius: BorderRadius.circular(28)),
                      ),
                    ),
                  ),
                  if (!short) filters,
                  if (_isLoading)
                    LinearProgressIndicator(
                      minHeight: 2,
                      semanticsLabel: 'Searching',
                      color: YTColors.primary,
                      backgroundColor: YTColors.surface,
                    )
                  else
                    const SizedBox(height: 2),
                  Expanded(
                      child: CustomScrollView(
                    controller: _scroll,
                    keyboardDismissBehavior:
                        ScrollViewKeyboardDismissBehavior.onDrag,
                    slivers: [
                      if (short) SliverToBoxAdapter(child: filters),
                      if (!_hasSearched)
                        SliverToBoxAdapter(child: _browse())
                      else
                        ..._resultSlivers(),
                      const SliverToBoxAdapter(child: SizedBox(height: 164)),
                    ],
                  )),
                ]);
              }),
            ),
          )),
    );
  }

  Widget _heading(String title, {Widget? trailing}) => Padding(
        padding: EdgeInsets.fromLTRB(
            16, trailing == null ? 22 : 10, 16, trailing == null ? 12 : 2),
        child: Row(children: [
          Expanded(
              child: Semantics(
                  header: true,
                  child: Text(title,
                      style: const TextStyle(
                          color: Colors.white,
                          fontSize: 21,
                          height: 1.2,
                          letterSpacing: -.5,
                          fontWeight: FontWeight.w700)))),
          if (trailing != null) trailing,
        ]),
      );

  Widget _browse() => BlocSelector<StorageBloc, StorageState, List<String>>(
        selector: (state) => state.searchHistory,
        builder: (context, history) =>
            Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (history.isEmpty &&
              MediaQuery.textScalerOf(context).scale(16) <= 22)
            _heading('Search for your favorites')
          else if (history.isNotEmpty) ...[
            _heading('Recent searches',
                trailing: TextButton(
                  onPressed: () =>
                      context.read<StorageBloc>().add(StorageClearSearch()),
                  child: Text('Clear all',
                      style: TextStyle(color: YTColors.accent)),
                )),
            for (final query in history.take(_allRecents ? history.length : 3))
              InkWell(
                onTap: () => _fill(query),
                child: Padding(
                  padding: const EdgeInsets.only(left: 18, right: 6),
                  child: Row(children: [
                    const Icon(Icons.history_rounded,
                        color: Colors.white70, size: 22),
                    const SizedBox(width: 16),
                    Expanded(
                        child: Text(query,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                fontSize: 16, color: Colors.white))),
                    IconButton(
                        tooltip: 'Remove $query',
                        icon: const Icon(Icons.close_rounded,
                            color: Colors.white70, size: 20),
                        onPressed: () => context
                            .read<StorageBloc>()
                            .add(StorageRemoveSearch(query))),
                  ]),
                ),
              ),
            if (history.length > 3)
              Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: TextButton(
                    onPressed: () => setState(() => _allRecents = !_allRecents),
                    child: Text(
                        _allRecents ? 'Show fewer' : 'Show all searches',
                        style: TextStyle(color: YTColors.accent)),
                  )),
          ],
          if (history.isNotEmpty ||
              MediaQuery.textScalerOf(context).scale(16) > 22)
            _heading('Browse by mood')
          else
            const Padding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Text('Or pick a mood to start a search.',
                    style: TextStyle(fontSize: 14, color: Colors.white70))),
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: LayoutBuilder(
                builder: (context, box) {
                  final scaled = MediaQuery.textScalerOf(context).scale(17);
                  final count = (box.maxWidth / math.max(144, scaled * 7.5))
                      .floor()
                      .clamp(1, 3);
                  return Wrap(spacing: 10, runSpacing: 10, children: [
                    for (final mood in MusicMood.values)
                      SizedBox(
                          width: (box.maxWidth - 10 * (count - 1)) / count,
                          child: _MoodTile(mood,
                              onTap: () => _fill(mood.query, mood: true))),
                  ]);
                },
              )),
        ]),
      );

  List<Widget> _resultSlivers() {
    final groups = <String, List<DiscoveryTrack>>{};
    for (final item in _results.skip(1)) {
      final type = item['type'] ?? 'song';
      final label = '${type[0].toUpperCase()}${type.substring(1)}s';
      (groups[label] ??= []).add(item);
    }
    return [
      if (_error != null)
        SliverToBoxAdapter(
            child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 12, 0),
          child: Row(children: [
            const Icon(Icons.cloud_off_rounded, color: Colors.white70),
            const SizedBox(width: 12),
            Expanded(
                child: Text(
                    _results.isEmpty
                        ? 'Online search is unavailable.'
                        : 'Showing saved matches. Online search failed.',
                    style: const TextStyle(color: Colors.white70))),
            TextButton(
                onPressed: () => _performSearch(_searchController.text),
                child: Text('Retry', style: TextStyle(color: YTColors.accent))),
          ]),
        )),
      if (_results.isEmpty && !_isLoading && _error == null)
        SliverToBoxAdapter(
            child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 56, 24, 0),
          child: Column(children: [
            const Icon(Icons.search_off_rounded,
                size: 46, color: Colors.white54),
            const SizedBox(height: 12),
            const Text('No results found.',
                style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 18)),
            const SizedBox(height: 6),
            if (_currentFilter == 'All')
              const Text('Try a shorter title or an artist name.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white70))
            else
              TextButton(
                  onPressed: () {
                    _currentFilter = 'All';
                    _performSearch(_searchController.text);
                  },
                  child: Text('Search all categories',
                      style: TextStyle(color: YTColors.accent))),
          ]),
        )),
      if (_results.isNotEmpty)
        SliverToBoxAdapter(
            child: Column(children: [
          _heading('Top result'),
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: DiscoveryRow(_results.first,
                  featured: true, onTap: () => _open(_results.first))),
        ])),
      for (final group in groups.entries) ...[
        SliverToBoxAdapter(child: _heading(group.key)),
        SliverPadding(
            padding: const EdgeInsets.only(left: 16, right: 4),
            sliver: SliverList.builder(
              itemCount: group.value.length,
              itemBuilder: (context, index) {
                final item = group.value[index];
                return DiscoveryRow(item, onTap: () => _open(item));
              },
            )),
      ],
    ];
  }
}

class _MoodTile extends StatelessWidget {
  const _MoodTile(this.mood, {required this.onTap});
  final MusicMood mood;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = mood.color;
    return Material(
      clipBehavior: Clip.antiAlias,
      borderRadius: BorderRadius.circular(15),
      color: YTColors.surface,
      child: Ink(
        decoration: BoxDecoration(
            gradient: LinearGradient(
          begin: Alignment.bottomLeft,
          end: Alignment.topRight,
          colors: [color.withValues(alpha: .12), color.withValues(alpha: .45)],
        )),
        child: InkWell(
          onTap: onTap,
          child: Stack(children: [
            Positioned(
                right: -26,
                top: -22,
                child: ExcludeSemantics(
                    child: CustomPaint(
                        size: const Size.square(116),
                        painter: _RecordPainter(color)))),
            Padding(
              padding: const EdgeInsets.all(15),
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(mood.icon, size: 25, color: color),
                    const SizedBox(height: 22),
                    Text(mood.label,
                        style: const TextStyle(
                            color: Colors.white,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -.35,
                            fontSize: 17)),
                  ]),
            ),
          ]),
        ),
      ),
    );
  }
}

class _RecordPainter extends CustomPainter {
  const _RecordPainter(this.color);
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.width / 2;
    canvas.drawCircle(center, radius, Paint()..color = Colors.black54);
    final grooves = Paint()
      ..style = PaintingStyle.stroke
      ..color = color.withValues(alpha: .22);
    for (double r = radius - 3; r > 20; r -= 4) {
      canvas.drawCircle(center, r, grooves);
    }
    canvas.drawCircle(center, 18, Paint()..color = color);
    canvas.drawCircle(center, 4, Paint()..color = Colors.black87);
  }

  @override
  bool shouldRepaint(_RecordPainter oldDelegate) => color != oldDelegate.color;
}
