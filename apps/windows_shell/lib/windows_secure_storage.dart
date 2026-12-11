import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:win32/win32.dart';

/// Shares the existing DPAPI file and format with older POKROV builds.
/// The application serializes access through PokrovSecureStorage.
class WindowsSecureStorage extends MethodChannelFlutterSecureStorage {
  WindowsSecureStorage({Future<Directory> Function()? directory})
      : _directory = directory ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directory;

  Future<File> _file() async =>
      File(p.join((await _directory()).path, 'flutter_secure_storage.dat'));

  Future<Map<String, String>> _read(File file) async {
    final Uint8List encrypted;
    try {
      encrypted = await file.readAsBytes();
    } on PathNotFoundException {
      return {};
    }
    if (encrypted.isEmpty) return {};
    final plain = _dpapi(encrypted, encrypt: false);
    try {
      return Map<String, String>.from(jsonDecode(utf8.decode(plain)) as Map);
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
  }

  Future<void> _write(File file, Map<String, String> values) async {
    final plain = utf8.encode(jsonEncode(values));
    final Uint8List encrypted;
    try {
      encrypted = _dpapi(plain, encrypt: true);
    } finally {
      plain.fillRange(0, plain.length, 0);
    }
    // Keep the last complete file readable until the new contents reach disk.
    final pending = File('${file.path}.next');
    await file.parent.create(recursive: true);
    await pending.writeAsBytes(encrypted, flush: true);
    using((arena) {
      const replaceExisting = 0x1;
      const writeThrough = 0x8;
      if (_moveFileEx(
              pending.path.toNativeUtf16(allocator: arena),
              file.path.toNativeUtf16(allocator: arena),
              replaceExisting | writeThrough) ==
          0) {
        throw WindowsException(GetLastError(),
            message: 'Cannot commit protected storage');
      }
    });
  }

  bool _usesLegacy(Map<String, String> options) =>
      options['useBackwardCompatibility'] != 'false';

  @override
  Future<String?> read(
      {required String key, required Map<String, String> options}) async {
    final file = await _file();
    final values = await _read(file);
    final current = values[key];
    if (current != null || !_usesLegacy(options)) return current;
    final legacy = await super.read(key: key, options: options);
    if (legacy == null) return null;
    await _write(file, values..[key] = legacy);
    await super.delete(key: key, options: options);
    return legacy;
  }

  @override
  Future<bool> containsKey(
          {required String key, required Map<String, String> options}) async =>
      (await _read(await _file())).containsKey(key) ||
      (_usesLegacy(options) &&
          await super.containsKey(key: key, options: options));

  @override
  Future<Map<String, String>> readAll(
      {required Map<String, String> options}) async {
    final file = await _file();
    final values = await _read(file);
    if (!_usesLegacy(options)) return values;
    final legacy = await super.readAll(options: options);
    if (legacy.isEmpty) return values;
    final merged = {...legacy, ...values};
    await _write(file, merged);
    await super.deleteAll(options: options);
    return merged;
  }

  @override
  Future<void> write(
      {required String key,
      required String value,
      required Map<String, String> options}) async {
    final file = await _file();
    final values = await _read(file);
    if (values[key] != value) await _write(file, values..[key] = value);
    if (_usesLegacy(options)) await super.delete(key: key, options: options);
  }

  @override
  Future<void> delete(
      {required String key, required Map<String, String> options}) async {
    final file = await _file();
    final values = await _read(file);
    // Remove the old copy before a commit that makes the key absent.
    if (_usesLegacy(options)) await super.delete(key: key, options: options);
    if (values.remove(key) != null) await _write(file, values);
  }

  @override
  Future<void> deleteAll({required Map<String, String> options}) async {
    if (_usesLegacy(options)) await super.deleteAll(options: options);
    await _write(await _file(), {});
  }
}

final _moveFileEx = DynamicLibrary.open('kernel32.dll').lookupFunction<
    Int32 Function(Pointer<Utf16>, Pointer<Utf16>, Uint32),
    int Function(Pointer<Utf16>, Pointer<Utf16>, int)>('MoveFileExW');

Uint8List _dpapi(Uint8List bytes, {required bool encrypt}) => using((arena) {
      final nativeBuffer = arena<Uint8>(bytes.length);
      final buffer = nativeBuffer.asTypedList(bytes.length)..setAll(0, bytes);
      final input = arena<CRYPT_INTEGER_BLOB>();
      input.ref
        ..cbData = bytes.length
        ..pbData = nativeBuffer;
      final output = arena<CRYPT_INTEGER_BLOB>();
      const uiForbidden = 0x1;
      try {
        final result = encrypt
            ? CryptProtectData(
                input, nullptr, nullptr, nullptr, nullptr, uiForbidden, output)
            : CryptUnprotectData(
                input, nullptr, nullptr, nullptr, nullptr, uiForbidden, output);
        if (result == 0) {
          throw WindowsException(GetLastError(),
              message: 'Cannot access protected storage');
        }
        return Uint8List.fromList(
            output.ref.pbData.asTypedList(output.ref.cbData));
      } finally {
        buffer.fillRange(0, buffer.length, 0);
        final allocated = output.ref.pbData;
        if (allocated != nullptr) {
          final view = allocated.asTypedList(output.ref.cbData);
          view.fillRange(0, view.length, 0);
          LocalFree(allocated);
        }
      }
    });
