import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Keeps the newest messages of a chat channel on this device. The server
/// only holds a short window of recent messages in memory, so anything older
/// exists nowhere else. Storage failures are ignored: chat then simply shows
/// what the server still has.
class ChatHistoryStore {
  static const prefix = 'chat_history:';

  /// Messages kept per channel on the device.
  static const limit = 300;

  /// Messages the server keeps per channel (chat_buffer.lua).
  static const serverWindow = 100;

  static String key(int uid, String channel) => '$prefix$uid:$channel';

  static Future<List<Map<String, dynamic>>> load(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(key);
      if (raw == null) return [];
      return [
        for (final row in jsonDecode(raw) as List)
          Map<String, dynamic>.from(row as Map),
      ];
    } catch (_) {
      return [];
    }
  }

  static Future<void> save(
    String key,
    List<Map<String, dynamic>> messages,
  ) async {
    try {
      final start = messages.length > limit ? messages.length - limit : 0;
      // Encoded before the first await, so later changes cannot tear it.
      final raw = jsonEncode(messages.sublist(start));
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(key, raw);
    } catch (_) {}
  }

  static Future<void> remove(String key) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(key);
    } catch (_) {}
  }

  /// Forgets every channel, e.g. when switching to another server whose
  /// user and message ids are unrelated.
  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys().toList()) {
        if (key.startsWith(prefix)) await prefs.remove(key);
      }
    } catch (_) {}
  }
}
