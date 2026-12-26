import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:shimmer/shimmer.dart';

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
import 'package:ember_flutter/screens/artist/artist_screen.dart';
import 'package:ember_flutter/screens/playlist/playlist_screen.dart';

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
  String _currentFilter = 'All';
  int _searchGen = 0;
  Timer? _debounce;
  Timer? _prepareTimer;
  int _previousLength = 0;
  int _activeSearches = 0;
  Future<void> Function()? _waitingSearch;
  StorageState? _indexedLibrary;
  List<Map<String, dynamic>>? _indexedDownloads;
  HomeState? _indexedHome;
  late SearchIndex _libraryIndex;
  SearchIndex _homeIndex = SearchIndex(const []);
  String? _error;

  final List<String> _filters = [
    'All',
    'Songs',
    'Artists',
    'Playlists',
  ];

  @override
  void dispose() {
    _debounce?.cancel();
    _prepareTimer?.cancel();
    _waitingSearch = null;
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
        ...?downloads?.map((d) => d['trackData']).whereType<Map<String, String>>(),
        ...library.playlists.values.expand((tracks) => tracks),
      ]);
    }
    return _libraryIndex.matches(query, filterType: filter);
  }

  List<Map<String, String>> _previewMatches(String query, String? filter) {
    final home = context.read<HomeBloc?>()?.state;
    if (!identical(_indexedHome, home)) {
      _indexedHome = home;
      _homeIndex = SearchIndex([
        if (home is HomeLoaded)
          for (final section in home.sections)
            for (final row in (section['tracks'] as List? ?? const []).whereType<Map>())
              row.map((k,v) => MapEntry(k.toString(), v?.toString() ?? '')),
      ]);
    }
    final recent = PythonService.recentSearchIndex;
    return [
      ...recent.matches(query, filterType: filter),
      ..._homeIndex.matches(query, filterType: filter),
    ];
  }

  void _performSearch(String query, {bool saveToHistory = true, bool debounce = false}) {
    _debounce?.cancel();
    _prepareTimer?.cancel();
    _waitingSearch = null;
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

    final filter = _currentFilter == 'All' ? null : _currentFilter.toLowerCase();
    final cached = PythonService.getCachedSearch(cleanQuery, filterType: filter);
    final local = _libraryMatches(cleanQuery, filter);
    final preview = cached == null ? _previewMatches(cleanQuery, filter) : const <Map<String, String>>[];

    void showResults(List<Map<String, String>>? remote, {String? error}) {
      if (!mounted || gen != _searchGen) return;
      final matches = SearchAlgorithm.optimizeResults([...(remote ?? preview), ...local], cleanQuery);
      if (saveToHistory && remote != null && matches.isNotEmpty) {
        context.read<StorageBloc>().add(StorageAddSearch(cleanQuery));
      }
      setState(() {
        _hasSearched = true;
        _isLoading = remote == null && error == null;
        _results = matches;
        _error = error;
      });
      if (remote != null && matches.isNotEmpty && (saveToHistory || cleanQuery.length >= 3)) {
        final top = matches.first;
        if (top['type'] == 'song' || top['type'] == 'video') {
          _prepareTimer = Timer(Duration(milliseconds: saveToHistory ? 0 : 140), () {
            if (!mounted || gen != _searchGen) return;
            unawaited(context.read<AudioBloc>().prepareTrack(top, speculative: true));
          });
        }
      }
    }

    showResults(cached);
    if (cached != null) return;
    Future<void> fetch() async {
      _activeSearches++;
      try {
        final result = await PythonService.search(
          cleanQuery,
          filterType: filter,
          interactive: true,
        );
        showResults(result.data, error: result.error);
      } finally {
        _activeSearches--;
        final next = _waitingSearch;
        _waitingSearch = null;
        if (mounted && next != null) unawaited(next());
      }
    }

    void dispatch() {
      // Android has two search workers. Keep only the latest waiting query
      // here so a burst of prefixes can't fill a native FIFO queue.
      if (_activeSearches < 2) {
        unawaited(fetch());
      } else {
        _waitingSearch = fetch;
      }
    }

    if (debounce && !pasted) {
      final delay = cleanQuery.length < 3 ? 140 : 75;
      _debounce = Timer(Duration(milliseconds: delay), dispatch);
    } else {
      dispatch();
    }
  }

  void _handleResultTap(Map<String, String> track, String type) {
    _prepareTimer?.cancel();
    FocusScope.of(context).unfocus();
    if (type == 'artist') {
      Navigator.push(
        context,
        MaterialPageRoute(builder: (_) => ArtistScreen(artistInfo: track)),
      );
      return;
    } else if (type == 'playlist' || type == 'album') {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PlaylistScreen(
            playlistName: track['title'] ?? 'Playlist',
            remoteIdentifier: track['browseId'] ?? track['videoId'],
          ),
        ),
      );
      return;
    }

    SharedUI.playFromList(context, [track], 0);
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ThemeCubit, EmberThemeOption>(
      builder: (context, themeOption) {
        return Scaffold(
          backgroundColor: YTColors.background,
          appBar: _buildModernAppBar(),
          body: _buildMainContent(),
        );
      },
    );
  }

  PreferredSizeWidget _buildModernAppBar() {
    return AppBar(
        titleSpacing: 16,
        toolbarHeight: 64,
        backgroundColor: YTColors.background,
        elevation: 0,
        automaticallyImplyLeading: false, // No leading back button needed in main search tab
        title: Padding(
          padding: const EdgeInsets.only(right: 16.0),
          child: Material(
            color: Colors.transparent,
            child: Container(
                height: 48,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(24),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _searchController,
                        focusNode: widget.focusNode,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w500,
                        ),
                        textInputAction: TextInputAction.search,
                        decoration: const InputDecoration(
                          hintText: 'Songs, albums, artists...',
                          hintStyle: TextStyle(
                            color: Colors.white54,
                            fontSize: 16,
                          ),
                          border: InputBorder.none,
                          contentPadding: EdgeInsets.only(left: 20, bottom: 4),
                        ),
                        onSubmitted: _performSearch,
                        onChanged: (q) => _performSearch(q, saveToHistory: false, debounce: true),
                      ),
                    ),
                    ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _searchController,
                      builder: (context, value, child) {
                        if (value.text.isEmpty) {
                          return Container(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            child: const Icon(
                              Icons.search,
                              color: Colors.white54,
                              size: 20,
                            ),
                          );
                        }
                        return Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              icon: const Icon(
                                Icons.clear,
                                color: Colors.white70,
                                size: 20,
                              ),
                              onPressed: () {
                                _searchController.clear();
                                _performSearch('');
                              },
                            ),
                          ],
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(56),
          child: Container(
            decoration: const BoxDecoration(
              border: Border(bottom: BorderSide(color: Colors.white10)),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: _filters.map((filter) {
                    final isSelected = _currentFilter == filter;
                    return InkWell(
                      onTap: () {
                        if (_currentFilter != filter) {
                          setState(() => _currentFilter = filter);
                          _performSearch(_searchController.text, saveToHistory: false);
                        }
                      },
                      borderRadius: BorderRadius.circular(8),
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: isSelected ? Colors.white : Colors.white.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isSelected ? Colors.white : Colors.white10,
                          ),
                        ),
                        child: Text(
                          filter,
                          style: TextStyle(
                            color: isSelected ? Colors.black : Colors.white,
                            fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                            fontSize: 13,
                            letterSpacing: -0.3,
                          ),
                        ),
                      ),
                    );
                  }).toList(),
                ),
              ),
            ),
          ),
        ));
  }

  Widget _buildSearchSkeleton() {
    return Shimmer.fromColors(
      baseColor: Colors.white.withValues(alpha: 0.04),
      highlightColor: Colors.white.withValues(alpha: 0.12),
      child: ListView.builder(
        padding: const EdgeInsets.only(bottom: 120, top: 0),
        itemCount: 8,
        itemBuilder: (context, index) {
          if (index == 0) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 24, 16, 12),
                  child: Container(height: 28, width: 140, decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(4))),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16.0),
                  child: Container(
                    height: 120,
                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(20)),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 32, 16, 12),
                  child: Container(height: 24, width: 120, decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(4))),
                ),
              ],
            );
          }
          return Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(8)),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(width: 180, height: 16, decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(4))),
                      const SizedBox(height: 8),
                      Container(width: 100, height: 14, decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(4))),
                    ],
                  ),
                ),
                const SizedBox(width: 16),
                Container(width: 24, height: 24, decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle)),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildMainContent() {
    if (_isLoading && _results.isEmpty) {
      return _buildSearchSkeleton();
    }

    if (!_hasSearched) {
      return _HistorySliver(
        searchController: _searchController,
        onSearch: _performSearch,
      );
    }

    if (_results.isEmpty && _error != null) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text(_error!, textAlign: TextAlign.center),
          TextButton(
            onPressed: () => _performSearch(_searchController.text),
            child: const Text('Retry'),
          ),
        ]),
      );
    }

    if (_results.isEmpty) {
      return const Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(Icons.search_off, size: 64, color: Colors.white24),
            SizedBox(height: 16),
            Text(
              'No results found.',
              style: TextStyle(
                color: Colors.white54,
                fontSize: 18,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.only(bottom: 120),
      itemCount: _results.length,
      itemBuilder: (context, index) {
        final track = _results[index];
        final type = track['type'] ?? 'song';

        if (index == 0) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_isLoading) const LinearProgressIndicator(minHeight: 2),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 24, 16, 12),
                child: Text(
                  _isLoading || _error != null ? 'Matching results' : 'Top result',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 24,
                    fontWeight: FontWeight.w900,
                    letterSpacing: -0.5,
                  ),
                ),
              ),
              _TopResultCard(
                track: track,
                type: type,
                onTap: (t, type) => _handleResultTap(t, type),
              ),
              if (_results.length > 1)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 32, 16, 12),
                  child: Text(
                    'More results',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                      letterSpacing: -0.5,
                    ),
                  ),
                ),
            ],
          );
        }
        return _StandardListItem(
          track: track,
          type: type,
          onTap: (t, type) => _handleResultTap(t, type),
        );
      },
    );
  }
}

