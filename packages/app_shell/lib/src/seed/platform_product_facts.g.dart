// Generated from platform shared facts via scripts/sync_shared_surface_facts.py.
// Do not edit this projection by hand.

import 'package:pokrov_core_domain/core_domain.dart';

abstract final class PlatformProductFacts {
  static const productFactsSha256 =
      '2e3316e13892e8ed15ac1d06840438e6e38dd6e3a3f739d9384e416d84925b14';
  static const publicUrlsSha256 =
      '022f7ba577714bdc0bffd3cc00254309af346ef0c8fc62fe9c52e40d72a0de67';
  static const commercialRevision = '2026-12-29.1';
  static const commercialContractSha256 =
      'd45f1c01e837aaf584d7b2de9ebf1d317cb9c17dc033eb7e3b75bc8011d42513';
  static const tariffCatalogSha256 =
      '0cc7a2a1a56edf1d5630ca738ca276ef5e5428037cd0f96a219a13875aa98985';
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
