/// Исключение при неавторизованном доступе (401, 403, 404)
class UnauthorizedException implements Exception {
  final String message;
  final int? statusCode;

  UnauthorizedException(this.message, {this.statusCode});

  @override
  String toString() => 'UnauthorizedException: $message (Status: $statusCode)';
}

/// Исключение при сетевых ошибках
class NetworkException implements Exception {
  final String message;
  final dynamic originalError;

  NetworkException(this.message, {this.originalError});

  @override
  String toString() => 'NetworkException: $message';
}

/// Исключение при таймауте
class TimeoutException implements Exception {
  final String message;

  TimeoutException(this.message);

  @override
  String toString() => 'TimeoutException: $message';
}