class _TopResultCard extends StatelessWidget {
  final Map<String, String> track;
  final String type;
  final void Function(Map<String, String>, String) onTap;

  const _TopResultCard({
    required this.track,
    required this.type,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    bool isArtist = type == 'artist';
    bool showPlayOverlay = type == 'song' || type == 'video' || type == 'album' || type == 'playlist';

    final targetId = track['videoId'] ?? '';
    return BlocBuilder<AudioBloc, AudioState>(
      buildWhen: (prev, curr) {
        if (targetId.isEmpty) return false;
        final prevActive = prev.currentTrack?['videoId'] == targetId;
        final currActive = curr.currentTrack?['videoId'] == targetId;
        if (!prevActive && !currActive) return false;
        return prevActive != currActive ||
            prev.playerState?.playing != curr.playerState?.playing ||
            prev.isFetchingStream != curr.isFetchingStream;
      },
      builder: (context, audioState) {
        final isActive = (type == 'song' || type == 'video') &&
            (track['videoId'] ?? '').isNotEmpty &&
            audioState.currentTrack?['videoId'] == track['videoId'];
        final isPlaying = audioState.playerState?.playing ?? false;
        final isBusy = audioState.isFetchingStream;

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16.0),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTapDown: (_) => context.read<AudioBloc>().prepareTrack(track),
              onTap: () => onTap(track, type),
              borderRadius: BorderRadius.circular(20),
              highlightColor: Colors.white10,
              child: Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: YTColors.surfaceLight,
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: isActive ? YTColors.primary.withValues(alpha: 0.7) : Colors.white10,
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Stack(
                      alignment: Alignment.center,
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(isArtist ? 44 : 12),
                          child: CachedNetworkImage(
                            imageUrl: track['artworkUrl'] ?? '',
                            width: 88,
                            height: 88,
                            memCacheWidth: 240,
                            fit: BoxFit.cover,
                            placeholder: (c, u) => Container(
                              width: 88,
                              height: 88,
                              color: Colors.black26,
                            ),
                            errorWidget: (c, e, s) => Container(
                              width: 88,
                              height: 88,
                              color: Colors.black26,
                              child: const Icon(
                                Icons.music_note,
                                color: Colors.white54,
                                size: 32,
                              ),
                            ),
                          ),
                        ),
                        if (isActive)
                          Container(
                            width: 40,
                            height: 40,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.72),
                              shape: BoxShape.circle,
                            ),
                            child: isBusy
                                ? Padding(
                                    padding: const EdgeInsets.all(10),
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2.2,
                                      color: YTColors.primary,
                                    ),
                                  )
                                : Icon(
                                    isPlaying ? Icons.equalizer : Icons.pause_rounded,
                                    color: YTColors.primary,
                                    size: 22,
                                  ),
                          )
                        else if (showPlayOverlay)
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.6),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.play_arrow,
                              color: Colors.white,
                              size: 22,
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            track['title'] ?? 'Unknown',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: isActive ? YTColors.primary : Colors.white,
                              fontSize: 18,
                              fontWeight: FontWeight.bold,
                              height: 1.2,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            SearchAlgorithm.getSubtitle(
                              track,
                              type,
                              isTopCard: true,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 16,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (type == 'song' || type == 'video')
                      IconButton(
                        icon: const Icon(Icons.more_vert, color: Colors.white70),
                        onPressed: () => SharedUI.showTrackOptions(context, track),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _StandardListItem extends StatelessWidget {
  final Map<String, String> track;
  final String type;
  final void Function(Map<String, String>, String) onTap;

  const _StandardListItem({
    required this.track,
    required this.type,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    bool isArtist = type == 'artist';
    final targetId = track['videoId'] ?? '';
    return BlocBuilder<AudioBloc, AudioState>(
      buildWhen: (prev, curr) {
        if (targetId.isEmpty) return false;
        final prevActive = prev.currentTrack?['videoId'] == targetId;
        final currActive = curr.currentTrack?['videoId'] == targetId;
        if (!prevActive && !currActive) return false;
        return prevActive != currActive ||
            prev.playerState?.playing != curr.playerState?.playing ||
            prev.isFetchingStream != curr.isFetchingStream;
      },
      builder: (context, audioState) {
        final isActive = (type == 'song' || type == 'video') &&
            (track['videoId'] ?? '').isNotEmpty &&
            audioState.currentTrack?['videoId'] == track['videoId'];
        final isPlaying = audioState.playerState?.playing ?? false;
        final isBusy = audioState.isFetchingStream;

        return InkWell(
          onTapDown: (_) => context.read<AudioBloc>().prepareTrack(track),
          onTap: () => onTap(track, type),
          onLongPress: (type == 'song' || type == 'video') ? () => SharedUI.showTrackOptions(context, track) : null,
          splashColor: Colors.white12,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(
              children: [
                Stack(
                  alignment: Alignment.center,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(isArtist ? 28 : 8),
                      child: CachedNetworkImage(
                        imageUrl: track['artworkUrl'] ?? '',
                        width: 56,
                        height: 56,
                        memCacheWidth: 160,
                        fit: BoxFit.cover,
                        placeholder: (c, u) => Container(
                          width: 56,
                          height: 56,
                          color: YTColors.surfaceLight,
                        ),
                        errorWidget: (c, e, s) => Container(
                          width: 56,
                          height: 56,
                          color: YTColors.surface,
                          child: const Icon(Icons.music_note, color: Colors.white54),
                        ),
                      ),
                    ),
                    if (isActive)
                      Container(
                        width: 56,
                        height: 56,
                        decoration: BoxDecoration(
                          color: Colors.black54,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: Center(
                          child: isBusy
                              ? SizedBox(
                                  width: 20,
                                  height: 20,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: YTColors.primary,
                                  ),
                                )
                              : Icon(
                                  isPlaying ? Icons.equalizer : Icons.pause_rounded,
                                  color: YTColors.primary,
                                  size: 24,
                                ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        track['title'] ?? 'Unknown',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: isActive ? YTColors.primary : Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          if (type == 'song' || type == 'video')
                            Icon(
                              Icons.music_note,
                              size: 14,
                              color: isActive ? YTColors.primary : YTColors.secondary,
                            ),
                          if (type == 'song' || type == 'video') const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              SearchAlgorithm.getSubtitle(
                                track,
                                type,
                                isTopCard: false,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: YTColors.secondary,
                                fontSize: 14,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                if (type == 'song' || type == 'video')
                  IconButton(
                    icon: const Icon(Icons.more_vert, color: Colors.white54),
                    onPressed: () => SharedUI.showTrackOptions(context, track),
                  ),
                if (isArtist)
                  const Padding(
                    padding: EdgeInsets.only(right: 8.0, left: 8.0),
                    child: Icon(
                      Icons.arrow_forward_ios,
                      color: Colors.white24,
                      size: 16,
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _HistorySliver extends StatelessWidget {
  final TextEditingController searchController;
  final void Function(String) onSearch;

  const _HistorySliver({
    required this.searchController,
    required this.onSearch,
  });

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<StorageBloc, StorageState>(
      builder: (context, storageState) {
        final history = storageState.searchHistory;

        if (history.isEmpty) {
          return const Center(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.youtube_searched_for,
                  size: 72,
                  color: Colors.white10,
                ),
                SizedBox(height: 16),
                Text(
                  'Search for your favorites',
                  style: TextStyle(
                    color: Colors.white54,
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                SizedBox(height: 8),
                Text(
                  'Songs, albums, artists and more.',
                  style: TextStyle(color: Colors.white38, fontSize: 14),
                ),
              ],
            ),
          );
        }

        return ListView(
          padding: const EdgeInsets.only(bottom: 120),
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 16.0,
                vertical: 12.0,
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Text(
                    'Recent searches',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 18,
                    ),
                  ),
                  TextButton(
                    onPressed: () => context.read<StorageBloc>().add(StorageClearSearch()),
                    style: TextButton.styleFrom(
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(50, 30),
                    ),
                    child: Text(
                      'Clear',
                      style: TextStyle(
                        color: YTColors.primary,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16.0),
              child: Wrap(
                spacing: 8.0,
                runSpacing: 12.0,
                children: history.take(15).map((q) {
                  return InkWell(
                    onTap: () {
                      searchController.text = q;
                      onSearch(q);
                    },
                    borderRadius: BorderRadius.circular(8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.08),
                        border: Border.all(color: Colors.white10),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.history,
                            color: Colors.white54,
                            size: 16,
                          ),
                          const SizedBox(width: 8),
                          Text(
                            q,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                }).toList(),
              ),
            ),
          ],
        );
      },
    );
  }
}
