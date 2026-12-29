import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import '../../blocs/audio/audio_bloc.dart';
import '../../blocs/audio/audio_state.dart';
import '../../theme.dart';
import '../../widgets/discovery_ui.dart';
import '../../widgets/shared_ui.dart';
import 'home_feed.dart';

List<DiscoveryTrack> _tracks(Map section) =>
    (section['tracks'] as List? ?? const [])
        .whereType<Map>()
        .map((t) => t is DiscoveryTrack
            ? t
            : t.map((k, v) => MapEntry(k.toString(), v?.toString() ?? '')))
        .toList();

class HomeShelf extends StatelessWidget {
  const HomeShelf(this.section, {super.key});
  final HomeSection section;

  @override
  Widget build(BuildContext context) {
    final title = section['title']?.toString() ?? 'Recommended';
    final layout = section['layout'];
    final mixes =
        (section['mixes'] as List? ?? const []).whereType<Map>().toList();
    final items = _tracks(section);
    if (items.isEmpty && mixes.isEmpty) return const SizedBox.shrink();
    final queue = items.where(canPlay).toList();
    final isMood = layout == 'mood_hero';
    final mood =
        MusicMood.values.where((m) => m.label == section['mood']).firstOrNull;
    final accent = mood?.color ?? YTColors.primary;
    final subtitle = isMood ? section['subtitle']?.toString() ?? '' : '';
    void open(DiscoveryTrack t) {
      if (canPlay(t)) {
        SharedUI.playFromList(context, queue, queue.indexOf(t));
      } else if (const {'album', 'artist', 'playlist', 'podcast'}
          .contains(t['type'])) {
        SharedUI.handleItemTap(context, t, const [], 0);
      }
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 22, 12, 10),
        child: Row(children: [
          Expanded(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                Semantics(
                    header: true,
                    child: Text(title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: isMood ? 26 : 21,
                            fontWeight: FontWeight.w800,
                            color: isMood ? accent : Colors.white,
                            letterSpacing: -.6,
                            height: 1.24))),
                if (subtitle.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 5),
                    child: Text(subtitle,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 14, color: Colors.white70)),
                  ),
              ])),
          if (queue.length > 1 || (isMood && queue.isNotEmpty))
            IconButton(
              tooltip: 'Play all · $title',
              style: IconButton.styleFrom(minimumSize: const Size.square(48)),
              onPressed: () => SharedUI.playFromList(context, queue, 0),
              icon: Container(
                width: isMood ? 42 : 34,
                height: isMood ? 42 : 34,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: isMood
                      ? accent
                      : Colors.white.withValues(alpha: .10),
                  border: isMood
                      ? null
                      : Border.all(
                          color: Colors.white.withValues(alpha: .14),
                          width: 1,
                        ),
                ),
                child: Icon(Icons.play_arrow_rounded,
                    color: isMood ? Colors.black : Colors.white, size: 22),
              ),
            ),
        ]),
      ),
      if (mixes.isNotEmpty)
        _MixCarousel(mixes)
      else if (layout == 'listen_again' || layout == 'quick_picks' || isMood)
        _TrackGrid(items, compact: layout == 'listen_again', open: open)
      else
        _ArtworkCarousel(items, open: open),
    ]);
  }
}

typedef _Open = void Function(DiscoveryTrack track);

class _TrackGrid extends StatelessWidget {
  const _TrackGrid(this.items, {required this.compact, required this.open});
  final List<DiscoveryTrack> items;
  final bool compact;
  final _Open open;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final rowHeight = math.max(compact ? 66.0 : 68.0,
        scaler.scale(15) * 1.25 + scaler.scale(13) * 1.3 + 24);
    return LayoutBuilder(builder: (context, box) {
      final available = box.maxWidth - 32;
      final minWidth = compact
          ? math.max(158.0, scaler.scale(14) * 11)
          : math.max(328.0, scaler.scale(15) * 20);
      final visible = (available / minWidth).floor().clamp(1, compact ? 4 : 2);
      final rows = math.min(compact ? 2 : 4, (items.length / visible).ceil());
      final columns = (items.length / rows).ceil();
      final perPage = math.min(visible, columns) * rows;
      final pages = (items.length / perPage).ceil();
      return _Pages(
        key: ValueKey((perPage, pages)),
        count: pages,
        height: rows * rowHeight,
        builder: (context, page) => Padding(
          padding: const EdgeInsets.only(left: 16, right: 6),
          child: Row(children: [
            for (var column = 0; column < perPage ~/ rows; column++)
              Expanded(
                  child: Padding(
                padding: const EdgeInsets.only(right: 10),
                child: Column(children: [
                  for (final t
                      in items.skip(page * perPage + column * rows).take(rows))
                    SizedBox(
                        height: rowHeight,
                        child: Center(
                          child: compact
                              ? _Replay(t, onTap: () => open(t))
                              : DiscoveryRow(t, onTap: () => open(t)),
                        )),
                ]),
              )),
          ]),
        ),
      );
    });
  }
}

