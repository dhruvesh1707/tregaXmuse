import 'firestore_convert.dart';

/// One entry in the caller's block list
/// (`users/{uid}/blocked/{blockedUid}`).
///
/// Written only by the `blockUser` callable. The app reads the
/// list to hide blocked sellers' listings and to render the
/// Blocked users screen in Settings.
class BlockedUser {
  /// The blocked user's uid, also the doc ID.
  final String uid;
  final DateTime? blockedAt;

  const BlockedUser({required this.uid, this.blockedAt});

  factory BlockedUser.fromFirestore(
    Map<String, dynamic> data,
    String id,
  ) {
    return BlockedUser(
      uid: data['blockedUid'] as String? ?? id,
      blockedAt: data['blockedAt'] == null
          ? null
          : firestoreDate(data['blockedAt']),
    );
  }
}
