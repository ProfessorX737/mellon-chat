import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:fluffychat/config/build_info.dart';

class DevLogSink {
  static const _path = '/__mellon_debug_logs';
  static const _maxFields = 48;
  static const _reservedFields = {
    'source',
    'event',
    'session_id',
    'time',
    'server_time',
    'app_version',
    'build_id',
    'build_time',
    'git_sha',
    'git_dirty',
  };
  static const _verboseQueryKeys = {
    'debug_logs',
    'mellon_debug_logs',
    'mellon_logs',
  };
  static const _safeTokenFields = {
    'action',
    'algorithm',
    'build_mode',
    'finish_reason',
    'initial_membership',
    'kind',
    'last_error_code',
    'last_membership',
    'level',
    'membership',
    'mime_type',
    'observation_source',
    'outcome',
    'platform',
    'reason',
    'renderer',
    'request_counter_scope',
    'route_kind',
    'selection_reason',
    'source_kind',
    'stage',
    'status',
    'storage_mode',
    'strategy',
    'text_kind',
    'trigger',
    'room_version',
  };
  static const _alwaysEmitEvents = {
    'mellon.startup.build_info',
    'mellon.chat.history_request_start',
    'mellon.chat.history_request_round_done',
    'mellon.chat.history_request_done',
    'mellon.chat.send_text',
    'mellon.media.image_load_success',
    'mellon.media.upload_ack',
    'mellon.media.upload_error',
    'mellon.media.upload_start',
    'mellon.matrix_sync_status_recovered',
    'mellon.agent_project.non_chat_preview_ready',
    'mellon.project_chat.create_done',
    'mellon.project_chat.create_start',
    'mellon.project_chat.encryption_ready',
    'mellon.project_chat.future_catch_up_done',
    'mellon.project_chat.future_catch_up_error',
    'mellon.project_chat.future_catch_up_boundary_done',
    'mellon.project_chat.future_catch_up_boundary_error',
    'mellon.project_chat.future_catch_up_recovery_done',
    'mellon.project_chat.future_catch_up_recovery_error',
    'mellon.project_chat.future_catch_up_recovery_start',
    'mellon.project_chat.future_catch_up_round_done',
    'mellon.project_chat.future_catch_up_start',
    'mellon.project_chat.agent_join_observed',
    'mellon.project_chat.agent_join_timeout',
    'mellon.project_chat.agent_join_wait_start',
    'mellon.project_chat.open_done',
    'mellon.project_chat.open_abort',
    'mellon.project_chat.open_route',
    'mellon.project_chat.open_start',
    'mellon.project_chat.room_hydration_wait_done',
    'mellon.project_chat.room_hydration_wait_start',
    'mellon.project_chat.room_hydration_wait_timeout',
    'mellon.project_chat.send_ack',
    'mellon.project_chat.send_text',
    'mellon.subchat.create_root_sent',
    'mellon.subchat.agent_media_received',
    'mellon.subchat.enter',
    'mellon.subchat.open_route',
    'mellon.subchat.send_ack',
    'mellon.subchat.send_error',
    'mellon.subchat.send_text',
    'mellon.subchat.thread_hydrate_error',
    'mellon.subchat_timing.edit_hydrate_done',
    'mellon.subchat_timing.hydration_cache_restore',
    'mellon.subchat_timing.hydration_cache_store',
    'mellon.subchat_timing.open_cache_refresh_skip_fresh',
    'mellon.subchat_timing.open_done',
    'mellon.subchat_timing.open_error',
    'mellon.subchat_timing.open_initial_hydrate_skip_cache',
    'mellon.subchat_timing.thread_hydrate_end',
  };
  static final _sessionId = DateTime.now()
      .toUtc()
      .microsecondsSinceEpoch
      .toRadixString(36);
  static final _pseudonymSalt = List<int>.generate(
    16,
    (_) => Random.secure().nextInt(256),
    growable: false,
  );

  static bool _disabled = false;
  static bool _matrixLogForwarderInstalled = false;

  static void event(String event, Map<String, Object?> fields) {
    if (!_shouldEmit(event)) return;

    final payload = _buildPayload(event, fields);
    Logs().i('[MELLON-DEBUG] ${jsonEncode(payload)}');

    if (!kIsWeb || _disabled || !_shouldPost(event)) return;
    unawaited(_post(payload));
  }

