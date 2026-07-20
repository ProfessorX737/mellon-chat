import 'dart:typed_data';

class ApiRequest {
  const ApiRequest({
    required this.method,
    required this.path,
    this.query = const {},
    this.body,
    this.binaryBody,
    this.headers = const {},
    this.contentType = 'application/json',
    this.followRedirects = true,
    this.accessToken,
    this.idempotencyKey,
  });

  final String method;
  final String path;
  final Map<String, String> query;
  final Map<String, Object?>? body;
  final Uint8List? binaryBody;
  final Map<String, String> headers;
  final String contentType;
  final bool followRedirects;
  final String? accessToken;
  final String? idempotencyKey;
}

class ApiResponse {
  const ApiResponse({
    required this.statusCode,
    required this.data,
    this.headers = const {},
    this.bodyBytes,
  });

  final int statusCode;
  final Object? data;
  final Map<String, String> headers;
  final Uint8List? bodyBytes;

  bool get isSuccess => statusCode >= 200 && statusCode < 300;
}

abstract interface class ApiTransport {
  Future<ApiResponse> send(ApiRequest request);
  void close();
}

class ApiException implements Exception {
  const ApiException(this.statusCode, this.category, this.message);

  final int statusCode;
  final String category;
  final String message;

  @override
  String toString() => 'ApiException($statusCode, $category)';
}