/// Snap complete rows into view and show how many pages remain.
class _Pages extends StatefulWidget {
  const _Pages(
      {super.key,
      required this.count,
      required this.height,
      required this.builder});
  final int count;
  final double height;
  final IndexedWidgetBuilder builder;

  @override
  State<_Pages> createState() => _PagesState();
}

class _PagesState extends State<_Pages> {
  final _controller = PageController(keepPage: false);
  int _current = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.count == 1) return widget.builder(context, 0);
    return Column(children: [
      SizedBox(
          height: widget.height,
          child: PageView.builder(
            controller: _controller,
            itemCount: widget.count,
            allowImplicitScrolling: true,
            onPageChanged: (page) => setState(() => _current = page),
            itemBuilder: widget.builder,
          )),
      Semantics(
        label: 'Page ${_current + 1} of ${widget.count}',
        child: Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              for (int i = 0; i < widget.count; i++)
                Container(
                    height: 5,
                    width: i == _current ? 16 : 5,
                    margin: const EdgeInsets.symmetric(horizontal: 3),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(5),
                      color: i == _current ? YTColors.primary : Colors.white38,
                    )),
            ])),
      ),
    ]);
  }
}

class _Replay extends StatelessWidget {
  const _Replay(this.track, {required this.onTap});
  final DiscoveryTrack track;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final id = track['videoId'] ?? '';
    return BlocSelector<AudioBloc, AudioState, bool>(
      selector: (s) => id.isNotEmpty && s.currentTrack?['videoId'] == id,
      builder: (context, isCurrent) {
        return Material(
          color: Colors.transparent,
          child: Ink(
            decoration: BoxDecoration(
              color: isCurrent
                  ? YTColors.primary.withValues(alpha: .14)
                  : Colors.white.withValues(alpha: .075),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: isCurrent
                    ? YTColors.primary.withValues(alpha: .5)
                    : Colors.white.withValues(alpha: .07),
                width: 1,
              ),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: onTap,
              onTapDown: canPlay(track)
                  ? (_) => context.read<AudioBloc>().prepareTrack(track)
                  : null,
              onLongPress: canPlay(track)
                  ? () => SharedUI.showTrackOptions(context, track)
                  : null,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 5),
                child: Row(children: [
                  DiscoveryCover(track, size: 48, radius: 8),
                  const SizedBox(width: 10),
                  Expanded(
                      child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                        Text(track['title'] ?? 'Untitled',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                color:
                                    isCurrent ? YTColors.primary : Colors.white,
                                fontSize: 14,
                                fontWeight: FontWeight.w700,
                                height: 1.25)),
                        const SizedBox(height: 2),
                        Text(track['artist'] ?? '',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 12,
                                height: 1.3)),
                      ])),
                  const SizedBox(width: 4),
                ]),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ArtworkCarousel extends StatelessWidget {
  const _ArtworkCarousel(this.items, {required this.open});
  final List<DiscoveryTrack> items;
  final _Open open;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final artists = items.every((t) => t['type'] == 'artist');
    final size = (MediaQuery.sizeOf(context).width * (artists ? .28 : .385))
        .clamp(artists ? 102.0 : 132.0, artists ? 146.0 : 188.0);
    return SizedBox(
      height: size +
          18 +
          scaler.scale(15) * 1.4 +
          (artists ? 0 : scaler.scale(13) * 1.45),
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        scrollDirection: Axis.horizontal,
        itemCount: items.length,
        separatorBuilder: (context, index) => const SizedBox(width: 14),
        itemBuilder: (context, i) {
          final t = items[i];
          final subtitle = t['type'] == 'artist'
              ? 'Artist'
              : t['type'] == 'album'
                  ? 'Album · ${t['artist'] ?? ''}'
                  : t['type'] == 'playlist'
                      ? 'Playlist'
                      : t['artist'] ?? '';
          return SizedBox(
              width: size,
              child: InkWell(
                onTap: () => open(t),
                onTapDown: canPlay(t)
                    ? (_) => context.read<AudioBloc>().prepareTrack(t)
                    : null,
                onLongPress: canPlay(t)
                    ? () => SharedUI.showTrackOptions(context, t)
                    : null,
                borderRadius: BorderRadius.circular(12),
                child: Column(
                    crossAxisAlignment: artists
                        ? CrossAxisAlignment.center
                        : CrossAxisAlignment.start,
                    children: [
                      DiscoveryCover(t, size: size, radius: 12),
                      const SizedBox(height: 9),
                      Text(t['title'] ?? 'Untitled',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              height: 1.25)),
                      if (!artists) ...[
                        const SizedBox(height: 3),
                        Text(subtitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 13,
                                height: 1.3)),
                      ],
                    ]),
              ));
        },
      ),
    );
  }
}

