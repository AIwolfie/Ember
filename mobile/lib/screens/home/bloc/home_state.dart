import 'package:equatable/equatable.dart';

abstract class HomeState extends Equatable {
  const HomeState();

  @override
  List<Object?> get props => [];
}

class HomeLoading extends HomeState {}

class HomeAILoading extends HomeState {
  final String targetMood;
  const HomeAILoading(this.targetMood);

  @override
  List<Object?> get props => [targetMood];
}

class HomeLoaded extends HomeState {
  final List<Map<String, dynamic>> sections;
  final String? activeMood;
  final bool isColdStart;
  final bool isRefreshing;
  final String? refreshError;
  const HomeLoaded(
    this.sections, {
    this.activeMood,
    this.isColdStart = false,
    this.isRefreshing = false,
    this.refreshError,
  });

  @override
  List<Object?> get props => [
        sections,
        activeMood,
        isColdStart,
        isRefreshing,
        refreshError,
      ];
}

class HomeError extends HomeState {
  final String message;
  final String? mood;
  const HomeError(this.message, {this.mood});

  @override
  List<Object?> get props => [message, mood];
}
