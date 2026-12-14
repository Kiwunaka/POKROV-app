part of '../../../app_first_runtime_bootstrap.dart';

class ClientLoyalty {
  const ClientLoyalty({
    required this.paidMonths,
    required this.awardedDays,
    required this.nextMonths,
    required this.nextDays,
    required this.levels,
  });

  final int paidMonths;
  final int awardedDays;
  final int? nextMonths;
  final int? nextDays;
  final List<({int months, int days, int creditedDays, bool awarded})> levels;

  factory ClientLoyalty.fromJson(Map<String, dynamic> json) => ClientLoyalty(
        paidMonths: _clientInt(json['paid_months']),
        awardedDays: _clientInt(json['awarded_days']),
        nextMonths: _clientNullableInt(json['next_months']),
        nextDays: _clientNullableInt(json['next_days']),
        levels: [
          for (final level in _clientListOfMaps(json['levels']))
            (
              months: _clientInt(level['months']),
              days: _clientInt(level['days']),
              creditedDays: _clientInt(level['credited_days']),
              awarded: level['awarded'] == true,
            ),
        ],
      );
}

class ClientBonusWheel {
  const ClientBonusWheel({
    required this.state,
    required this.canSpin,
    required this.nextSpinAt,
    required this.cooldownHours,
    required this.lastRewardDays,
    required this.lastDiscountPct,
    required this.prizes,
  });

  final String state;
  final bool canSpin;
  final String nextSpinAt;
  final int cooldownHours;
  final int lastRewardDays;
  final int lastDiscountPct;
  final List<({String key, String kind, int value, num chancePct})> prizes;

  static ClientBonusWheel? fromJson(Map<String, dynamic> json) {
    final state = _clientText(json['state']);
    if (json.isEmpty || state == 'disabled_until_feature_flag' || json['feature_flag_enabled'] == false) return null;
    final prizes = [
      for (final prize in _clientListOfMaps(json['display_sectors']))
        if (prize['chance_pct'] case final num chance)
          (
            key: _clientText(prize['key']),
            kind: _clientText(prize['kind']),
            value: _clientInt(prize['value']),
            chancePct: chance,
          ),
    ];
    return ClientBonusWheel(
      state: state,
      canSpin: state == 'ready' &&
          json['enabled'] == true &&
          json['eligible'] == true &&
          json['can_spin'] == true &&
          prizes.isNotEmpty,
      nextSpinAt: _clientText(json['next_spin_at']),
      cooldownHours: _clientInt(json['cooldown_hours']),
      lastRewardDays: _clientInt(json['last_reward_days']),
      lastDiscountPct: _clientInt(json['last_discount_pct']),
      prizes: prizes,
    );
  }
}
