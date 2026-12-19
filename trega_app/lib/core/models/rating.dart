import 'firestore_convert.dart';

/// One rating left after a completed order (`ratings/{orderId}_{raterUid}`).
///
/// Written only by the `submitRating` callable. One rating per side
/// per order: the buyer rates the seller and the seller rates the
/// buyer. [hidden] ratings are admin-hidden and readable only by
/// the rater and admins.
class UserRating {
  final String id;
  final String orderId;
  final String listingId;
  final String raterUid;
  final String rateeUid;

  /// Who rated: `buyer` or `seller`.
  final String raterRole;

  /// 1 to 5 stars.
  final int stars;

  /// Optional short note, at most 300 characters.
  final String text;
  final bool hidden;
  final DateTime? createdAt;

  const UserRating({
    required this.id,
    required this.orderId,
    required this.listingId,
    required this.raterUid,
    required this.rateeUid,
    required this.raterRole,
    required this.stars,
    this.text = '',
    this.hidden = false,
    this.createdAt,
  });

  factory UserRating.fromFirestore(Map<String, dynamic> data, String id) {
    return UserRating(
      id: id,
      orderId: data['orderId'] as String? ?? '',
      listingId: data['listingId'] as String? ?? '',
      raterUid: data['raterUid'] as String? ?? '',
      rateeUid: data['rateeUid'] as String? ?? '',
      raterRole: data['raterRole'] as String? ?? '',
      stars: (data['stars'] as num? ?? 0).toInt(),
      text: data['text'] as String? ?? '',
      hidden: data['hidden'] as bool? ?? false,
      createdAt: data['createdAt'] == null
          ? null
          : firestoreDate(data['createdAt']),
    );
  }
}
