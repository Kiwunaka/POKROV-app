// Generated from platform shared facts via scripts/sync_shared_surface_facts.py.
// Do not edit this projection by hand.

import 'package:pokrov_core_domain/core_domain.dart';

abstract final class PlatformProductFacts {
  static const productFactsSha256 =
      'a7f3670cacb8e93419e232890a326067aeff0b14d7063967373c3a195bdaaee2';
  static const publicUrlsSha256 =
      '022f7ba577714bdc0bffd3cc00254309af346ef0c8fc62fe9c52e40d72a0de67';
  static const commercialRevision = '2026-12-24.1';
  static const commercialContractSha256 =
      'da36bdcb6ef1247721f103b310b184625142f6a02b899f958111340e8f5698a9';
  static const tariffCatalogSha256 =
      '334e10c7193525c3b8560c231101f01ab85fbfc0049838a3c9758f0f8eb36a57';
  static const trialDays = 5;
  static const telegramRewardDays = 5;
  static const referralFriendDays = 5;
  static const referralReferrerDays = 10;
  static const referralHoldHours = 72;
  static const defaultRuntimeCore = RuntimeCore.singBox;
  static const advancedFallbackCore = RuntimeCore.xray;
  static const defaultRouteMode = RouteMode.allExceptRu;
  static const publicReleaseTargets = <ClientPlatform>[
    ClientPlatform.android,
    ClientPlatform.windows,
  ];
  static const readinessOnlyTargets = <ClientPlatform>[
    ClientPlatform.ios,
    ClientPlatform.macos,
  ];
  static const offerPath = '/offer/';
  static const privacyPath = '/privacy/';
  static const offerUrl = 'https://pokrov.space/offer/';
  static const privacyUrl = 'https://pokrov.space/privacy/';
  static const githubReleasesUrl = 'https://github.com/Kiwunaka/pokrov/releases';
  static const supportBot = '@pokrov_supportbot';
  static const feedbackBot = '@pokrov_feedbackbot';
  static const publicChannel = '@pokrov_vpn';
  static const supportEmail = 'support@pokrov.space';
}
