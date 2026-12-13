import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pokrov_app_shell/routing_catalog_contract.dart';
import 'package:pokrov_core_domain/core_domain.dart';
import 'package:pokrov_runtime_engine/runtime_engine.dart';

Map<String, Object?> candidate(String node, String profile, {
  String protocol = 'vless', String transport = 'tcp', String protection = 'reality',
  List<String> features = const ['singbox_vless_v1', 'singbox_reality_v1'],
}) => {
  'candidate_ref': '$node:$profile', 'profile_ref': profile, 'node_code': node,
  'country_code': 'DE', 'protocol': protocol, 'transport': transport,
  'protection': protection, 'priority': 0,
  'parameters': {'network': transport == 'udp' ? 'udp' : 'tcp',
    'flow': transport == 'tcp' ? 'xtls-rprx-vision' : ''},
  'requirements': {'minimum_client_release': '1.2.0', 'minimum_core_release': null,
    'platforms': ['android', 'windows'], 'required_features': features},
};

Map<String, Object?> catalog(List<Map<String, Object?>> candidates) => {
  'schema_version': 'pokrov-transport-catalog-v1', 'revision': 'rev-1',
  'selected_candidate_ref': candidates.first['candidate_ref'], 'candidates': candidates,
};

TransportCandidateCatalog parse(Map<String, Object?> value, {String node = '', String clientRelease = '1.2.0'}) =>
    decodeManagedTransportCatalog(value, platform: HostPlatform.windows,
      clientRelease: clientRelease, runtimeFeatures: RuntimeTransportFeature.values.toSet(),
      requestedNodeCode: node);

