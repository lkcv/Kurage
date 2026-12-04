import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:kurage/providers/download_exceptions.dart';

enum AppErrorKind {
  unreachable,
  connectionTimeout,
  timeout,
  httpResponse,
  network,
  invalidData,
  storage,
  unsupported,
  certificate,
  canceled,
  unknown,
}

class ClassifiedError {
  const ClassifiedError(this.kind, {this.httpStatus});

  final AppErrorKind kind;
  final int? httpStatus;
}

ClassifiedError classifyError(Object? error) => switch (error) {
  SocketException() ||
  DioException(type: DioExceptionType.connectionError) ||
  DioException(
    error: SocketException(),
  ) => const ClassifiedError(AppErrorKind.unreachable),
  DioException(type: DioExceptionType.connectionTimeout) =>
    const ClassifiedError(AppErrorKind.connectionTimeout),
  DioException(response: final response) when response?.statusCode != null =>
    ClassifiedError(
      AppErrorKind.httpResponse,
      httpStatus: response!.statusCode,
    ),
  DioException(error: FileSystemException()) ||
  FileSystemException() => const ClassifiedError(AppErrorKind.storage),
  DioException(error: FormatException()) ||
  FormatException() => const ClassifiedError(AppErrorKind.invalidData),
  DioException(
    type: DioExceptionType.receiveTimeout || DioExceptionType.sendTimeout,
  ) ||
  TimeoutException() => const ClassifiedError(AppErrorKind.timeout),
  DioException(
    type: DioExceptionType.badResponse || DioExceptionType.unknown,
  ) ||
  HttpException() ||
  HandshakeException() ||
  InterruptedDownload() => const ClassifiedError(AppErrorKind.network),
  DioException(type: DioExceptionType.badCertificate) => const ClassifiedError(
    AppErrorKind.certificate,
  ),
  DioException(type: DioExceptionType.cancel) => const ClassifiedError(
    AppErrorKind.canceled,
  ),
  UnsupportedError() => const ClassifiedError(AppErrorKind.unsupported),
  _ => const ClassifiedError(AppErrorKind.unknown),
};

/// Whether an interrupted transfer can be retried without changing its inputs.
/// Retry scheduling is owned by the caller.
bool isRetryableTransferError(Object error) {
  if (error is InterruptedDownload ||
      error is SocketException ||
      error is HttpException ||
      error is TimeoutException ||
      error is HandshakeException) {
    return true;
  }
  if (error is! DioException) return false;
  final status = error.response?.statusCode;
  if (status != null) {
    return status == 408 || status == 429 || status >= 500;
  }
  // Streaming-body errors may be wrapped as DioExceptionType.unknown.
  // File errors and malformed bodies must remain terminal failures.
  if (error.error is FileSystemException || error.error is FormatException) {
    return false;
  }
  return error.type == DioExceptionType.connectionError ||
      error.type == DioExceptionType.connectionTimeout ||
      error.type == DioExceptionType.receiveTimeout ||
      error.type == DioExceptionType.sendTimeout ||
      error.type == DioExceptionType.unknown;
}
