import 'package:cloud_firestore/cloud_firestore.dart';

import 'firestore_convert.dart';

/// A Trega user (buyer and/or seller).
class AppUser {
  final String id;
  final String name;
  final String phone;
  final String? email;
  final String? avatarUrl;
  final bool isVerifiedSeller;
  /// Aadhaar KYC state: `unverified` | `pending` | `verified` | `rejected`.
  /// Selling requires `verified`; buying and making offers do not.
  final String kycStatus;
  final double rating;
  final int reviewsCount;
  final DateTime? joinedAt;

  /// Server-written rating aggregates from `users/{uid}`:
  /// average stars (0 when unrated) and how many ratings back it.
  /// [rating] and [reviewsCount] mirror these for older call sites.
  final double ratingAvg;
  final int ratingCount;

  /// Server-written completed order counts. A seller with
  /// [completedSales] of 0 is a new seller and gets listing limits.
  final int completedSales;
  final int completedPurchases;

  /// This user's shareable referral code. Server-generated;
  /// null until the referral program first issues one.
  final String? referralCode;

  /// Uid of the user who referred this account, set once at
  /// signup by the `attributeReferral` callable. Server-written.
  final String? referredBy;

  /// True when an admin banned this account. Server-written only.
  final bool banned;
  final DateTime? bannedAt;
  final String? banReason;

  const AppUser({
    required this.id,
    required this.name,
    required this.phone,
    this.email,
    this.avatarUrl,
    this.isVerifiedSeller = false,
    this.kycStatus = 'unverified',
    this.rating = 0,
    this.reviewsCount = 0,
    this.joinedAt,
    this.ratingAvg = 0,
    this.ratingCount = 0,
    this.completedSales = 0,
    this.completedPurchases = 0,
    this.referralCode,
    this.referredBy,
    this.banned = false,
    this.bannedAt,
    this.banReason,
  });

  /// True until the first sale completes. New sellers can hold at
  /// most 3 live listings, and listings over Rs 20,000 get a review.
  bool get isNewSeller => completedSales == 0;

  factory AppUser.fromJson(Map<String, dynamic> json) {
    return AppUser(
      id: json['id'] as String,
      name: json['name'] as String,
      phone: json['phone'] as String? ?? '',
      email: json['email'] as String?,
      avatarUrl: json['avatar_url'] as String?,
      isVerifiedSeller: json['is_verified_seller'] as bool? ?? false,
      rating: (json['rating'] as num? ?? 0).toDouble(),
      reviewsCount: json['reviews_count'] as int? ?? 0,
      joinedAt: json['joined_at'] == null
          ? null
          : DateTime.tryParse(json['joined_at'] as String),
      ratingAvg: (json['rating_avg'] as num? ?? json['rating'] as num? ?? 0)
          .toDouble(),
      ratingCount:
          (json['rating_count'] as num? ?? json['reviews_count'] as num? ?? 0)
              .toInt(),
      completedSales: (json['completed_sales'] as num? ?? 0).toInt(),
      completedPurchases: (json['completed_purchases'] as num? ?? 0).toInt(),
      referralCode: json['referral_code'] as String?,
      referredBy: json['referred_by'] as String?,
      banned: json['banned'] as bool? ?? false,
      bannedAt: json['banned_at'] == null
          ? null
          : DateTime.tryParse(json['banned_at'] as String),
      banReason: json['ban_reason'] as String?,
    );
  }

  /// True once the user completed Aadhaar OTP verification.
  bool get isKycVerified => kycStatus == 'verified';

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'phone': phone,
      'email': email,
      'avatar_url': avatarUrl,
      'is_verified_seller': isVerifiedSeller,
      'rating': rating,
      'reviews_count': reviewsCount,
      'joined_at': joinedAt?.toIso8601String(),
      'rating_avg': ratingAvg,
      'rating_count': ratingCount,
      'completed_sales': completedSales,
      'completed_purchases': completedPurchases,
      'referral_code': referralCode,
      'referred_by': referredBy,
      'banned': banned,
      'banned_at': bannedAt?.toIso8601String(),
      'ban_reason': banReason,
    };
  }
}

/// Firestore serialization for `users/{uid}` documents.
///
/// Canonical fields (`trega_functions/FIRESTORE_MODEL.md`): `phone`, `name`,
/// `avatarUrl`, `role` (`buyer`|`seller`|`admin`), `verifiedSeller`,
/// `kycStatus` (`unverified`|`pending`|`verified`|`rejected`), `kycName?`,
/// `kycAgeVerified?`, `createdAt`.
///
/// Clients may only write their own doc on creation; `role`,
/// `verifiedSeller` and `kycStatus` are managed server-side (see
/// firestore.rules).
extension AppUserFirestore on AppUser {
  static AppUser fromFirestore(Map<String, dynamic> data, String uid) {
    final ratingAvg = (data['ratingAvg'] as num? ?? 0).toDouble();
    final ratingCount = (data['ratingCount'] as num? ?? 0).toInt();
    return AppUser(
      id: uid,
      name: data['name'] as String? ?? '',
      phone: data['phone'] as String? ?? '',
      email: data['email'] as String?,
      avatarUrl: data['avatarUrl'] as String?,
      isVerifiedSeller: data['verifiedSeller'] as bool? ?? false,
      kycStatus: data['kycStatus'] as String? ?? 'unverified',
      rating: ratingAvg,
      reviewsCount: ratingCount,
      joinedAt: data['createdAt'] == null
          ? null
          : firestoreDate(data['createdAt']),
      ratingAvg: ratingAvg,
      ratingCount: ratingCount,
      completedSales: (data['completedSales'] as num? ?? 0).toInt(),
      completedPurchases: (data['completedPurchases'] as num? ?? 0).toInt(),
      referralCode: data['referralCode'] as String?,
      referredBy: data['referredBy'] as String?,
      banned: data['banned'] as bool? ?? false,
      bannedAt: data['bannedAt'] == null
          ? null
          : firestoreDate(data['bannedAt']),
      banReason: data['banReason'] as String?,
    );
  }

  Map<String, dynamic> toFirestore() {
    return {
      'phone': phone,
      'name': name,
      'email': email,
      'avatarUrl': avatarUrl,
      'role': 'buyer',
      'verifiedSeller': isVerifiedSeller,
      'kycStatus': 'unverified',
      'createdAt': joinedAt == null
          ? FieldValue.serverTimestamp()
          : firestoreTimestamp(joinedAt!),
    };
  }
}
