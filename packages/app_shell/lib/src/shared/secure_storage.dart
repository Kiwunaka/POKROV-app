import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Windows stores every key in one DPAPI file, including unrelated features.
class PokrovSecureStorage {
  PokrovSecureStorage([FlutterSecureStorage? storage])
      : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  static Future<void>? _windowsOperations;

  Future<T> _serialize<T>(Future<T> Function() operation) {
    if (!Platform.isWindows) return operation();
    final next = (_windowsOperations ?? Future<void>.value()).then((_) => operation());
    // The caller receives the original failure; it must not poison later IO.
    final tail = next.then<void>((_) {}, onError: (Object _) {});
    _windowsOperations = tail;
    // Drop an idle queue so the next operation starts in its caller's zone.
    tail.then((_) {
      if (identical(_windowsOperations, tail)) _windowsOperations = null;
    });
    return next;
  }

  Future<String?> read({required String key}) =>
      _serialize(() => _storage.read(key: key));

  Future<void> write({required String key, required String value}) =>
      _serialize(() => _storage.write(key: key, value: value));

  Future<void> delete({required String key}) =>
      _serialize(() => _storage.delete(key: key));
}
