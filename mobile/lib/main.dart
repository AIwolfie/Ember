import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:audio_session/audio_session.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:ember_flutter/blocs/audio/audio_bloc.dart';
import 'package:ember_flutter/blocs/storage/storage_bloc.dart';
import 'package:ember_flutter/blocs/storage/storage_event.dart';
import 'package:ember_flutter/screens/about/about_screen.dart';
import 'package:ember_flutter/screens/download/bloc/download_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_bloc.dart';
import 'package:ember_flutter/screens/home/bloc/home_event.dart';
import 'package:ember_flutter/screens/home/home_screen.dart';
import 'package:ember_flutter/screens/library/library_screen.dart';
import 'package:ember_flutter/screens/onboarding/onboarding_screen.dart';
import 'package:ember_flutter/screens/search/search_screen.dart';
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
  final _pageController = PageController(initialPage: 0);
  final _visited = <int>{0};
  bool _pendingSearchFocus = false;

  late final _tabs = <Widget>[
    HomeScreen(onSearchTap: () => _selectTab(1, focusSearch: true)),
    SearchScreen(focusNode: _searchFocus),
    const LibraryScreen(),
    const AboutScreen(),
  ];

  static const _navItems = <({String label, IconData icon, IconData activeIcon})>[
    (
      label: 'Home',
      icon: Icons.home_outlined,
      activeIcon: Icons.home_rounded,
    ),
    (
      label: 'Search',
      icon: Icons.search_outlined,
      activeIcon: Icons.search_rounded,
    ),
    (
      label: 'Library',
      icon: Icons.library_music_outlined,
      activeIcon: Icons.library_music_rounded,
    ),
    (
      label: 'About',
      icon: Icons.info_outline_rounded,
      activeIcon: Icons.info_rounded,
    ),
  ];

  void _onPageChanged(int index) {
    if (index == 0 && _currentIndex != 0) {
      context.read<HomeBloc>().add(const HomeSoftRefreshRequested());
    }
    if (index != _currentIndex || !_visited.contains(index)) {
      setState(() {
        _visited.add(index);
        _currentIndex = index;
      });
    }
    if (index == 1 && _pendingSearchFocus) {
      _pendingSearchFocus = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _currentIndex == 1) {
          _searchFocus.requestFocus();
        }
      });
    } else if (index != 1) {
      _pendingSearchFocus = false;
      _searchFocus.unfocus();
    }
  }

  void _selectTab(int index, {bool focusSearch = false}) {
    if (index < 0 || index >= _tabs.length) return;
    HapticFeedback.selectionClick();
    final start = math.min(_currentIndex, index);
    final end = math.max(_currentIndex, index);
    setState(() {
      for (var i = start; i <= end; i++) {
        _visited.add(i);
      }
    });

    if (index == 0 && _currentIndex != 0) {
      context.read<HomeBloc>().add(const HomeSoftRefreshRequested());
    }

    _pendingSearchFocus = index == 1 && focusSearch;
    if (index != 1) {
      _searchFocus.unfocus();
    }

    if (index == _currentIndex) {
      if (index == 1 && focusSearch) {
        _searchFocus.requestFocus();
      }
      return;
    }

    final distance = (index - _currentIndex).abs();
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (_pageController.hasClients) {
      if (reduceMotion) {
        _pageController.jumpToPage(index);
      } else {
        _pageController.animateToPage(
          index,
          duration: Duration(milliseconds: 280 + (distance * 60)),
          curve: Curves.easeOutCubic,
        );
      }
    }

    if (index == 1 && focusSearch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _currentIndex == 1 && _searchFocus.canRequestFocus) {
          _pendingSearchFocus = false;
          _searchFocus.requestFocus();
        }
      });
    }
  }

  bool _isExitDialogOpen = false;
  StreamSubscription<bool>? _updateSub;

  Future<void> _handleBackPressed() async {
    FocusManager.instance.primaryFocus?.unfocus();

    if (_currentIndex != 0) {
      _selectTab(0);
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
    _pageController.dispose();
    _searchFocus.dispose();
    _updateSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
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
            body: PageView.builder(
              controller: _pageController,
              itemCount: _tabs.length,
              onPageChanged: _onPageChanged,
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              itemBuilder: (context, index) {
                final child = _visited.contains(index) || index == _currentIndex
                    ? _KeepAliveTab(child: _tabs[index])
                    : const SizedBox.shrink();

                if (reduceMotion) return child;

                return AnimatedBuilder(
                  animation: _pageController,
                  child: child,
                  builder: (context, pageChild) {
                    final page = (_pageController.hasClients &&
                            _pageController.position.hasContentDimensions)
                        ? (_pageController.page ?? _currentIndex.toDouble())
                        : _currentIndex.toDouble();
                    final delta = (page - index).abs().clamp(0.0, 1.0);
                    final scale = 1.0 - (delta * 0.045);
                    final opacity = 1.0 - (delta * 0.34);

                    return RepaintBoundary(
                      child: Opacity(
                        opacity: opacity,
                        child: Transform.scale(
                          scale: scale,
                          child: pageChild,
                        ),
                      ),
                    );
                  },
                );
              },
            ),
            bottomNavigationBar: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const MiniPlayer(floating: true),
                _GlassBottomNavBar(
                  controller: _pageController,
                  currentIndex: _currentIndex,
                  items: _navItems,
                  onTap: (index) => _selectTab(index, focusSearch: index == 1),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _KeepAliveTab extends StatefulWidget {
  const _KeepAliveTab({required this.child});
  final Widget child;

  @override
  State<_KeepAliveTab> createState() => _KeepAliveTabState();
}

class _KeepAliveTabState extends State<_KeepAliveTab>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

class _GlassBottomNavBar extends StatelessWidget {
  const _GlassBottomNavBar({
    required this.controller,
    required this.currentIndex,
    required this.items,
    required this.onTap,
  });

  final PageController controller;
  final int currentIndex;
  final List<({String label, IconData icon, IconData activeIcon})> items;
  final ValueChanged<int> onTap;

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.paddingOf(context).bottom;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    const barRadius = 28.0;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        0,
        16,
        math.max(10.0, bottomInset + 6.0),
      ),
      child: RepaintBoundary(
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(barRadius),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.48),
                blurRadius: 24,
                offset: const Offset(0, 10),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(barRadius),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 24.0, sigmaY: 24.0),
              child: Container(
                height: 66,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(barRadius),
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.white.withValues(alpha: 0.13),
                      YTColors.surface.withValues(alpha: 0.78),
                    ],
                  ),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.16),
                    width: 1.0,
                  ),
                ),
                child: AnimatedBuilder(
                  animation: controller,
                  builder: (context, _) {
                    final page = (controller.hasClients &&
                            controller.position.hasContentDimensions)
                        ? (controller.page ?? currentIndex.toDouble())
                            .clamp(0.0, (items.length - 1).toDouble())
                        : currentIndex.toDouble();

                    return LayoutBuilder(
                      builder: (context, constraints) {
                        final tabWidth = constraints.maxWidth / items.length;
                        final indicatorLeft = page * tabWidth;

                        return Stack(
                          children: [
                            // Smooth sliding glass pill synced to swipe & tap transitions
                            Positioned(
                              left: indicatorLeft,
                              top: 0,
                              bottom: 0,
                              width: tabWidth,
                              child: Container(
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(22),
                                  gradient: LinearGradient(
                                    begin: Alignment.topLeft,
                                    end: Alignment.bottomRight,
                                    colors: [
                                      YTColors.primary.withValues(alpha: 0.24),
                                      YTColors.accent.withValues(alpha: 0.10),
                                    ],
                                  ),
                                  border: Border.all(
                                    color:
                                        YTColors.primary.withValues(alpha: 0.36),
                                    width: 1.0,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: YTColors.primary
                                          .withValues(alpha: 0.16),
                                      blurRadius: 12,
                                    ),
                                  ],
                                ),
                              ),
                            ),

                            Row(
                              children: List.generate(items.length, (i) {
                                final item = items[i];
                                final proximity =
                                    (1.0 - (page - i).abs()).clamp(0.0, 1.0);
                                final isSelected = currentIndex == i;
                                final color = Color.lerp(
                                  Colors.white60,
                                  YTColors.primary,
                                  proximity,
                                )!;
                                final iconScale = reduceMotion
                                    ? 1.0
                                    : (1.0 + 0.12 * proximity);
                                final lift = reduceMotion ? 0.0 : -1.5 * proximity;

                                return Expanded(
                                  child: Semantics(
                                    button: true,
                                    selected: isSelected,
                                    label: item.label,
                                    child: Tooltip(
                                      message: item.label,
                                      child: Material(
                                        color: Colors.transparent,
                                        child: InkWell(
                                          borderRadius:
                                              BorderRadius.circular(22),
                                          splashColor: YTColors.primary
                                              .withValues(alpha: 0.14),
                                          highlightColor: Colors.white
                                              .withValues(alpha: 0.06),
                                          onTap: () => onTap(i),
                                          child: Container(
                                            constraints: const BoxConstraints(
                                              minHeight: 48,
                                            ),
                                            alignment: Alignment.center,
                                            child: Transform.translate(
                                              offset: Offset(0, lift),
                                              child: Column(
                                                mainAxisSize: MainAxisSize.min,
                                                mainAxisAlignment:
                                                    MainAxisAlignment.center,
                                                children: [
                                                  Transform.scale(
                                                    scale: iconScale,
                                                    child: Icon(
                                                      proximity >= 0.5
                                                          ? item.activeIcon
                                                          : item.icon,
                                                      size: 22,
                                                      color: color,
                                                    ),
                                                  ),
                                                  const SizedBox(height: 2),
                                                  Text(
                                                    item.label,
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      color: color,
                                                      fontSize: 11,
                                                      fontWeight:
                                                          proximity >= 0.5
                                                              ? FontWeight.w700
                                                              : FontWeight.w500,
                                                      letterSpacing: 0.1,
                                                    ),
                                                  ),
                                                ],
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                );
                              }),
                            ),
                          ],
                        );
                      },
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
