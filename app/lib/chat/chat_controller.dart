import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../net/net_client.dart';
import 'chat_history_store.dart';

String chatNonce() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

class ChatController extends ChangeNotifier {
  ChatController(this.client, this.channel, {this.historyKey}) {
    _sub = client.pushes.listen(_push);
    client.state.addListener(_connection);
  }
  final NetClient client;
  final String channel;

  /// Where this channel's messages are kept on the device (see
  /// [ChatHistoryStore.key]); null keeps nothing.
  final String? historyKey;
  bool _restored = false, _saving = false, _saveAgain = false;
  late final StreamSubscription<Map<String, dynamic>> _sub;
  final List<Map<String, dynamic>> messages = [];
  final Map<String, Map<String, dynamic>> pending = {};
  Map<String, dynamic> capabilities = {};
  bool loading = true, olderAvailable = false, closed = false, disposed = false;
  String? error;
  bool get mediaAllowed => capabilities['media'] == true;
  bool get moderator => capabilities['moderator'] == true;
  bool get writable =>
      client.state.value == ConnState.online &&
      capabilities['write'] == true &&
      error == null &&
      !closed &&
      !loading;
  void merge(Iterable<dynamic> incoming) {
    for (final raw in incoming) {
      final row = Map<String, dynamic>.from(raw as Map);
      final i = messages.indexWhere((m) => m['id'] == row['id']);
      if (i < 0) {
        messages.add(row);
      } else {
        messages[i] = row;
      }
      final optimistic = pending[row['nonce']];
      if (optimistic != null && optimistic['uid'] == row['uid']) {
        pending.remove(row['nonce']);
      }
    }
    messages.sort((a, b) => (a['id'] as int).compareTo(b['id'] as int));
  }

  /// Writes the current messages to the device. Calls made while a write is
  /// running are folded into one more write after it.
  void _persist() {
    final key = historyKey;
    if (key == null || !_restored || closed) return;
    if (_saving) {
      _saveAgain = true;
      return;
    }
    _saving = true;
    unawaited(() async {
      do {
        _saveAgain = false;
        await ChatHistoryStore.save(key, messages);
      } while (_saveAgain && !closed);
      _saving = false;
    }());
  }

  Future<void> open({bool reconnect = false}) async {
    if (disposed || closed) return;
    loading = true;
    error = null;
    notifyListeners();
    try {
      int? cursor;
      final key = historyKey;
      if (reconnect && messages.isNotEmpty) {
        cursor = messages.last['id'] as int;
      } else if (key != null && !_restored) {
        merge(await ChatHistoryStore.load(key));
        _restored = true;
        if (disposed) return;
        if (messages.isNotEmpty) {
          // Ask again for the part the server may still hold, so messages
          // deleted while this device was away are updated too.
          final from = max(0, messages.length - ChatHistoryStore.serverWindow);
          cursor = (messages[from]['id'] as int) - 1;
          notifyListeners();
        }
      }
      var first = true;
      do {
        final response = await client.call(
          first ? 'chat_open' : 'chat_history',
          {'channel': channel, 'after': ?cursor},
        );
        if (disposed) return;
        if (response['capabilities'] is Map) {
          capabilities = Map<String, dynamic>.from(
            response['capabilities'] as Map,
          );
        }
        final rows = response['messages'] as List? ?? [];
        merge(rows);
        if (cursor == null) {
          olderAvailable = response['has_more'] == true;
          break;
        }
        if (rows.isEmpty || response['has_more'] != true) break;
        cursor = rows.last['id'] as int;
        first = false;
      } while (!disposed);
    } catch (e) {
      if (!disposed) error = e is NetException ? e.code : 'generic';
    }
    if (!disposed) {
      loading = false;
      _persist();
      notifyListeners();
    }
  }

  Future<void> older() async {
    if (loading || messages.isEmpty || !olderAvailable) return;
    loading = true;
    notifyListeners();
    try {
      final response = await client.call('chat_history', {
        'channel': channel,
        'before': messages.first['id'],
      });
      if (disposed) return;
      merge(response['messages'] as List? ?? []);
      _persist();
      olderAvailable = response['has_more'] == true;
    } catch (e) {
      if (!disposed) error = e is NetException ? e.code : 'generic';
    }
    if (!disposed) {
      loading = false;
      notifyListeners();
    }
  }

  Future<void> send(
    String body, {
    String? mediaId,
    int? uid,
    String? nonce,
  }) async {
    if (!writable) return;
    nonce ??= chatNonce();
    pending[nonce] = {
      'nonce': nonce,
      'body': body,
      'media_id': mediaId,
      'uid': uid,
      'state': 'sending',
    };
    notifyListeners();
    try {
      final response = await client.call('chat_send', {
        'channel': channel,
        'nonce': nonce,
        'body': body,
        'media_id': ?mediaId,
      });
      if (disposed) return;
      merge([response['message']]);
      _persist();
      pending.remove(nonce);
    } catch (e) {
      if (disposed) return;
      if (pending.containsKey(nonce)) {
        pending[nonce]!['state'] = 'failed';
        pending[nonce]!['error'] = e is NetException ? e.code : 'generic';
      }
    }
    if (!disposed) notifyListeners();
  }

  Future<void> action(String cmd, Map<String, dynamic> args) async {
    await client.call(cmd, {'channel': channel, ...args});
  }

  void _push(Map<String, dynamic> event) {
    if (disposed || event['channel'] != channel) return;
    switch (event['push']) {
      case 'chat_message':
        merge([event['message']]);
      case 'chat_deleted':
        for (final m in messages) {
          if (m['id'] == event['id']) {
            m['deleted'] = true;
            m['body'] = '';
            m.remove('media');
          }
        }
      case 'chat_closed':
        closed = true;
        // Left or removed from the channel: its history goes with it.
        final key = historyKey;
        if (key != null) unawaited(ChatHistoryStore.remove(key));
      default:
        return;
    }
    _persist();
    notifyListeners();
  }

  void _connection() {
    if (client.state.value == ConnState.online && !closed) {
      unawaited(open(reconnect: true));
    } else if (!disposed) {
      notifyListeners();
    }
  }

  @override
  void dispose() {
    disposed = true;
    _sub.cancel();
    client.state.removeListener(_connection);
    client
        .call('chat_close', {'channel': channel})
        .catchError((_) => <String, dynamic>{});
    super.dispose();
  }
}
