import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_windows_shell/windows_secure_storage.dart';
import 'package:win32/win32.dart';

void main() {
  test(
      'an interrupted replacement leaves the linked session and profile readable',
      () async {
    final directory = await Directory.systemTemp.createTemp('pokrov-dpapi-');
    addTearDown(() => directory.delete(recursive: true));
    WindowsSecureStorage open() =>
        WindowsSecureStorage(directory: () async => directory);
    const options = {'useBackwardCompatibility': 'false'};
    final storage = open();
    await storage.write(
        key: 'session', value: 'synthetic-session', options: options);
    await storage.write(
        key: 'profile', value: 'synthetic-profile', options: options);

    final path =
        '${directory.path}${Platform.pathSeparator}flutter_secure_storage.dat';
    final handle = using((arena) => CreateFile(
        path.toNativeUtf16(allocator: arena),
        GENERIC_ACCESS_RIGHTS.GENERIC_READ,
        FILE_SHARE_MODE.FILE_SHARE_READ | FILE_SHARE_MODE.FILE_SHARE_WRITE,
        nullptr,
        FILE_CREATION_DISPOSITION.OPEN_EXISTING,
        FILE_FLAGS_AND_ATTRIBUTES.FILE_ATTRIBUTE_NORMAL,
        0));
    expect(handle, isNot(INVALID_HANDLE_VALUE));
    try {
      await expectLater(
          storage.write(key: 'profile', value: 'new-profile', options: options),
          throwsA(isA<WindowsException>()));
      expect(await open().readAll(options: options),
          {'session': 'synthetic-session', 'profile': 'synthetic-profile'});
    } finally {
      CloseHandle(handle);
    }

    await open().write(key: 'profile', value: 'new-profile', options: options);
    expect(await open().readAll(options: options),
        {'session': 'synthetic-session', 'profile': 'new-profile'});
    await open().delete(key: 'session', options: options);
    expect(await open().read(key: 'session', options: options), isNull);
  }, skip: !Platform.isWindows);
}
