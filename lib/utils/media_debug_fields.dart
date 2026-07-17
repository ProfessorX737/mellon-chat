import 'package:matrix/matrix.dart';

/// Privacy-safe metadata for diagnosing Matrix media delivery and rendering.
///
/// Deliberately excludes message bodies, filenames, MXC URIs, and encrypted
/// file keys. Event and room identifiers are retained so browser, Matrix, and
/// OpenClaw logs can be correlated during an end-to-end reproduction.
Map<String, Object?> mediaEventDebugFields(Event event) {
  final info = event.content.tryGetMap<String, Object?>('info');
  final encryptedFile = event.content.tryGetMap<String, Object?>('file');
  final rawUrl = event.content['url'];
  final rawThumbnailUrl = info?['thumbnail_url'];
  final rawThumbnailFile = info?['thumbnail_file'];

  return {
    'room_id': event.room.id,
    'event_id': event.eventId,
    'sender_id': event.senderId,
    'message_type': event.messageType,
    'relationship_type': event.relationshipType,
    'relationship_event_id': event.relationshipEventId,
    'has_mxc_url': rawUrl is String && rawUrl.startsWith('mxc://'),
    'has_encrypted_file': encryptedFile != null,
    'has_thumbnail': rawThumbnailUrl != null || rawThumbnailFile != null,
    'mime_type': info?.tryGet<String>('mimetype'),
    'width': info?.tryGet<int>('w'),
    'height': info?.tryGet<int>('h'),
    'declared_size_bytes': info?.tryGet<int>('size'),
    'body_length': event.body.length,
  };
}
