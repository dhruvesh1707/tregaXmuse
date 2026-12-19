import 'firestore_convert.dart';

/// Referral program models: invites, payouts, and the caller's own
/// referral info from the `getReferralInfo` callable.
///
/// The reward is Rs 100 by UPI to both sides after the invited
/// user's first order fully clears (delivered, 72 hour support
/// window closed, no open dispute, settlement eligible or paid,
/// order value at least Rs 500). There is no credit wallet.
///
/// A referrer earns for at most 10 invited friends (at most
/// Rs 1,000). The cap binds the referrer only: the invited
/// friend always earns their own Rs 100 for their first
/// completed order, even when their referrer is at the cap.

/// Invite lifecycle on `referrals/{referralId}`:
/// `attributed`, `ordered`, `rewarded`, `blocked`.
abstract final class ReferralInviteStatus {
  static const String attributed = 'attributed';
  static const String ordered = 'ordered';
  static const String rewarded = 'rewarded';
  static const String blocked = 'blocked';

  static String labelFor(String status) {
    switch (status) {
      case ordered:
        return 'Order placed';
      case rewarded:
        return 'Reward earned';
      case blocked:
        return 'Not eligible';
      default:
        return 'Joined';
    }
  }

  /// Plain explanation shown under the invite.
  static String detailFor(String status) {
    switch (status) {
      case ordered:
        return 'Your friend placed their first order. The reward '
            'unlocks after delivery and the support window.';
      case rewarded:
        return 'Your friend completed their first order. '
            'Your reward is in the rewards list below.';
      case blocked:
        return 'This invite could not earn a reward.';
      default:
        return 'Your friend joined with your code. The reward '
            'unlocks after their first completed order.';
    }
  }
}

/// One invite where the caller is the referrer.
class ReferralInvite {
  final String id;
  final String status;
  final String? blockReason;
  final String? qualifyingOrderId;
  final DateTime? createdAt;
  final DateTime? rewardedAt;

  const ReferralInvite({
    required this.id,
    required this.status,
    this.blockReason,
    this.qualifyingOrderId,
    this.createdAt,
    this.rewardedAt,
  });

  factory ReferralInvite.fromFirestore(
    Map<String, dynamic> data,
    String docId,
  ) {
    return ReferralInvite(
      id: docId,
      status: data['status'] as String? ?? ReferralInviteStatus.attributed,
      blockReason: data['blockReason'] as String?,
      qualifyingOrderId: data['qualifyingOrderId'] as String?,
      createdAt:
          data['createdAt'] == null ? null : firestoreDate(data['createdAt']),
      rewardedAt:
          data['rewardedAt'] == null ? null : firestoreDate(data['rewardedAt']),
    );
  }
}

/// Payout lifecycle on `referralPayouts/{payoutId}`:
/// `pending_details`, `ready`, `paid`, `rejected`.
abstract final class ReferralPayoutStatus {
  static const String pendingDetails = 'pending_details';
  static const String ready = 'ready';
  static const String paid = 'paid';
  static const String rejected = 'rejected';

  static String labelFor(String status) {
    switch (status) {
      case ready:
        return 'Ready to pay';
      case paid:
        return 'Paid';
      case rejected:
        return 'Not approved';
      default:
        return 'UPI needed';
    }
  }
}

/// One Rs 100 reward owed to the caller.
class ReferralPayout {
  final String id;
  final String referralId;
  final String? orderId;
  final double amount;
  final String? upiId;
  final String status;
  final String? rejectReason;
  final DateTime? createdAt;
  final DateTime? readyAt;
  final DateTime? paidAt;
  final String? utr;

  const ReferralPayout({
    required this.id,
    required this.referralId,
    this.orderId,
    this.amount = 100,
    this.upiId,
    required this.status,
    this.rejectReason,
    this.createdAt,
    this.readyAt,
    this.paidAt,
    this.utr,
  });

  factory ReferralPayout.fromFirestore(
    Map<String, dynamic> data,
    String docId,
  ) {
    return ReferralPayout(
      id: docId,
      referralId: data['referralId'] as String? ?? '',
      orderId: data['orderId'] as String?,
      amount: (data['amount'] as num? ?? 100).toDouble(),
      upiId: data['upiId'] as String?,
      status: data['status'] as String? ??
          ReferralPayoutStatus.pendingDetails,
      rejectReason: data['rejectReason'] as String?,
      createdAt:
          data['createdAt'] == null ? null : firestoreDate(data['createdAt']),
      readyAt: data['readyAt'] == null ? null : firestoreDate(data['readyAt']),
      paidAt: data['paidAt'] == null ? null : firestoreDate(data['paidAt']),
      utr: data['utr'] as String?,
    );
  }
}

/// The caller's referral identity from `getReferralInfo`: their own
/// shareable code and, when present, who referred them.
class ReferralInfo {
  final String code;

  /// Uid of the referrer, when this account was attributed.
  /// Null when unknown or not attributed.
  final String? referredBy;

  /// True when the server says attribution is still open for this
  /// account (first login window). Null when the server did not
  /// say; the UI then offers the code entry and lets the server
  /// decide, rendering its answer honestly.
  final bool? canAttribute;

  /// Referral rewards this user has earned as a referrer, from
  /// `getReferralInfo`. Null when the server did not say; the
  /// screen then counts rewarded invites instead.
  final int? rewardsEarned;

  /// The referrer cap from `getReferralInfo`. Null when the
  /// server did not say; the screen falls back to the
  /// `referralRewardCap` feature flag.
  final int? rewardCap;

  const ReferralInfo({
    required this.code,
    this.referredBy,
    this.canAttribute,
    this.rewardsEarned,
    this.rewardCap,
  });

  String get shareLink => 'https://trega.in/r/$code';

  factory ReferralInfo.fromCallable(Map<String, dynamic> data) {
    String? str(String key) {
      final v = data[key];
      return v is String && v.isNotEmpty ? v : null;
    }

    final can = data['canAttribute'];
    int? intValue(List<String> keys) {
      for (final key in keys) {
        final v = data[key];
        if (v is num) return v.toInt();
      }
      return null;
    }

    return ReferralInfo(
      code: str('code') ?? str('referralCode') ?? '',
      referredBy: str('referredBy'),
      canAttribute: can is bool ? can : null,
      rewardsEarned:
          intValue(['referralRewardsEarned', 'rewardsEarned', 'earned']),
      rewardCap: intValue(['referralRewardCap', 'rewardCap', 'cap']),
    );
  }
}

/// Loose UPI ID validation: a name part, an at sign, and a bank
/// handle. The server validates again; this only catches typos
/// before the call so the user sees the problem next to the field.
bool isPlausibleUpiId(String value) {
  final v = value.trim();
  return RegExp(r'^[A-Za-z0-9._-]{2,}@[A-Za-z][A-Za-z0-9]{1,}$')
      .hasMatch(v);
}
