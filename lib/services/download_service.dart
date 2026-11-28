import "package:music_app/utils/logger.dart";
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/music_models.dart';

class DownloadService {
  static const _metaKey = 'downloaded_songs';
  static const _surfaceChannel = MethodChannel('com.lxmw.musicapp/youtube_surface');
  static const _downloadChannel = MethodChannel('com.lxmw.musicapp/youtube_download');

  Future<String?> getDownloadedPath(Song song) async {
    final file = await _localFile(song);
    return (await file.exists()) ? file.path : null;
  }

  Future<String?> getDownloadedPathById(String videoId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_metaKey);
    if (raw == null) return null;
    final list = List<Map<String, dynamic>>.from(jsonDecode(raw));
    final entry = list.cast<Map<String, dynamic>?>().firstWhere(
      (e) => e!['id'] == videoId, orElse: () => null);
    if (entry == null) return null;
    final path = entry['audioUrl'] as String?;
    if (path == null) return null;
    final file = File(path);
    // Check file exists AND has real content (empty = interrupted download)
    if (!await file.exists() || await file.length() < 1024) {
      await _removeMeta(videoId);
      return null;
    }
    return path;
  }

  /// Downloads audio for [song] via the WebView's Chromium network stack.
  ///
  /// Uses InnerTube API from within the WebView (authenticated session) to
  /// get a non-IP-locked audio URL, then streams bytes back via the JS bridge.
  /// This bypasses both rqh=1 and the bot-check that youtube_explode_dart hits
  /// from the device IP.
  Future<String?> downloadSong(Song song, {void Function(int, int)? onProgress}) async {
    if (defaultTargetPlatform != TargetPlatform.android) {
      rlog('[DownloadService] non-Android not supported yet');
      return null;
    }

    try {
      final file = await _localFile(song);
      if (await file.exists() && await file.length() >= 1024) return file.path;

      final downloadId = song.id;
      final completer = Completer<String?>();
      int received = 0;
      int total = 0;

      rlog('[DownloadService] starting download for ${song.id} → ${file.path}');

      // Listen for progress/done/error events from the native download
      _downloadChannel.setMethodCallHandler((call) async {
        if (call.method != 'onDownloadChunk') return;
        try {
          final raw = call.arguments as String;
          final msg = jsonDecode(raw) as Map<String, dynamic>;
          rlog('[DownloadService] chunk event: $msg');
          if (msg['id'] != downloadId) return;

          if (msg['error'] != null) {
            rlog('[DownloadService] download error: ${msg['error']}');
            if (await file.exists()) await file.delete();
            completer.completeError(msg['error'].toString());
            return;
          }
          if (msg['started'] == true) {
            total = (msg['total'] as int?) ?? 0;
            rlog('[DownloadService] download started, total=$total');
            return;
          }
          if (msg['received'] != null) {
            received = msg['received'] as int;
            if (total > 0) onProgress?.call(received, total);
            return;
          }
          if (msg['done'] == true) {
            final size = await file.exists() ? await file.length() : 0;
            rlog('[DownloadService] download done, file size=$size');
            if (size < 1024) {
              completer.complete(null);
            } else {
              await _saveMeta(song, file.path);
              completer.complete(file.path);
            }
          }
        } catch (e) {
          rlog('[DownloadService] chunk parse error: $e');
        }
      });

      // Trigger native download — passes destPath so Kotlin writes directly
      rlog('[DownloadService] invoking downloadAudio videoId=${song.id}');
      await _downloadChannel.invokeMethod('downloadAudio', {
        'videoId': song.id,
        'destPath': file.path,
      });
      rlog('[DownloadService] downloadAudio invoked, waiting for completion');

      // Wait up to 10 minutes
      return await completer.future.timeout(
        const Duration(minutes: 10),
        onTimeout: () {
          file.delete().ignore();
          return null;
        },
      );
    } catch (e) {
      rlog('[DownloadService] downloadSong error for ${song.id}: $e');
      return null;
    } finally {
      // Clear handler after download completes or fails
      _downloadChannel.setMethodCallHandler(null);
    }
  }

  Future<void> deleteDownload(Song song) async {
    final file = await _localFile(song);
    if (await file.exists()) await file.delete();
    await _removeMeta(song.id);
  }

  Future<List<Song>> getDownloadedSongs() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_metaKey);
    if (raw == null) return [];
    final list = jsonDecode(raw) as List;
    return list.map((e) => Song.fromJson(e)).toList();
  }

  Future<void> _saveMeta(Song song, String localPath) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_metaKey);
    final list = raw != null
        ? List<Map<String, dynamic>>.from(jsonDecode(raw))
        : <Map<String, dynamic>>[];
    list.removeWhere((e) => e['id'] == song.id);
    final songJson = song.toJson();
    songJson['audioUrl'] = localPath;
    list.insert(0, songJson);
    await prefs.setString(_metaKey, jsonEncode(list));
  }

  Future<void> _removeMeta(String songId) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_metaKey);
    if (raw == null) return;
    final list = List<Map<String, dynamic>>.from(jsonDecode(raw))
      ..removeWhere((e) => e['id'] == songId);
    await prefs.setString(_metaKey, jsonEncode(list));
  }

  Future<File> _localFile(Song song) async {
    final dir = await getApplicationDocumentsDirectory();
    final safeId = song.id.replaceAll(RegExp(r'[^\w]'), '_');
    final file = File('${dir.path}/downloads/$safeId.mp4');
    await file.parent.create(recursive: true);
    return file;
  }
}
