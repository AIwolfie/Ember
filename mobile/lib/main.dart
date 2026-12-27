import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:audio_session/audio_session.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/audio/audio_state.dart';
import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/blocs/storage/storage_event.dart';
import 'package:ember_flutter/screens/about/about_screen.dart';
import 'package:ember_flutter/screens/download/bloc/download_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/bloc/home_state.dart';
import 'package:ember_flutter/screens/home/home_screen.dart';
import 'package:ember_flutter/screens/library/library_screen.dart';
import 'package:ember_flutter/screens/onboarding/onboarding_screen.dart';
import 'package:ember_flutter/screens/search/search_screen.dart';
import 'package:ember_flutter/screens/settings/settings_screen.dart';
import 'package:ember_flutter/services/database_service.dart';
import 'package:ember_flutter/services/update_service.dart';
import 'package:ember_flutter/theme.dart';
import 'package:ember_flutter/utils/update_checker.dart';
import 'package:ember_flutter/widgets/mini_player.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:just_audio_background/just_audio_background.dart';

Future<void> _initAudio() async {
  await JustAudioBackground.init(
    androidNotificationChannelId: 'com.example.ember.channel.audio',
    androidNotificationChannelName: 'Ember Music',
    androidNotificationOngoing: true,
    androidStopForegroundOnPause: false,
    androidShowNotificationBadge: true,
    androidNotificationIcon: 'drawable/ic_music_notification',
  );

  // Configure the global audio session for music playback before creating AudioPlayer
  // so Android audio attributes (USAGE_MEDIA / CONTENT_TYPE_MUSIC) are ready
  // immediately for Bluetooth and wired earbuds routing.
  final audioSession = await AudioSession.instance;
  await audioSession.configure(const AudioSessionConfiguration.music());
}

Future<bool> _initStorage(StorageBloc storage) async {
  await storage.init();
  final db = DatabaseService.instance;
  final needsOnboarding = await db.getCache('onboarding_done') == null;
  if (needsOnboarding) await db.setCache('onboarding_done', 'true');
  return needsOnboarding;
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final storageBloc = StorageBloc();
  final (needsOnboarding, _) =
      await (_initStorage(storageBloc), _initAudio()).wait;
  unawaited(DatabaseService.instance.pruneExpiredCache());

  // Non-blocking silent background OTA check via Shorebird
  UpdateService.instance.initBackgroundUpdate();

  runApp(
    MultiBlocProvider(
      providers: [
        BlocProvider<StorageBloc>.value(value: storageBloc),
        BlocProvider<ThemeCubit>(create: (_) => ThemeCubit()),
        BlocProvider<AudioBloc>(
          create: (_) => AudioBloc(
            onTrackStarted: (track) => storageBloc.add(StorageAddPlayHistory(track)),
          ),
        ),
        BlocProvider<DownloadBloc>(create: (_) => DownloadBloc()),
        BlocProvider<HomeBloc>(
          create: (_) => HomeBloc()..add(const HomeLoadRequested()),
        ),
      ],
      child: EmberApp(needsOnboarding: needsOnboarding),
    ),
  );
}

class EmberApp extends StatelessWidget {
  final bool needsOnboarding;
  const EmberApp({super.key, this.needsOnboarding = false});

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ThemeCubit, EmberThemeOption>(
      builder: (context, currentTheme) {
        return MaterialApp(
          title: 'Ember',
          debugShowCheckedModeBanner: false,
          theme: YTTheme.getTheme(currentTheme),
          home: needsOnboarding ? const OnboardingScreen() : const MainLayout(),
        );
      },
    );
  }
}

class MainLayout extends StatefulWidget {
  const MainLayout({super.key});

  @override
  State<MainLayout> createState() => _MainLayoutState();
}

class _MainLayoutState extends State<MainLayout> {
  int _currentIndex = 0;
  final _searchFocus = FocusNode();
  final _visited = {0};
  late final _tabs = <Widget>[
    const HomeScreen(),
    SearchScreen(focusNode: _searchFocus),
    const LibraryScreen(),
    const AboutScreen(),
  ];

  void _selectTab(int index) {
    if (index == 0 && _currentIndex != 0) {
      context.read<HomeBloc>().add(const HomeSoftRefreshRequested());
    }
    if (index != _currentIndex) {
      setState(() {
        _visited.add(index);
        _currentIndex = index;
      });
    }
    if (index == 1) {
      _searchFocus.requestFocus();
    } else {
      _searchFocus.unfocus();
    }
  }

