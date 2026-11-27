import "package:music_app/utils/logger.dart";
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';
import '../models/music_models.dart';

/// YoutubeHttpClient subclass that injects extra cookies (from the WebView's
/// active YouTube session) into every request. This satisfies YouTube's
/// bot-check without requiring server-side credentials.
class _CookieHttpClient extends YoutubeHttpClient {
  final String _extraCookies;

  _CookieHttpClient(this._extraCookies);

  @override
  Map<String, String> get headers {
    final base = Map<String, String>.from(super.headers);
    final existing = base['cookie'] ?? '';
    // Merge base consent cookie with the WebView session cookies
    base['cookie'] = existing.isNotEmpty
        ? '$existing; $_extraCookies'
        : _extraCookies;
    return base;
  }
}

class DownloadService {
  static const _metaKey = 'downloaded_songs';
  static const _ytChannel = MethodChannel('com.lxmw.musicapp/youtube_surface');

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
    // Check file exists AND has content (empty files = interrupted download)
    if (!await file.exists() || await file.length() < 1024) {
      // Clean up stale metadata entry
      await _removeMeta(videoId);
      return null;
    }
    return path;
  }

  /// Downloads audio for [song] using youtube_explode_dart.
  ///
  /// On Android, injects the WebView's YouTube session cookies so the
  /// bot-check passes on the device IP. The server proxy is not used because
  /// Cloud Run's IP is flagged by YouTube's bot detection.
  Future<String?> downloadSong(Song song, {void Function(int, int)? onProgress}) async {
    try {
      final file = await _localFile(song);
      if (await file.exists()) return file.path;

      // On Android, grab YouTube cookies from the WebView's CookieManager
      YoutubeExplode yt;
      if (defaultTargetPlatform == TargetPlatform.android) {
        try {
          final cookies = await _ytChannel.invokeMethod<String>('getYouTubeCookies') ?? '';
          yt = cookies.isNotEmpty
              ? YoutubeExplode(httpClient: _CookieHttpClient(cookies))
              : YoutubeExplode();
        } catch (e) {
          rlog('[DownloadService] could not get WebView cookies: $e');
          yt = YoutubeExplode();
        }
      } else {
        yt = YoutubeExplode();
      }

      try {
        final manifest = await yt.videos.streamsClient.getManifest(
          song.id,
          ytClients: [
            YoutubeApiClient.tvSimplyEmbedded, // embedded player — no rqh=1
            YoutubeApiClient.androidVr,         // VR client — no rqh=1
            YoutubeApiClient.ios,
          ],
        );
        final streamInfo = manifest.audioOnly.withHighestBitrate();
        final totalSize = streamInfo.size.totalBytes;
        int received = 0;

        final stream = yt.videos.streamsClient.get(streamInfo);
        final output = file.openWrite();
        try {
          await for (final chunk in stream) {
            output.add(chunk);
            received += chunk.length;
            onProgress?.call(received, totalSize);
          }
        } catch (e) {
          await output.close();
          // Delete partial file so it doesn't appear as downloaded
          if (await file.exists()) await file.delete();
          rethrow;
        }
        await output.close();
      } finally {
        yt.close();
      }

      await _saveMeta(song, file.path);
      return file.path;
    } catch (e) {
      rlog('[DownloadService] downloadSong error for ${song.id}: $e');
      return null;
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
