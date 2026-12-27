import 'dart:ui';

import 'package:equatable/equatable.dart';
import 'package:just_audio/just_audio.dart';

class AudioState extends Equatable {
  final List<Map<String, String>> queue;
  final int nativeIndexOffset;
  final Map<String, String>? currentTrack;
  final Color? dominantColor;
  final dynamic playerState; // just_audio PlayerState
  final int? resumePositionMs;
  final bool isFetchingStream;
  final bool shuffleEnabled;
  final LoopMode loopMode;

  const AudioState({
    this.queue = const [],
    this.nativeIndexOffset = 0,
    this.currentTrack,
    this.dominantColor,
    this.playerState,
    this.resumePositionMs,
    this.isFetchingStream = false,
    this.shuffleEnabled = false,
    this.loopMode = LoopMode.off,
  });

  AudioState copyWith({
    List<Map<String, String>>? queue,
    int? nativeIndexOffset,
    Map<String, String>? currentTrack,
    Color? dominantColor,
    dynamic playerState,
    int? resumePositionMs,
    bool? isFetchingStream,
    bool? shuffleEnabled,
    LoopMode? loopMode,
  }) {
    return AudioState(
      queue: queue ?? this.queue,
      nativeIndexOffset: nativeIndexOffset ?? this.nativeIndexOffset,
      currentTrack: currentTrack ?? this.currentTrack,
      dominantColor: dominantColor ?? this.dominantColor,
      playerState: playerState ?? this.playerState,
      resumePositionMs: resumePositionMs ?? this.resumePositionMs,
      isFetchingStream: isFetchingStream ?? this.isFetchingStream,
      shuffleEnabled: shuffleEnabled ?? this.shuffleEnabled,
      loopMode: loopMode ?? this.loopMode,
    );
  }

  // Helper method for properly nullifying currentTrack/dominantColor without confusing copyWith defaults
  AudioState copyWithNullified({
    bool currentTrack = false,
    bool dominantColor = false,
  }) {
    return AudioState(
      queue: queue,
      nativeIndexOffset: nativeIndexOffset,
      playerState: playerState,
      currentTrack: currentTrack ? null : this.currentTrack,
      dominantColor: dominantColor ? null : this.dominantColor,
      isFetchingStream: isFetchingStream,
      shuffleEnabled: shuffleEnabled,
      loopMode: loopMode,
    );
  }

  @override
  List<Object?> get props => [
    queue,
    nativeIndexOffset,
    currentTrack,
    dominantColor,
    playerState,
    resumePositionMs,
    isFetchingStream,
    shuffleEnabled,
    loopMode,
  ];
}
