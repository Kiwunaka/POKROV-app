import 'package:pokrov_core_domain/core_domain.dart';

const whitelistProfiles = {
  'mts_vless',
  'dnstt_vless',
  'slipstream_vless',
  'bitrix_hy2',
  'vk_teams_hy2',
  'yandex_board_hy2',
  'bitrix_board_hy2',
  'mtslink_vless',
  'ktalk_vless',
};

const relayProfiles = {'mts_vless', 'dnstt_vless', 'slipstream_vless', 'bitrix_hy2'};

String relayHost(String ref) {
  final parts = ref.split(':');
  if (parts.length != 3 || !relayProfiles.contains(parts[1]) || parts.first == 'auto') return '';
  if (parts.last == 'relay_lampa') return 'lampa';
  if (parts.last == 'relay_de2' && parts.first == 'de2') return 'de2';
  return '';
}

String whitelistExit(String ref) => relayHost(ref).isEmpty ? ref : ref.substring(0, ref.lastIndexOf(':'));

String whitelistProfile(String preference) {
  final parts = whitelistExit(preference).split(':');
  if (parts.length != 2 || !whitelistProfiles.contains(parts[1])) return '';
  return parts[1];
}

String automaticWhitelistPreference(String profile) => 'auto:$profile';

bool isAutomaticWhitelistPreference(String preference) =>
    preference.startsWith('auto:') && whitelistProfile(preference).isNotEmpty;

String pinnedCandidatePreference(String preference) =>
    isAutomaticWhitelistPreference(preference) ? '' : preference;

bool usesSelectedWhitelistProfile(TransportCandidate candidate, String preference) {
  final profile = whitelistProfile(preference);
  return profile.isEmpty
      ? !candidate.usesWhitelistTransport
      : candidate.usesWhitelistTransport && candidate.profileRef == profile;
}
