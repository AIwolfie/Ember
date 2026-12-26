import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shorebird_code_push/shorebird_code_push.dart';
import 'package:path_provider/path_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:open_file/open_file.dart';

class UpdateService {
  UpdateService._();
  static final UpdateService instance = UpdateService._();

  final ShorebirdUpdater _updater = ShorebirdUpdater();

  bool get isAvailable => _updater.isAvailable;

  final _updateStreamController = StreamController<bool>.broadcast();
  Stream<bool> get onUpdateReady => _updateStreamController.stream;

  /// Silently checks for and downloads pending patches in the background.
  /// Designed to run during app startup without blocking UI or audio streaming.
  void initBackgroundUpdate() {
    if (!isAvailable) {
      debugPrint(
        '[Shorebird] Code Push is not available in current environment.',
      );
      return;
    }

    Future.microtask(() async {
      try {
        debugPrint('[Shorebird] Checking for OTA updates in background...');
        final status = await _updater.checkForUpdate();
        if (status == UpdateStatus.outdated) {
          debugPrint(
            '[Shorebird] New patch found. Downloading in background...',
          );
          await _updater.update();
          debugPrint(
            '[Shorebird] Patch downloaded successfully. It will activate on next launch.',
          );
          _updateStreamController.add(true);
        } else if (status == UpdateStatus.restartRequired) {
          debugPrint('[Shorebird] Patch is ready. Restart required to apply.');
          _updateStreamController.add(true);
        } else {
          debugPrint('[Shorebird] Ember is up to date.');
        }
      } catch (e) {
        debugPrint('[Shorebird] Background check error: $e');
      }
    });
  }

  String? availableApkUrl;

  /// Checks whether an OTA update or completely new base APK is available.
  Future<UpdateStatus> checkForUpdate() async {
    availableApkUrl = null;

    // 1. Check for Base APK Updates (GitHub Releases)
    try {
      final info = await PackageInfo.fromPlatform();
      final currentVersion = info.version;

      final res = await http
          .get(
            Uri.parse('https://api.github.com/repos/techXkenil/Ember/releases/latest'),
          )
          .timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final data = jsonDecode(res.body);
        final tagName = (data['tag_name'] as String).replaceAll('v', '').trim();

        final currentParts = currentVersion.split('.').map((e) => int.tryParse(e) ?? 0).toList();
        final remoteParts = tagName.split('.').map((e) => int.tryParse(e) ?? 0).toList();

        bool isApkOutdated = false;
        for (int i = 0; i < 3; i++) {
          final c = i < currentParts.length ? currentParts[i] : 0;
          final r = i < remoteParts.length ? remoteParts[i] : 0;
          if (r > c) {
            isApkOutdated = true;
            break;
          } else if (r < c) {
            break;
          }
        }

        if (isApkOutdated) {
          final assets = data['assets'] as List<dynamic>? ?? [];
          String? apkDownloadUrl;
          for (final asset in assets) {
            if (asset is Map && (asset['name']?.toString().endsWith('.apk') ?? false)) {
              apkDownloadUrl = asset['browser_download_url']?.toString();
              if (asset['name'] == 'Ember_Latest.apk') break;
            }
          }
          availableApkUrl = apkDownloadUrl ??
              'https://github.com/techXkenil/Ember/raw/main/Android_APK/Ember_Latest.apk';
          return UpdateStatus.outdated;
        }
      }
    } catch (e) {
      debugPrint('[GitHub] Update check error: $e');
    }

    // 2. Check for Shorebird OTA patch
    if (!isAvailable) return UpdateStatus.unavailable;

    try {
      return await _updater.checkForUpdate();
    } catch (e) {
      debugPrint('[Shorebird] Error checking for update: $e');
      return UpdateStatus.unavailable;
    }
  }

  /// Downloads and prepares the update for the next app launch.
  Future<bool> downloadUpdate() async {
    if (!isAvailable) return false;
    try {
      await _updater.update();
      return true;
    } catch (e) {
      debugPrint('[Shorebird] Error downloading update: $e');
      return false;
    }
  }

  /// Reads the active patch number if running on a Shorebird build.
  Future<int?> getCurrentPatchNumber() async {
    if (!isAvailable) return null;
    try {
      final patch = await _updater.readCurrentPatch();
      return patch?.number;
    } catch (e) {
      debugPrint('[Shorebird] Error reading current patch: $e');
      return null;
    }
  }

  /// Downloads a fresh Base APK to the local device and prompts install
  Future<void> downloadApk(
    String url,
    Function(double) onProgress,
    Function(String, bool) onComplete,
  ) async {
    try {
      if (Platform.isAndroid) {
        await Permission.notification.request();
      }

      final dir = await getExternalStorageDirectory();
      if (dir == null) {
        onComplete("Failed to locate storage", false);
        return;
      }
      
      final savePath = "${dir.path}/Ember_Update.apk";
      final dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 20),
          receiveTimeout: const Duration(seconds: 180),
        ),
      );
      
      await dio.download(
        url,
        savePath,
        onReceiveProgress: (count, total) {
          if (total > 0) {
            onProgress(count / total);
          }
        },
      );
      
      onComplete("Download complete", true);
      await OpenFile.open(savePath);
    } catch (e) {
      debugPrint("APK Download Error: $e");
      onComplete("Failed to download update", false);
    }
  }
}

