import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/acquisition_links.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
      'opening the app preserves the pending install and sends no account event',
      () async {
    const channel = MethodChannel('space.pokrov/acquisition-links');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => 'pokrov://open/');
    final links = PokrovAcquisitionLinks(channel: channel);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    addTearDown(links.dispose);
    Future<void> deliver(String uri) async {
      final reply = Completer<void>();
      ServicesBinding.instance.channelBuffers.push(
          channel.name,
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall('uriChanged', uri)),
          (_) => reply.complete());
      await reply.future;
    }

    expect(await links.start(), isNull);
    await deliver('pokrov://pair?code=ABCD-2345');
    const install =
        'pokrov://acquisition/continue?handle=site-attribution-fixture-for-a-cold-launch&purpose=ubuntu_install';
    await deliver(install);
    await deliver('pokrov://open/');
    await deliver('pokrov://open/?session=untrusted');
    await deliver('pokrov://telegram/?session=untrusted');
    await deliver('pokrov://pair?code=%FF');
    await deliver(
        'pokrov://acquisition/continue?handle=%FF&purpose=ubuntu_install');
    final received = <Uri>[];
    final subscription = links.stream.listen(received.add);
    addTearDown(subscription.cancel);
    await Future<void>.delayed(Duration.zero);
    expect(received, [Uri.parse(install)]);
    await deliver('pokrov://open/');
    await deliver('pokrov://pair?code=JKLM-2345');
    expect(received,
        [Uri.parse(install), Uri.parse('pokrov://pair?code=JKLM-2345')]);
  });
}