  bool _isExitDialogOpen = false;
  StreamSubscription<bool>? _updateSub;

  Future<void> _handleBackPressed() async {
    FocusManager.instance.primaryFocus?.unfocus();

    if (_currentIndex != 0) {
      context.read<HomeBloc>().add(const HomeSoftRefreshRequested());
      setState(() {
        _currentIndex = 0;
      });
      return;
    }

    if (_isExitDialogOpen || !mounted) return;
    _isExitDialogOpen = true;
    final isPlaying =
        context.read<AudioBloc>().state.playerState?.playing ?? false;

    bool shouldExit = false;
    try {
      shouldExit = await showDialog<bool>(
            context: context,
            barrierDismissible: true,
            builder: (dialogCtx) {
              return AlertDialog(
                backgroundColor: YTColors.surface,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(20),
                  side: BorderSide(
                    color: Colors.white.withValues(alpha: 0.1),
                  ),
                ),
                title: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(8),
                      decoration: BoxDecoration(
                        color: YTColors.primary.withValues(alpha: 0.16),
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.whatshot_rounded,
                        color: YTColors.primary,
                        size: 22,
                      ),
                    ),
                    const SizedBox(width: 12),
                    const Text(
                      'Exit Ember?',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 19,
                      ),
                    ),
                  ],
                ),
                content: Text(
                  isPlaying
                      ? 'Music is currently playing. Are you sure you want to exit Ember?'
                      : 'Are you sure you want to close Ember?',
                  style: const TextStyle(
                    color: YTColors.secondary,
                    fontSize: 14,
                    height: 1.4,
                  ),
                ),
                actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(dialogCtx).pop(false),
                    style: TextButton.styleFrom(
                      foregroundColor: Colors.white70,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 10,
                      ),
                    ),
                    child: const Text(
                      'Stay',
                      style: TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  ElevatedButton(
                    onPressed: () => Navigator.of(dialogCtx).pop(true),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: YTColors.primary,
                      foregroundColor: Colors.black,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(24),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 22,
                        vertical: 10,
                      ),
                    ),
                    child: const Text(
                      'Exit',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                ],
              );
            },
          ) ??
          false;
    } finally {
      _isExitDialogOpen = false;
    }

    if (shouldExit && mounted) {
      await SystemNavigator.pop();
    }
  }

  Future<void> _requestBackgroundPlaybackPermissions() async {
    try {
      final notifStatus = await Permission.notification.status;
      if (notifStatus.isDenied) {
        await Permission.notification.request();
      }
      final prompted =
          await DatabaseService.instance.getCache('battery_opt_prompted');
      if (prompted == null) {
        await DatabaseService.instance.setCache('battery_opt_prompted', 'true');
        final batteryStatus = await Permission.ignoreBatteryOptimizations.status;
        if (!batteryStatus.isGranted) {
          await Permission.ignoreBatteryOptimizations.request();
        }
      }
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      UpdateChecker.checkForUpdate(context);
      if (Platform.isAndroid) {
        _requestBackgroundPlaybackPermissions();
      }
    });

    _updateSub = UpdateService.instance.onUpdateReady.listen((ready) {
      if (ready && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: const Text(
              'A background update has been installed! Please restart the app.',
              style: TextStyle(color: Colors.white),
            ),
            backgroundColor: const Color(0xFF1E1E1E),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(hours: 24),
            action: SnackBarAction(
              label: 'OK',
              textColor: Colors.orangeAccent,
              onPressed: () {
                ScaffoldMessenger.of(context).hideCurrentSnackBar();
              },
            ),
          ),
        );
      }
    });
  }

  @override
  void dispose() {
    _searchFocus.dispose();
    _updateSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return BlocBuilder<ThemeCubit, EmberThemeOption>(
        builder: (context, themeOption) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop) return;
          _handleBackPressed();
        },
        child: Scaffold(
        backgroundColor: YTColors.background,
        extendBody: true,
        body: Stack(
          children: [
            if (_currentIndex == 0) // Only on home screen
              BlocSelector<AudioBloc, AudioState, Color?>(
                selector: (state) => state.dominantColor,
                builder: (context, dominantColor) {
                  final topColor = dominantColor ?? const Color(0xFF6B1B1B);
                  return Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    height: 400,
                    child: AnimatedContainer(
                      duration: const Duration(seconds: 1),
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            topColor.withValues(alpha: 0.3),
                            YTColors.background,
                          ],
                          stops: const [0.0, 1.0],
                        ),
                      ),
                    ),
                  );
                },
              ),
            NestedScrollView(
              physics: const ClampingScrollPhysics(),
              headerSliverBuilder:
                  (BuildContext context, bool innerBoxIsScrolled) {
                return [
                  if (_currentIndex ==
                      0) // Only show top bar on home screen
                    SliverAppBar(
                      floating: true,
                      snap: true,
                      backgroundColor:
                          Colors.transparent, // transparent for gradient
                      surfaceTintColor: Colors.transparent,
                      title: Row(
                        children: [
                          const Icon(
                            Icons.whatshot,
                            color: Colors.orangeAccent,
                            size: 32,
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              'Ember',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context)
                                  .textTheme
                                  .displayMedium
                                  ?.copyWith(
                                    fontWeight: FontWeight.bold,
                                    letterSpacing: 1.2,
                                  ),
                            ),
                          ),
                        ],
                      ),
                      actions: [
                        BlocSelector<HomeBloc, HomeState, bool>(
                          selector: (s) => s is HomeLoaded && s.isRefreshing,
                          builder: (context, isRefreshing) {
                            return IconButton(
                              icon: isRefreshing
                                  ? SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: YTColors.primary,
                                      ),
                                    )
                                  : const Icon(
                                      Icons.refresh_rounded,
                                      color: Colors.white70,
                                    ),
                              tooltip: 'Refresh',
                              onPressed: isRefreshing
                                  ? null
                                  : () {
                                      HapticFeedback.lightImpact();
                                      final homeState =
                                          context.read<HomeBloc>().state;
                                      final activeMood = switch (homeState) {
                                        HomeLoaded() => homeState.activeMood,
                                        HomeAILoading() => homeState.targetMood,
                                        HomeError() => homeState.mood,
                                        _ => null,
                                      };
                                      context.read<HomeBloc>().add(
                                            HomeLoadRequested(
                                              forceRefresh: true,
                                              mood: activeMood,
                                            ),
                                          );
                                    },
                            );
                          },
                        ),
                        IconButton(
                          icon: const Icon(
                            Icons.search_rounded,
                            color: Colors.white,
                          ),
                          tooltip: 'Search',
                          onPressed: () => _selectTab(1),
                        ),
                        IconButton(
                          icon: const Icon(
                            Icons.settings_outlined,
                            color: Colors.white70,
                          ),
                          tooltip: 'Settings',
                          onPressed: () => showSettingsSheet(context),
                        ),
                        const SizedBox(width: 8),
                      ],
                    ),
                ];
              },
              body: IndexedStack(
                index: _currentIndex,
                children: [
                  for (var i = 0; i < _tabs.length; i++)
                    TickerMode(
                      enabled: i == _currentIndex,
                      child: _visited.contains(i) ? _tabs[i] : const SizedBox.shrink(),
                    ),
                ],
              ),
            ),
          ],
        ),
        bottomNavigationBar: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const MiniPlayer(),
            ClipRect(
              child: BackdropFilter(
                filter: ImageFilter.blur(sigmaX: 16.0, sigmaY: 16.0),
                child: BottomNavigationBar(
                  backgroundColor: YTColors.surface.withValues(alpha: 0.85),
                  elevation: 0,
                  type: BottomNavigationBarType.fixed,
                  currentIndex: _currentIndex,
                  onTap: _selectTab,
                  items: const [
                    BottomNavigationBarItem(
                      icon: Icon(Icons.home_outlined),
                      activeIcon: Icon(Icons.home_rounded),
                      label: 'Home',
                    ),
                    BottomNavigationBarItem(
                      icon: Icon(Icons.search_outlined),
                      activeIcon: Icon(Icons.search_rounded),
                      label: 'Search',
                    ),
                    BottomNavigationBarItem(
                      icon: Icon(Icons.library_music_outlined),
                      activeIcon: Icon(Icons.library_music_rounded),
                      label: 'Library',
                    ),
                    BottomNavigationBarItem(
                      icon: Icon(Icons.info_outline_rounded),
                      activeIcon: Icon(Icons.info_rounded),
                      label: 'About',
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
      );
    });
  }
}
