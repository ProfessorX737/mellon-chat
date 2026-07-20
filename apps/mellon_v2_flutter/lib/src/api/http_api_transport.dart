import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:mellon_protocol_dart/mellon_protocol_dart.dart'
    show mellonProtocolVersion;

import 'api_transport.dart';

class HttpApiTransport implements ApiTransport {
  HttpApiTransport({required this.baseUri, http.Client? client})
    : _client = client ?? http.Client();

  final Uri baseUri;
  final http.Client _client;

  @override
  Future<ApiResponse> send(ApiRequest request) async {
    final uri = baseUri
        .resolve(request.path)
        .replace(queryParameters: request.query.isEmpty ? null : request.query);
    final headers = <String, String>{
      'Accept': 'application/json',
      'Content-Type': request.contentType,
      'X-Mellon-Protocol-Version': mellonProtocolVersion,
      if (request.accessToken != null)
        'Authorization': 'Bearer ${request.accessToken}',
      if (request.idempotencyKey != null)
        'Idempotency-Key': request.idempotencyKey!,
      ...request.headers,
    };
    final Object? encodedBody =
        request.binaryBody ??
        (request.body == null ? null : jsonEncode(request.body));
    final outbound = http.Request(request.method, uri)
      ..headers.addAll(headers)
      ..followRedirects = request.followRedirects;
    if (encodedBody is List<int>) {
      outbound.bodyBytes = encodedBody;
    } else if (encodedBody is String) {
      outbound.body = encodedBody;
    }
    final response = await http.Response.fromStream(
      await _client.send(outbound),
    );
    Object? decoded;
    if (response.body.isNotEmpty &&
        (response.headers['content-type'] ?? '').contains('json')) {
      try {
        decoded = jsonDecode(response.body);
      } on FormatException {
        decoded = {'message': 'The server returned an unreadable response.'};
      }
    }
    return ApiResponse(
      statusCode: response.statusCode,
      data: decoded,
      headers: response.headers,
      bodyBytes: response.bodyBytes,
    );
  }

  @override
  void close() => _client.close();
}