void main() {
  test('Retired VK Calls is rejected even on a compatible Android host', () {
    final row = candidate('ch', 'vk_vless', transport: 'vk', protection: 'reality',
      features: ['vk_vless_v1', 'singbox_vless_v1', 'singbox_reality_v1', 'singbox_tls_v1', 'singbox_utls_v1']);
    (row['parameters'] as Map)['flow'] = 'xtls-rprx-vision';
    (row['requirements'] as Map).addAll(<String, Object?>{'minimum_client_release': '2.0.9',
      'minimum_core_release': '1.2.18', 'platforms': ['android']});
    expect(() => decodeManagedTransportCatalog(catalog([row]), platform: HostPlatform.android,
      clientRelease: '2.0.9', coreRelease: '1.2.18', runtimeFeatures: RuntimeTransportFeature.values.toSet()),
      throwsA(isA<TransportManifestFailure>()));
    expect(() => decodeManagedTransportCatalog(catalog([row]), platform: HostPlatform.windows,
      clientRelease: '2.0.9', coreRelease: '1.2.18', runtimeFeatures: RuntimeTransportFeature.values.toSet()),
      throwsA(isA<TransportManifestFailure>()));
  });

  test('DNSTT-capable Core still admits ordinary managed candidates', () {
    final capabilities = RuntimeTransportCapabilities.fromWire(jsonEncode({
      'schema': 1,
      'features': [
        'dnstt_vless_v1', 'singbox_reality_v1', 'singbox_tls_v1',
        'singbox_utls_v1', 'singbox_vless_v1',
      ],
    }));
    expect(capabilities, isNotNull);
    final value = decodeManagedTransportCatalog(
      catalog([candidate('de', 'legacy_reality_fallback')]),
      platform: HostPlatform.windows,
      clientRelease: '1.5.0+4200',
      coreRelease: '1.2.14',
      runtimeFeatures: capabilities!.features,
    );
    expect(value.selected.transport, 'tcp');
    expect(value.selected.protection, 'reality');
  });

  test('DNSTT catalog requires compiled VLESS and DNS transport with the supported chain', () {
    final row = candidate('de', 'dnstt_vless', transport: 'dnstt',
      protection: 'noise', features: ['dnstt_vless_v1', 'singbox_vless_v1']);
    (row['requirements'] as Map)['minimum_client_release'] = '1.5.0';
    expect(parse(catalog([row]), clientRelease: '1.5.0').selected.transport, 'dnstt');
    expect(() => decodeManagedTransportCatalog(catalog([row]), platform: HostPlatform.windows,
      clientRelease: '1.5.0', runtimeFeatures: {RuntimeTransportFeature.vless}),
      throwsA(isA<TransportManifestFailure>().having((failure) => failure.code,
        'code', 'transport_catalog_incompatible')));
    row['warp_mode'] = 'proxy_over_warp';
    row['candidate_ref'] = 'de:dnstt_vless:proxy_over_warp';
    expect(() => parse(catalog([row]), clientRelease: '1.5.0+4200'),
      throwsA(isA<TransportManifestFailure>().having((failure) => failure.code,
        'code', 'transport_catalog_invalid')));
  });

  test('MTS catalog requires its compiled capability and Noise', () {
    final row = candidate('de', 'mts_vless', transport: 'mts',
      protection: 'noise', features: ['mts_vless_v1', 'singbox_vless_v1']);
    (row['requirements'] as Map)['minimum_client_release'] = '1.5.0';
    expect(parse(catalog([row]), clientRelease: '1.5.0').selected.transport, 'mts');
    expect(() => decodeManagedTransportCatalog(catalog([row]), platform: HostPlatform.windows,
      clientRelease: '1.5.0', runtimeFeatures: {RuntimeTransportFeature.vless}),
      throwsA(isA<TransportManifestFailure>()));
    row['protection'] = 'tls';
    expect(() => parse(catalog([row]), clientRelease: '1.5.0'),
      throwsA(isA<TransportManifestFailure>()));
  });

  test('Retired Avito cannot become the active route even with OpenFlux', () {
    final row = candidate('de', 'avito_vless', transport: 'avito',
      protection: 'openflux', features: ['avito_vless_v1', 'singbox_vless_v1']);
    (row['requirements'] as Map)['minimum_client_release'] = '2.1.0';
    expect(() => parse(catalog([row]), clientRelease: '2.1.0'), throwsA(isA<TransportManifestFailure>()));
    expect(() => decodeManagedTransportCatalog(catalog([row]), platform: HostPlatform.windows,
      clientRelease: '2.1.0', runtimeFeatures: {RuntimeTransportFeature.vless}),
      throwsA(isA<TransportManifestFailure>()));
  });

  test('Slipstream catalog requires its own compiled capability and TCP-only VLESS chain', () {
    final row = candidate('de', 'slipstream_vless', transport: 'slipstream',
      protection: 'tls', features: ['singbox_vless_v1', 'slipstream_vless_v1']);
    (row['requirements'] as Map)['minimum_client_release'] = '1.5.0';
    expect(parse(catalog([row]), clientRelease: '1.5.0').selected.transport, 'slipstream');
    expect(() => decodeManagedTransportCatalog(catalog([row]), platform: HostPlatform.windows,
      clientRelease: '1.5.0', runtimeFeatures: {RuntimeTransportFeature.vless, RuntimeTransportFeature.dnsttVless}),
      throwsA(isA<TransportManifestFailure>().having((failure) => failure.code,
        'code', 'transport_catalog_incompatible')));
    (row['parameters'] as Map)['network'] = 'udp';
    expect(() => parse(catalog([row]), clientRelease: '1.5.0'),
      throwsA(isA<TransportManifestFailure>().having((failure) => failure.code,
        'code', 'transport_catalog_invalid')));
  });

  test('direct WARP has no node and requires the client that understands it', () {
    final direct = candidate('', 'warp_free', protocol: 'warp', transport: 'udp',
        protection: 'warp', features: [])
      ..['candidate_ref'] = 'warp:warp_free:warp_direct'
      ..['warp_mode'] = 'warp_direct'
      ..['country_code'] = 'ZZ';
    (direct['requirements'] as Map)['minimum_client_release'] = '1.5.0+4099';
    (direct['requirements'] as Map)['minimum_core_release'] = '1.2.8';
    final value = catalog([candidate('de', 'legacy_reality_fallback'), direct]);
    final parsed = decodeManagedTransportCatalog(value, platform: HostPlatform.windows,
      clientRelease: '1.5.0+4099', coreRelease: '1.2.9',
      runtimeFeatures: RuntimeTransportFeature.values.toSet());
    expect(parsed.candidates.last.nodeCode, isEmpty);
    expect(parsed.candidates.last.countryCode, 'ZZ');
    expect(() => decodeManagedTransportCatalog(value, platform: HostPlatform.windows,
      clientRelease: '1.5.0+4098', coreRelease: '1.2.9',
      runtimeFeatures: RuntimeTransportFeature.values.toSet()),
      throwsA(isA<TransportManifestFailure>().having((failure) => failure.code,
        'code', 'transport_catalog_incompatible')));
  });
  test('typed delivery candidates separate ingress family and address generation', () {
    Map<String, Object?> delivery(String family, int generation) {
      final row = candidate('de', 'legacy_reality_fallback');
      row['candidate_ref'] = 'de:legacy_reality_fallback:endpoint_$family:$family:g$generation';
      row['parameters'] = <String, Object?>{...row['parameters'] as Map<String, Object?>,
        'family': family, 'delivery_endpoint_id': family, 'endpoint_generation': generation,
      };
      (row['requirements'] as Map)['minimum_client_release'] = '1.5.0';
      return row;
    }
    final rows = [candidate('de', 'legacy_reality_fallback'),
      delivery('ipv4', 1), delivery('ipv6', 1), delivery('ipv6', 2)];
    final decoded = parse(catalog(rows), clientRelease: '1.5.0');
    expect(decoded.candidates.map((row) => row.family), ['ipv4', 'ipv4', 'ipv6', 'ipv6']);
    expect(decoded.candidates.map((row) => row.endpointGeneration), [null, 1, 1, 2]);
    expect(decoded.candidates.map((row) => row.deliveryEndpointId), [null, 'ipv4', 'ipv6', 'ipv6']);
    expect(decoded.candidates.map((row) => row.candidateRef).toSet(), hasLength(4));
    expect(() => parse(catalog(rows), clientRelease: '1.4.0'),
      throwsA(isA<TransportManifestFailure>().having((failure) => failure.code,
        'code', 'transport_catalog_incompatible')));
    rows[2]['candidate_ref'] = rows[1]['candidate_ref'];
    expect(() => parse(catalog(rows), clientRelease: '1.5.0'),
      throwsA(isA<TransportManifestFailure>()));
  });

  test('WARP chain candidates keep the node exit only when WARP is first', () {
    final ordinary = candidate('de', 'legacy_reality_fallback');
    Map<String, Object?> chain(String mode) {
      final row = candidate('de', 'legacy_reality_fallback');
      row['candidate_ref'] = 'de:legacy_reality_fallback:$mode';
      row['warp_mode'] = mode;
      row['country_code'] = mode == 'warp_over_proxy' ? 'ZZ' : 'DE';
      (row['requirements'] as Map)['minimum_client_release'] = '1.4.0';
      return row;
    }
    final value = catalog([ordinary, chain('proxy_over_warp'), chain('warp_over_proxy')]);
    final parsed = decodeManagedTransportCatalog(value, platform: HostPlatform.windows,
      clientRelease: '1.4.0', runtimeFeatures: RuntimeTransportFeature.values.toSet());
    expect(parsed.candidates.map((row) => row.warpMode),
      [null, 'proxy_over_warp', 'warp_over_proxy']);
    expect(parsed.candidates.map((row) => row.countryCode), ['DE', 'DE', 'ZZ']);
    expect(() => decodeManagedTransportCatalog(value, platform: HostPlatform.windows,
      clientRelease: '1.3.0', runtimeFeatures: RuntimeTransportFeature.values.toSet()),
      throwsA(isA<TransportManifestFailure>()
        .having((failure) => failure.code, 'code', 'transport_catalog_incompatible')));
    value['candidates'] = [ordinary, chain('warp_over_proxy')..['country_code'] = 'DE'];
    expect(() => decodeManagedTransportCatalog(value, platform: HostPlatform.windows,
      clientRelease: '1.4.0', runtimeFeatures: RuntimeTransportFeature.values.toSet()),
      throwsA(isA<TransportManifestFailure>()));
  });

  test('one egress catalog retains every authorized protocol and payload identity', () {
    const label = 'Германия · VLESS REALITY · мост 2';
    final value = parse(catalog([
      candidate('de', 'legacy_reality_fallback')..['display_name'] = label,
      candidate('de', 'grpc_443_primary', transport: 'grpc', protection: 'tls',
        features: ['singbox_vless_v1', 'singbox_grpc_v1']),
      candidate('de', 'awg31_lab', protocol: 'awg', transport: 'udp', protection: 'awg31',
        features: ['pokrov_awg31_endpoint_v1']),
      candidate('de', 'hy2_lab', protocol: 'hysteria2', transport: 'udp', protection: 'tls',
        features: ['singbox_hysteria2_v1']),
    ]), node: 'de');
    expect(value.candidates.map((item) => item.protocol), ['vless', 'vless', 'awg', 'hysteria2']);
    expect(value.selected.candidateRef, 'de:legacy_reality_fallback');
    expect(value.selected.displayName, label);
    expect(value.candidates[1].displayName, isNull, reason: 'older encrypted cached catalogs remain readable');
    final payload = ManagedProfilePayload(profileName: 'test', configPayload: '{}', transportCatalog: value);
    expect(payload.copyWith(configPayload: '{"route":{}}').transportCatalog, same(value));
    expect(() => value.candidates.clear(), throwsUnsupportedError);
  });

  test('catalog rejects secret fields, missing selection and changed egress', () {
    final secret = candidate('de', 'legacy_reality_fallback');
    (secret['parameters'] as Map)['private_key'] = 'not-catalog-material';
    expect(() => parse(catalog([secret])), throwsA(isA<TransportManifestFailure>()));
    final missing = catalog([candidate('de', 'legacy_reality_fallback')]);
    missing['selected_candidate_ref'] = 'pl:legacy_reality_fallback';
    expect(() => parse(missing), throwsA(isA<TransportManifestFailure>()));
    expect(() => parse(catalog([candidate('de', 'legacy_reality_fallback')]), node: 'pl'),
      throwsA(isA<TransportManifestFailure>()));
  });

  test('unknown Core release cannot satisfy a mandatory version requirement', () {
    final row = candidate('de', 'legacy_reality_fallback');
    (row['requirements'] as Map)['minimum_core_release'] = '1.1.0';
    expect(() => parse(catalog([row])), throwsA(isA<TransportManifestFailure>()
      .having((failure) => failure.code, 'code', 'transport_catalog_incompatible')));
    expect(() => decodeManagedTransportCatalog(catalog([candidate('de', 'legacy_reality_fallback')]),
      platform: HostPlatform.windows, clientRelease: '1.2.0', runtimeFeatures: const {}),
      throwsA(isA<TransportManifestFailure>()));
  });

  test('XHTTP REALITY requires both compiled features and an empty VLESS flow', () {
    final row = candidate('de', 'xhttp_reality', transport: 'xhttp', features: [
      'singbox_vless_v1', 'singbox_xhttp_v1', 'singbox_tls_v1',
      'singbox_utls_v1', 'singbox_reality_v1',
    ]);
    expect(parse(catalog([row])).selected.protection, 'reality');
    (row['requirements'] as Map)['required_features'] = ['singbox_vless_v1', 'singbox_xhttp_v1'];
    expect(() => parse(catalog([row])), throwsA(isA<TransportManifestFailure>()));
    (row['requirements'] as Map)['required_features'] = [for (final feature in RuntimeTransportFeature.values) feature.wireName];
    (row['parameters'] as Map)['flow'] = 'xtls-rprx-vision';
    expect(() => parse(catalog([row])), throwsA(isA<TransportManifestFailure>()));
  });
}