  static Map<String, Object?> _buildPayload(
    String event,
    Map<String, Object?> fields,
  ) {
    final payload = <String, Object?>{};
    for (final entry in fields.entries) {
      if (payload.length >= _maxFields) break;
      _addSanitizedField(payload, entry.key, entry.value);
    }

    // Envelope and build values are authoritative and cannot be replaced by a
    // caller-provided field. Matrix identifiers in the session are
    // pseudonymized before either the local Matrix logger or HTTP sees them.
    payload
      ..addAll(MellonBuildInfo.debugFields)
      ..['source'] = 'mellon-web'
      ..['event'] = _safeEventName(event)
      ..['session_id'] = _pseudonymize('session', _sessionId)
      ..['time'] = DateTime.now().toUtc().toIso8601String();
    return payload;
  }

  @visibleForTesting
  static Map<String, Object?> sanitizePayloadForTesting(
    String event,
    Map<String, Object?> fields,
  ) => _buildPayload(event, fields);

  static void _addSanitizedField(
    Map<String, Object?> target,
    String rawKey,
    Object? value,
  ) {
    final key = _normalizeFieldKey(rawKey);
    if (!_validFieldName.hasMatch(key) || _reservedFields.contains(key)) return;

    if (value == null || value is bool) {
      target[key] = value;
      return;
    }

    if (_isSensitiveTextKey(key)) {
      if (value.toString().isNotEmpty) {
        target['has_$key'] = true;
      }
      return;
    }

    if (value is num) {
      if (value.isFinite) {
        target[key] = value.clamp(-1000000000000, 1000000000000);
      }
      return;
    }
    if (value is Iterable || value is Map) {
      final length = value is Iterable ? value.length : (value as Map).length;
      target['${key}_count'] = length.clamp(0, 1000000);
      return;
    }

    final rawValue = value.toString();
    if (_isIdentifierKey(key)) {
      target[key] = _pseudonymize(_identifierKind(key), rawValue);
      return;
    }
    if (key.endsWith('_type') || _safeTokenFields.contains(key)) {
      target[key] = _safeToken(rawValue);
      return;
    }

    if (rawValue.isNotEmpty) target['has_$key'] = true;
  }

  static final _validFieldName = RegExp(r'^[a-z][a-z0-9_]{0,63}$');
  static final _safeEvent = RegExp(r'^mellon\.[a-z0-9_.-]{1,95}$');
  static final _safeTokenPattern = RegExp(r'[^A-Za-z0-9_.+-]');
  static String _normalizeFieldKey(String value) => value
      .replaceAllMapped(
        RegExp(r'([a-z0-9])([A-Z])'),
        (match) => '${match.group(1)}_${match.group(2)}',
      )
      .toLowerCase();

  static String _safeEventName(String value) =>
      _safeEvent.hasMatch(value) ? value : 'mellon.invalid_event';

  static String _safeToken(String value) {
    final sanitized = value.replaceAll(_safeTokenPattern, '_');
    return sanitized.substring(0, min(sanitized.length, 80));
  }

  static bool _isSensitiveTextKey(String key) {
    if (key == 'error_type' ||
        key == 'exception_type' ||
        key.endsWith('_error_type')) {
      return false;
    }
    return key == 'error' ||
        key.contains('exception') ||
        key.contains('stack') ||
        key == 'title' ||
        key.endsWith('_title') ||
        key == 'path' ||
        key.endsWith('_path') ||
        key == 'url' ||
        key.endsWith('_url') ||
        key == 'uri' ||
        key.startsWith('uri_') ||
        key.endsWith('_uri') ||
        key.contains('query') ||
        key.contains('fragment') ||
        key.contains('homeserver') ||
        key.contains('password') ||
        key.contains('token') ||
        key.contains('cookie') ||
        key.contains('secret') ||
        key == 'text' ||
        key == 'body' ||
        key.endsWith('_body') ||
        key == 'prompt' ||
        key.endsWith('_prompt') ||
        key == 'content' ||
        key.endsWith('_content') ||
        key == 'message' ||
        key.endsWith('_message') ||
        key == 'caption' ||
        key == 'description' ||
        key.endsWith('_description') ||
        key == 'details' ||
        key.endsWith('_details') ||
        key == 'info' ||
        key == 'filename' ||
        key.endsWith('_filename') ||
        key == 'file_name' ||
        key == 'label' ||
        key == 'current_word' ||
        key == 'mention' ||
        key == 'emoji' ||
        key == 'displayname' ||
        key == 'name' ||
        key.endsWith('_name');
  }

