import 'package:equatable/equatable.dart';

abstract class AudioEvent extends Equatable {
  const AudioEvent();

  @override
  List<Object?> get props => [];
}

class AudioPlayQueue extends AudioEvent {
  final List<Map<String, String>> tracks;
  final int startIndex;
  final Duration? initialPosition;
  final bool isRecovery;

  const AudioPlayQueue(
    this.tracks, {
    this.startIndex = 0,
    this.initialPosition,
    this.isRecovery = false,
  });

  @override
  List<Object?> get props => [tracks, startIndex, initialPosition, isRecovery];
}

class AudioPause extends AudioEvent {}

class AudioResume extends AudioEvent {}

class AudioStop extends AudioEvent {}

class AudioClear extends AudioEvent {}

class AudioSeekToNext extends AudioEvent {}

class AudioSeekToPrevious extends AudioEvent {}

class AudioJumpToQueueIndex extends AudioEvent {
  final int targetIndex;
  const AudioJumpToQueueIndex(this.targetIndex);

  @override
  List<Object?> get props => [targetIndex];
}

class AudioPlayerStateChanged extends AudioEvent {
  final dynamic playerState; // just_audio PlayerState
  const AudioPlayerStateChanged(this.playerState);
  @override
  List<Object?> get props => [playerState];
}

class AudioCurrentIndexChanged extends AudioEvent {
  final int? index;
  const AudioCurrentIndexChanged(this.index);
  @override
  List<Object?> get props => [index];
}

class AudioDominantColorUpdated extends AudioEvent {
  final dynamic color; // dart:ui Color
  const AudioDominantColorUpdated(this.color);
}

class AudioUpdateQueue extends AudioEvent {
  final List<Map<String, String>> newQueue;
  final List<Map<String, String>> baseQueue;
  final int generation;
  const AudioUpdateQueue(this.newQueue, this.baseQueue, this.generation);
  @override
  List<Object?> get props => [newQueue, baseQueue, generation];
}

class AudioPlayNext extends AudioEvent {
  final Map<String, String> track;
  const AudioPlayNext(this.track);
  @override
  List<Object?> get props => [track];
}

class AudioAddToQueue extends AudioEvent {
  final Map<String, String> track;
  const AudioAddToQueue(this.track);
  @override
  List<Object?> get props => [track];
}

class AudioSetResumeState extends AudioEvent {
  final Map<String, String> track;
  final int positionMs;
  const AudioSetResumeState(this.track, this.positionMs);
  @override
  List<Object?> get props => [track, positionMs];
}

class AudioToggleShuffle extends AudioEvent {}

class AudioCycleRepeatMode extends AudioEvent {}

class AudioReorderQueue extends AudioEvent {
  final int oldIndex;
  final int newIndex;
  const AudioReorderQueue(this.oldIndex, this.newIndex);
  @override
  List<Object?> get props => [oldIndex, newIndex];
}
