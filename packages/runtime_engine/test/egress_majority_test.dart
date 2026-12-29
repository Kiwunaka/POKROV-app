import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_runtime_engine/src/egress_majority.dart';

void main() {
  test('two replies decide while the other HTTPS site stalls', () async {
    final slow = Completer<bool>();
    final contacted = <String>{};
    final result = await probeEgressMajority((uri) async {
      expect(uri.scheme, 'https');
      contacted.add(uri.host);
      if (uri.host == 'api.pokrov.space') return slow.future;
      return uri.path == '/.well-known/pokrov/egress-probe';
    }).timeout(const Duration(seconds: 1));
    expect(result, isTrue);
    expect(contacted, hasLength(3));
    slow.completeError(TimeoutException('cancelled'));
  });

  test('one response cannot validate a tunnel', () async {
    final result = await probeEgressMajority((uri) async {
      if (uri.host == 'birch.portal-privacy.online') throw StateError('offline');
      return uri.host == 'api.pokrov.space';
    });
    expect(result, isFalse);
  });
}
