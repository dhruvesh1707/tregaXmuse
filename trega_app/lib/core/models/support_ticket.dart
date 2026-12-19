import 'firestore_convert.dart';

/// Support ticket categories, matching the wire values the
/// `createSupportTicket` callable accepts.
abstract final class SupportCategories {
  static const String order = 'order';
  static const String payment = 'payment';
  static const String listing = 'listing';
  static const String kyc = 'kyc';
  static const String account = 'account';
  static const String other = 'other';

  /// Picker rows in display order: wire value plus plain label.
  static const List<(String, String)> all = [
    (order, 'Order or delivery'),
    (payment, 'Payment or refund'),
    (listing, 'Listing or selling'),
    (kyc, 'KYC verification'),
    (account, 'Account'),
    (other, 'Something else'),
  ];

  static String labelFor(String category) {
    for (final (value, label) in all) {
      if (value == category) return label;
    }
    return 'Support';
  }
}

/// Ticket lifecycle: `open` waits for the team, `answered` means the
/// team replied last, `closed` is done. Wire values match the
/// `supportTickets` collection design.
abstract final class SupportTicketStatus {
  static const String open = 'open';
  static const String answered = 'answered';
  static const String closed = 'closed';

  static String labelFor(String status) {
    switch (status) {
      case answered:
        return 'Answered';
      case closed:
        return 'Closed';
      default:
        return 'Open';
    }
  }
}

/// One support conversation between a user and the Trega team.
///
/// This is support communication with Trega, never buyer to seller
/// chat. The doc lives at `supportTickets/{ticketId}` and is written
/// only by callables; the app reads it.
class SupportTicket {
  final String id;
  final String uid;
  final String category;
  final String subject;
  final String status;
  final String? orderId;
  final String? listingId;
  final bool unreadForUser;
  final DateTime? createdAt;
  final DateTime? updatedAt;
  final DateTime? lastMessageAt;

  const SupportTicket({
    required this.id,
    required this.uid,
    required this.category,
    required this.subject,
    required this.status,
    this.orderId,
    this.listingId,
    this.unreadForUser = false,
    this.createdAt,
    this.updatedAt,
    this.lastMessageAt,
  });

  bool get isClosed => status == SupportTicketStatus.closed;

  /// Most recent activity, for sorting and the list timestamp.
  DateTime? get activityAt => lastMessageAt ?? updatedAt ?? createdAt;

  factory SupportTicket.fromFirestore(
    Map<String, dynamic> data,
    String docId,
  ) {
    return SupportTicket(
      id: docId,
      uid: data['uid'] as String? ?? '',
      category: data['category'] as String? ?? SupportCategories.other,
      subject: data['subject'] as String? ?? '',
      status: data['status'] as String? ?? SupportTicketStatus.open,
      orderId: data['orderId'] as String?,
      listingId: data['listingId'] as String?,
      unreadForUser: data['unreadForUser'] as bool? ?? false,
      createdAt:
          data['createdAt'] == null ? null : firestoreDate(data['createdAt']),
      updatedAt:
          data['updatedAt'] == null ? null : firestoreDate(data['updatedAt']),
      lastMessageAt: data['lastMessageAt'] == null
          ? null
          : firestoreDate(data['lastMessageAt']),
    );
  }
}

/// One message inside a ticket thread
/// (`supportTickets/{ticketId}/messages/{msgId}`).
class SupportMessage {
  final String id;

  /// Sender: the ticket owner's uid, or the literal `admin`.
  final String from;
  final String text;
  final String? photoUrl;
  final DateTime? createdAt;

  const SupportMessage({
    required this.id,
    required this.from,
    required this.text,
    this.photoUrl,
    this.createdAt,
  });

  bool get isFromTeam => from == 'admin';

  factory SupportMessage.fromFirestore(
    Map<String, dynamic> data,
    String docId,
  ) {
    return SupportMessage(
      id: docId,
      from: data['from'] as String? ?? '',
      text: data['text'] as String? ?? '',
      photoUrl: data['photoUrl'] as String?,
      createdAt:
          data['createdAt'] == null ? null : firestoreDate(data['createdAt']),
    );
  }
}
