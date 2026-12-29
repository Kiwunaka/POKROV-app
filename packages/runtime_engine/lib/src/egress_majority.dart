import 'dart:async';

const protectedProbeHosts = [
  'api.pokrov.space',
  'birch.portal-privacy.online',
  'sequoia.portal-privacy.online',
];

// The owner closes its HTTP client when this decision or its deadline wins.
Future<bool> probeEgressMajority(Future<bool> Function(Uri) probe) {
  final decision = Completer<bool>();
  var passed = 0;
  var failed = 0;
  Future<void> check(String host) async {
    final path = host == protectedProbeHosts.first
        ? '/api/public/authenticated-egress-probe'
        : '/.well-known/pokrov/egress-probe';
    var ok = false;
    try {
      ok = await probe(Uri.https(host, path));
    } on Object {
      // A refused connection and a late cancellation count only for this host.
    }
    if (decision.isCompleted) return;
    if (ok) {
      passed++;
    } else {
      failed++;
    }
    if (passed == 2 || failed == 2) decision.complete(passed == 2);
  }

  for (final host in protectedProbeHosts) {
    unawaited(check(host));
  }
  return decision.future;
}
