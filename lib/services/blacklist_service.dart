// Исключение для превышения лимита добавлений в черный список
class BlacklistLimitExceededException implements Exception {
  final String message;
  final DateTime? unblockTime;

  BlacklistLimitExceededException(this.message, [this.unblockTime]);

  @override
  String toString() => message;
}

// Исключение для недостаточного количества треков
class BlacklistNotEnoughTracksException implements Exception {
  final String message;

  BlacklistNotEnoughTracksException(this.message);

  @override
  String toString() => message;
}

// Исключение для попытки добавить в черный список без интернета
class BlacklistOfflineException implements Exception {
  final String message;

  BlacklistOfflineException(this.message);

  @override
  String toString() => message;
}