class _MixCarousel extends StatelessWidget {
  const _MixCarousel(this.mixes);
  final List<Map> mixes;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final width = (MediaQuery.sizeOf(context).width * .56).clamp(184.0, 252.0);
    final height = width + scaler.scale(13) * 2.8 + 14;
    return SizedBox(
        height: height,
        child: ListView.separated(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          scrollDirection: Axis.horizontal,
          itemCount: mixes.length,
          separatorBuilder: (context, i) => const SizedBox(width: 14),
          itemBuilder: (context, i) {
            final mix = mixes[i];
            final tracks = _tracks(mix).where(canPlay).toList();
            if (tracks.isEmpty) return const SizedBox.shrink();
            final accent = MusicMood.values[i % MusicMood.values.length].color;
            return SizedBox(
                width: width,
                child: InkWell(
                  onTap: () => SharedUI.playFromList(context, tracks, 0),
                  onTapDown: (_) =>
                      context.read<AudioBloc>().prepareTrack(tracks.first),
                  borderRadius: BorderRadius.circular(16),
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: .10),
                              width: 1,
                            ),
                          ),
                          child: ClipRRect(
                              borderRadius: BorderRadius.circular(16),
                              child: SizedBox.square(
                                  dimension: width,
                                child: Stack(fit: StackFit.expand, children: [
                                  Column(children: [
                                    for (var row = 0; row < 2; row++)
                                      Row(children: [
                                        for (var col = 0; col < 2; col++)
                                          DiscoveryCover(
                                              tracks[(row * 2 + col) %
                                                  tracks.length],
                                              size: width / 2,
                                              radius: 0,
                                              showPlaying: false),
                                      ]),
                                  ]),
                                  DecoratedBox(
                                      decoration: BoxDecoration(
                                          gradient: LinearGradient(
                                    begin: Alignment.topCenter,
                                    end: Alignment.bottomCenter,
                                    colors: [
                                      Colors.transparent,
                                      accent.withValues(alpha: .12),
                                      Colors.black87
                                    ],
                                    stops: const [0, .48, 1],
                                  ))),
                                  Positioned(
                                      bottom: 12,
                                      left: 12,
                                      right: 12,
                                      child: Row(children: [
                                        Expanded(
                                            child: Text(mix['title'] ?? 'Mix',
                                                maxLines: 2,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                    color: Colors.white,
                                                    fontSize: 21,
                                                    height: 1.1,
                                                    fontWeight: FontWeight.w800,
                                                    letterSpacing: -.6))),
                                        CircleAvatar(
                                            radius: 18,
                                            backgroundColor: accent,
                                            child: const Icon(
                                                Icons.play_arrow_rounded,
                                                color: Colors.black,
                                                semanticLabel: 'Play mix')),
                                      ])),
                                ]))),
                        ),
                        const SizedBox(height: 9),
                        Text(mix['subtitle'] ?? '',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white70,
                                fontSize: 13,
                                height: 1.3)),
                      ]),
                ));
          },
        ));
  }
}