  static bool _isIdentifierKey(String key) {
    if (key == 'build_id') return false;
    return key == 'session_id' ||
        key == 'conversation_key' ||
        (key.endsWith('_id') && key != 'build_id') ||
        key == 'user_id' ||
        key == 'room_id' ||
        key == 'event_id' ||
        key == 'thread_id' ||
        key == 'device_id' ||
        key == 'client_id' ||
        key == 'matrix_id' ||
        key.endsWith('_user_id') ||
        key.endsWith('_room_id') ||
        key.endsWith('_event_id') ||
        key.endsWith('_thread_id') ||
        key.endsWith('_device_id') ||
        key.endsWith('_client_id') ||
        key.endsWith('_matrix_id');
  }

  static String _identifierKind(String key) {
    for (final kind in const [
      'conversation',
      'session',
      'user',
      'room',
      'event',
      'thread',
      'device',
      'client',
      'matrix',
    ]) {
      if (key.contains(kind)) return kind;
    }
    return 'id';
  }

  static String _pseudonymize(String kind, String value) {
    final digest = Hmac(
      sha256,
      _pseudonymSalt,
    ).convert(utf8.encode('$kind\u0000$value'));
    return '${kind}_${digest.toString().substring(0, 16)}';
  }

  static bool _shouldEmit(String event) {
    if (_verboseLogsEnabled) return true;
    if (_alwaysEmitEvents.contains(event)) return true;
    if (event.contains('_error') || event.endsWith('.error_builder')) {
      return true;
    }
    return false;
  }

  static bool _shouldPost(String event) {
    if (_alwaysEmitEvents.contains(event) ||
        event.contains('_error') ||
        event.endsWith('.error_builder')) {
      return true;
    }
    return _verboseLogsEnabled && _isLoopbackHost(Uri.base.host);
  }

  static bool _isLoopbackHost(String host) =>
      host == 'localhost' || host == '127.0.0.1' || host == '::1';

  static bool get _verboseLogsEnabled {
    if (!kIsWeb) return false;
    final params = Uri.base.queryParameters;
    for (final key in _verboseQueryKeys) {
      final value = params[key]?.toLowerCase();
      if (value == '1' || value == 'true' || value == 'verbose') return true;
    }
    return false;
  }

  static void subchatRoute(String event, Map<String, Object?> fields) {
    DevLogSink.event(event, fields);
  }

  static void subchatTiming(String event, Map<String, Object?> fields) {
    DevLogSink.event(event, {'log_group': 'subchat_timing', ...fields});
  }

  static void installMatrixLogForwarder() {
    if (_matrixLogForwarderInstalled) return;
    _matrixLogForwarderInstalled = true;

    final previousOnLog = Logs().onLog;
    Logs().onLog = (logEvent) {
      try {
        previousOnLog?.call(logEvent);
      } catch (_) {
        // Logging hooks must not prevent later debug forwarding.
      }

      if (!kIsWeb || _disabled) return;
      if (logEvent.title.startsWith('[MELLON-DEBUG]')) return;
      if (logEvent.level.index > Level.warning.index) return;

      final exception = logEvent.exception;
      final payload = _buildPayload('mellon.matrix_log', {
        'level': logEvent.level.name,
        'title': logEvent.title,
        'has_exception': exception != null,
        'has_stack': logEvent.stackTrace != null,
        if (exception != null)
          'exception_type': exception.runtimeType.toString(),
      });

      unawaited(_post(payload));
    };
  }

  static void startup(String event, Map<String, Object?> fields) {
    DevLogSink.event(event, fields);
  }

  static Future<void> _post(Map<String, Object?> payload) async {
    try {
      final response = await http
          .post(
            Uri.base.resolve(_path),
            headers: const {'content-type': 'application/json'},
            body: jsonEncode(payload),
          )
          .timeout(const Duration(seconds: 2));

      if (response.statusCode == 404 || response.statusCode == 405) {
        _disabled = true;
      }
    } catch (_) {
      // Logging must never change chat behavior.
    }
  }
}
