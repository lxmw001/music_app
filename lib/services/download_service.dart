import "package:music_app/utils/logger.dart";
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/music_models.dart';

class DownloadService {
  static const _metaKey = 'downloaded_songs';
  static const _streamBase = 'https://backend-late-log-2620.fly.dev/internal/stream';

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

  /// Downloads audio for [song] from the Fly.io yt-dlp proxy.
  ///
  /// Fly.io's IP is not flagged by YouTube bot detection (unlike Cloud Run's),
  /// so the stream resolution + byte proxy works. The /internal/stream endpoint
  /// requires no auth.
  Future<String?> downloadSong(Song song, {void Function(int, int)? onProgress}) async {
    try {
      final file = await _localFile(song);
      if (await file.exists() && await file.length() >= 1024) return file.path;

      rlog('[DownloadService] downloading ${song.id} from Fly proxy');

      final client = http.Client();
      try {
        final response = await client.send(
          http.Request('GET', Uri.parse('$_streamBase/${song.id}')),
        ).timeout(const Duration(minutes: 5));

        if (response.statusCode != 200) {
          rlog('[DownloadService] Fly proxy returned ${response.statusCode}');
          return null;
        }

        final contentLength = response.contentLength ?? 0;
        int received = 0;

        final output = file.openWrite();
        try {
          await for (final chunk in response.stream) {
            output.add(chunk);
            received += chunk.length;
            if (contentLength > 0) onProgress?.call(received, contentLength);
          }
        } catch (e) {
          await output.close();
          if (await file.exists()) await file.delete();
          rethrow;
        }
        await output.close();

        rlog('[DownloadService] download complete, bytes=$received');
        if (received < 1024) {
          if (await file.exists()) await file.delete();
          return null;
        }

        await _saveMeta(song, file.path);
        return file.path;
      } finally {
        client.close();
      }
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
