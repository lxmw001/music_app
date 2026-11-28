import "package:music_app/utils/logger.dart";
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart';
import '../models/music_models.dart';

/// YoutubeHttpClient that injects WebView session cookies so youtube_explode_dart
/// satisfies YouTube's bot check without server-side credentials.
class _CookieHttpClient extends YoutubeHttpClient {
  final String _cookies;
  _CookieHttpClient(this._cookies);

  @override
  Map<String, String> get headers {
    final base = Map<String, String>.from(super.headers);
    final existing = base['cookie'] ?? '';
    base['cookie'] = existing.isNotEmpty ? '$existing; $_cookies' : _cookies;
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
    if (!await file.exists() || await file.length() < 1024) {
      await _removeMeta(videoId);
      return null;
    }
    return path;
  }

  /// Downloads audio using youtube_explode_dart with the androidVr client.
  ///
  /// androidVr returns plain MP4 URLs (not SABR/UMP protocol used by web
  /// embedded clients). WebView session cookies are injected to satisfy the
  /// bot check on the device IP.
  Future<String?> downloadSong(Song song, {void Function(int, int)? onProgress}) async {
    try {
      final file = await _localFile(song);
      if (await file.exists() && await file.length() >= 1024) return file.path;

      rlog('[DownloadService] downloading ${song.id}');

      YoutubeExplode yt;
      if (defaultTargetPlatform == TargetPlatform.android) {
        try {
          final cookies = await _ytChannel.invokeMethod<String>('getYouTubeCookies') ?? '';
          rlog('[DownloadService] cookies length=${cookies.length}');
          yt = cookies.isNotEmpty
              ? YoutubeExplode(httpClient: _CookieHttpClient(cookies))
              : YoutubeExplode();
        } catch (e) {
          rlog('[DownloadService] could not get cookies: $e');
          yt = YoutubeExplode();
        }
      } else {
        yt = YoutubeExplode();
      }

      try {
        rlog('[DownloadService] fetching manifest with androidVr client');
        final manifest = await yt.videos.streamsClient.getManifest(
          song.id,
          ytClients: [
            YoutubeApiClient.androidVr, // plain MP4, no SABR/UMP
            YoutubeApiClient.ios,
          ],
        );

        final streams = manifest.audioOnly;
        rlog('[DownloadService] audio streams: ${streams.length}');
        if (streams.isEmpty) {
          rlog('[DownloadService] no audio streams found');
          return null;
        }

        final streamInfo = streams.withHighestBitrate();
        final totalSize = streamInfo.size.totalBytes;
        rlog('[DownloadService] stream url: ${streamInfo.url.toString().substring(0, 80)}');
        rlog('[DownloadService] total size: $totalSize');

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
          if (await file.exists()) await file.delete();
          rethrow;
        }
        await output.close();
        rlog('[DownloadService] download complete, bytes=$received');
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
