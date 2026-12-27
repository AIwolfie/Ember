import 'dart:async';

import 'package:equatable/equatable.dart';

abstract class HomeEvent extends Equatable {
  const HomeEvent();

  @override
  List<Object?> get props => [];
}

class HomeLoadRequested extends HomeEvent {
  final bool forceRefresh;
  final String? mood;
  final Completer<void>? completer;
  const HomeLoadRequested({
    this.forceRefresh = false,
    this.mood,
    this.completer,
  });

  @override
  List<Object?> get props => [forceRefresh, mood];
}

/// Refreshes personalized shelves in the background when user taste changes
/// (favorites, completed listens, muted artists) without jarring full reload.
class HomeSoftRefreshRequested extends HomeEvent {
  const HomeSoftRefreshRequested();
}
