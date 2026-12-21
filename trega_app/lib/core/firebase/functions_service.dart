import 'package:cloud_functions/cloud_functions.dart';

import '../analytics/analytics_service.dart';

/// Extracts a human-readable message from a callable failure.
///
/// Firebase wraps server `HttpsError`s in [FirebaseFunctionsException]
/// carrying the exact message the function threw, surface that instead of
/// a generic "try again" so the user knows what actually went wrong.
String functionsErrorMessage(Object e, {String fallback = 'Something went wrong. Please try again.'}) {
  if (e is FirebaseFunctionsException) {
    final msg = e.message;
    if (msg != null && msg.isNotEmpty) return msg;
  }
  return fallback;
}

/// Secure bridge to server-side integrations.
///
/// The app NEVER talks to BulkPe or Cashfree directly, API tokens/secrets
/// live only in Cloud Functions secrets (`firebase functions:secrets:set`:
/// `BULKPE_API_TOKEN`, `CASHFREE_APP_ID`, `CASHFREE_SECRET_KEY`,
/// `CASHFREE_ENV`). These callables invoke the deployed functions in
/// `~/workspace/trega/trega_functions/` (region `asia-south1`).
///
/// Callable names (exact, must match `trega_functions/src/index.ts`):
/// - `requestAadhaarOtp` ({aadhaarNumber}) -> {success, refId, message}
/// - `verifyAadhaarOtp`  ({refId, otp}) -> {success, verified, name?}
/// - `createCashfreeOrder` ({bidId, customerPhone, deliveryAddress?, deliveryType?}), bid-only: the buyer can check out only after the seller accepts their offer
///   -> {success, paymentSessionId, cfOrderId, orderId}
/// - `placeBid` ({listingId, amount}) -> {success, bidId}
/// - `acceptBid` ({bidId}) -> {success}
/// - `rejectBid` ({bidId}) -> {success}
/// - `cancelAcceptance` ({bidId}) -> {success}
/// - `fileDispute` ({orderId, reason, description, photoUrls?}) ->
///   {filed}, buyer reports a problem with a delivered order inside
///   the 72-hour window; one report per order, enforced server-side
/// - `submitParcelInfo` ({orderId, weightKg, lengthCm, breadthCm,
///   heightCm}) -> {submitted, shipmentCreated}, seller sends the packed
///   parcel size after payment so the courier booking can proceed; the
///   server validates the caps and the order state
/// - `recordListingView` ({listingId}) -> {counted, viewCount}, IG-style
///   view counter: call only after 3s of continuous detail visibility
/// - `deleteAccount` () -> {deleted}, wipes the account completely
/// - `deleteOwnListing` ({listingId}) -> {deleted}, seller deletes their
///   own listing; refused when sold or an offer is accepted
/// - `reviewListing` ({listingId, approve, reason?}) -> {success, status}
///   (admin custom claim only)
/// - `submitRating` ({orderId, stars, text?}) -> {success}, one rating
///   per side per delivered order; updates the ratee's aggregates
/// - `confirmDelivery` ({orderId}) -> {success}, buyer confirms receipt
///   after the courier marks delivered; starts the support window
/// - `saveSearch` ({query, categoryId?, maxPrice?, city?}) ->
///   {success, searchId}, cap 10 per user
/// - `deleteSavedSearch` ({searchId}) -> {success}
/// - `editListingPrice` ({listingId, price}) -> {success}, stamps the
///   previous price and notifies favouriters on a drop
/// - `updateListingPickup` ({listingId, pickupAddress, pickupLat?,
///   pickupLng?, pickupAccuracyM?, locationSource}) -> {success},
///   booked orders keep their own snapshot
/// - `createSupportTicket` ({category, subject, message, orderId?,
///   listingId?}) -> {success, ticketId}, opens a support thread;
///   the first message text rides in `message`
/// - `replySupportTicket` ({ticketId, text?, photoUrl?}) ->
///   {success}, owner reply reopens, admin reply answers; a photo
///   reply carries the uploaded `supportMedia/` URL
/// - `closeSupportTicket` ({ticketId}) -> {success}
/// - `getReferralInfo` () -> {code, referredBy?, canAttribute?,
///   referralRewardsEarned, referralRewardCap}, the caller's
///   shareable referral code plus cap progress (a referrer
///   earns for at most 10 friends; the invitee reward is not
///   capped by the referrer cap)
/// - `attributeReferral` ({code}) -> {success}, first login only;
///   refused when already attributed or the account is older
///   than 7 days
/// - `submitPayoutUpi` ({payoutId, upiId, saveForReuse}) ->
///   {success}, attaches a UPI ID to one referral payout; with
///   consent it is also saved to the private payout doc for reuse
/// - `blockUser` ({targetUid}) -> {blocked, rejectedBids}, hides
///   the target's listings from the caller, stops offers between
///   the pair both ways, and rejects open offers between them;
///   the blocked user is never notified
/// - `unblockUser` ({targetUid}) -> {blocked}, restores
///   visibility; offers rejected at block time stay rejected
class FunctionsService {
  FunctionsService(this._functions);

  final FirebaseFunctions _functions;

  // ------------------------------------------------------------ KYC (BulkPe)

  /// Step 1 of Aadhaar verification: sends an OTP to the Aadhaar-linked
  /// mobile number. Returns the BulkPe `refId` to use in step 2.
  ///
  /// The Aadhaar number is sent only to our own Cloud Function over TLS;
  /// it is never persisted in Firestore.
  Future<String> requestAadhaarOtp(String aadhaarNumber) async {
    final result = await _functions
        .httpsCallable('requestAadhaarOtp')
        .call({'aadhaarNumber': aadhaarNumber});
    final data = Map<String, dynamic>.from(result.data as Map);
    return data['refId'] as String;
  }

  /// Step 2: verifies the OTP against BulkPe. On success the
  /// server keeps only the verified name, the result, and an
  /// 18-or-older note; date of birth, gender and address are
  /// never stored. An under-18 Aadhaar fails with a clear
  /// server message the KYC screen renders.
  Future<Map<String, dynamic>> verifyAadhaarOtp(
      String refId, String otp,) async {
    final result = await _functions
        .httpsCallable('verifyAadhaarOtp')
        .call({'refId': refId, 'otp': otp});
    return Map<String, dynamic>.from(result.data as Map);
  }

  // -------------------------------------------------------- Cashfree orders

  /// Creates a Cashfree payment session for a listing (optionally via an
  /// accepted bid). The server reads the authoritative price from Firestore
  /// and creates the `orders/{orderId}` doc with `paymentStatus: 'PENDING'`.
  /// Returns `paymentSessionId` for the Cashfree SDK + the new `orderId`.
  Future<Map<String, dynamic>> createCashfreeOrder({
    required String bidId,
    required String customerPhone,
    Map<String, String>? deliveryAddress,
    String deliveryType = 'standard',
    double? buyerLat,
    double? buyerLng,
  }) async {
    final result =
        await _functions.httpsCallable('createCashfreeOrder').call({
      'bidId': bidId,
      'customerPhone': customerPhone,
      if (deliveryAddress != null) 'deliveryAddress': deliveryAddress,
      'deliveryType': deliveryType,
      // Sent only when the buyer shared a location at checkout, so
      // the server can apply the 50 km Express distance rule.
      if (buyerLat != null) 'buyerLat': buyerLat,
      if (buyerLng != null) 'buyerLng': buyerLng,
    });
    return Map<String, dynamic>.from(result.data as Map);
  }

  /// Verifies a payment server-side. Call after the Cashfree SDK reports
  /// success, the app must treat the order as paid ONLY when this returns
  /// `paymentStatus: 'SUCCESS'`. The server asks Cashfree's Orders API
  /// directly with the secret key; the SDK's on-device callback alone is
  /// never proof that money moved.
  Future<Map<String, dynamic>> verifyPayment({required String orderId}) async {
    final result = await _functions
        .httpsCallable('verifyPayment')
        .call({'orderId': orderId});
    final data = Map<String, dynamic>.from(result.data as Map);
    if (data['paymentStatus'] == 'SUCCESS') {
      TregaAnalytics.paymentSuccess(orderId: orderId);
    }
    return data;
  }

  // ------------------------------------------------------------ bids/offers

  /// Places a bid on a live listing. Server validates: not the seller,
  /// listing is live, amount > 0.
  Future<String> placeBid({
    required String listingId,
    required double amount,
  }) async {
    final result = await _functions
        .httpsCallable('placeBid')
        .call({'listingId': listingId, 'amount': amount});
    final data = Map<String, dynamic>.from(result.data as Map);
    TregaAnalytics.offerMade(listingId: listingId, amount: amount);
    return data['bidId'] as String;
  }

  /// Accepts an offer (seller only). Server marks the offer accepted,
  /// rejects the other open offers and reserves the listing for the winner
  /// (`listings/{id}.acceptedBidId`) until they pay.
  Future<void> acceptBid({required String bidId}) async {
    await _functions.httpsCallable('acceptBid').call({'bidId': bidId});
    TregaAnalytics.offerAccepted(bidId: bidId);
  }

  /// Rejects one open offer (seller only). The buyer is notified and may
  /// send a new offer afterwards.
  Future<void> rejectBid({required String bidId}) async {
    await _functions.httpsCallable('rejectBid').call({'bidId': bidId});
  }

  /// Cancels an accepted offer (seller only, e.g. the buyer never paid).
  /// The listing opens up for offers again.
  Future<void> cancelAcceptance({required String bidId}) async {
    await _functions.httpsCallable('cancelAcceptance').call({'bidId': bidId});
  }

  /// Reports a problem with a delivered order (buyer only). The server
  /// enforces the 72-hour window from delivery and the one-report-per-
  /// order rule; filing freezes the seller's settlement until the
  /// admin resolves the report.
  Future<void> fileDispute({
    required String orderId,
    required String reason,
    required String description,
    List<String> photoUrls = const [],
  }) async {
    await _functions.httpsCallable('fileDispute').call({
      'orderId': orderId,
      'reason': reason,
      'description': description,
      'photoUrls': photoUrls,
    });
    TregaAnalytics.disputeFiled(orderId: orderId);
  }

  /// Sends the packed parcel size for a paid order (seller only). The
  /// server validates the caps, writes the size onto the order, and
  /// lets the waiting courier booking proceed. The seller answers from
  /// the prompt on the order tracking screen, after the sale.
  Future<void> submitParcelInfo({
    required String orderId,
    required double weightKg,
    required double lengthCm,
    required double breadthCm,
    required double heightCm,
  }) async {
    await _functions.httpsCallable('submitParcelInfo').call({
      'orderId': orderId,
      'weightKg': weightKg,
      'lengthCm': lengthCm,
      'breadthCm': breadthCm,
      'heightCm': heightCm,
    });
  }

  // ------------------------------------------------------- listing views

  /// Records a listing view, Instagram-style. Call this ONLY after the
  /// detail screen has been continuously visible for 3 seconds (IG's
  /// video-view threshold), never on plain screen open. The server
  /// ignores seller self-views and enforces a 1-hour per-viewer cooldown,
  /// so replays count like IG but tap-spam can't game the counter.
  /// Fire-and-forget: never block UI on the result.
  Future<void> recordListingView({required String listingId}) async {
    await _functions
        .httpsCallable('recordListingView')
        .call({'listingId': listingId});
  }

  // ---------------------------------------------------------- listings

  /// Deletes the caller's own listing, server-side: bids, doc, private
  /// details and media. Refused when the listing is sold or has an
  /// accepted offer (the offer reserves it for the buyer until they pay).
  /// The UI confirms explicitly before calling this.
  Future<void> deleteOwnListing({required String listingId}) async {
    await _functions
        .httpsCallable('deleteOwnListing')
        .call({'listingId': listingId});
  }

  /// Changes the price of the caller's own live or pending listing.
  /// The server stamps `previousPrice` and `priceUpdatedAt`, re-runs
  /// the price sanity check, and notifies favouriters on a drop.
  /// Price edits never write the listing doc directly from the app.
  Future<void> editListingPrice({
    required String listingId,
    required double price,
  }) async {
    await _functions.httpsCallable('editListingPrice').call({
      'listingId': listingId,
      'price': price,
    });
  }

  /// Updates the pickup address and point of the caller's own
  /// listing. The server writes the precise point to
  /// `private/details` (bumping `pickupPointVersion`) and the
  /// rounded point plus city to the listing doc. Booked orders
  /// keep the snapshot they were placed with.
  Future<void> updateListingPickup({
    required String listingId,
    required Map<String, String> pickupAddress,
    double? pickupLat,
    double? pickupLng,
    double? pickupAccuracyM,
    required String locationSource,
  }) async {
    await _functions.httpsCallable('updateListingPickup').call({
      'listingId': listingId,
      'pickupAddress': pickupAddress,
      if (pickupLat != null) 'pickupLat': pickupLat,
      if (pickupLng != null) 'pickupLng': pickupLng,
      if (pickupAccuracyM != null) 'pickupAccuracyM': pickupAccuracyM,
      'locationSource': locationSource,
    });
  }

  // --------------------------------------------------- ratings and delivery

  /// Rates the other side of a delivered order (1 to 5 stars, with
  /// an optional note of at most 300 characters). One rating per
  /// side per order; the server updates the ratee's aggregates.
  Future<void> submitRating({
    required String orderId,
    required int stars,
    String? text,
  }) async {
    await _functions.httpsCallable('submitRating').call({
      'orderId': orderId,
      'stars': stars,
      if (text != null && text.trim().isNotEmpty) 'text': text.trim(),
    });
  }

  /// Confirms receipt of a delivered order (buyer only). Starts
  /// the 72-hour support window from the confirmation time.
  Future<void> confirmDelivery({required String orderId}) async {
    await _functions
        .httpsCallable('confirmDelivery')
        .call({'orderId': orderId});
  }

  // --------------------------------------------------------- saved searches

  /// Saves a search so the caller is notified when a matching
  /// listing goes live. The server enforces the cap of 10 and
  /// stores [query] and [city] lowercase; pass them already
  /// trimmed and lowercased, or null to leave that filter open.
  Future<void> saveSearch({
    required String query,
    String? categoryId,
    double? maxPrice,
    String? city,
  }) async {
    await _functions.httpsCallable('saveSearch').call({
      'query': query,
      if (categoryId != null) 'categoryId': categoryId,
      if (maxPrice != null) 'maxPrice': maxPrice,
      if (city != null) 'city': city,
    });
  }

  /// Deletes one of the caller's saved searches.
  Future<void> deleteSavedSearch({required String searchId}) async {
    await _functions
        .httpsCallable('deleteSavedSearch')
        .call({'searchId': searchId});
  }

  // -------------------------------------------------------- support tickets

  /// Opens a support ticket and returns its id. The first message
  /// text goes in [message]; a photo, when the user picked one, is
  /// uploaded to `supportMedia/{ticketId}/` afterwards and sent
  /// with [replySupportTicket], because the storage rule needs
  /// the ticket to exist first.
  Future<String> createSupportTicket({
    required String category,
    required String subject,
    required String message,
    String? orderId,
    String? listingId,
  }) async {
    final result =
        await _functions.httpsCallable('createSupportTicket').call({
      'category': category,
      'subject': subject,
      'message': message,
      if (orderId != null && orderId.isNotEmpty) 'orderId': orderId,
      if (listingId != null && listingId.isNotEmpty)
        'listingId': listingId,
    });
    final data = Map<String, dynamic>.from(result.data as Map);
    final ticketId = data['ticketId'] ?? data['id'];
    if (ticketId is String && ticketId.isNotEmpty) return ticketId;
    throw StateError('Support ticket was created without an id.');
  }

  /// Adds a message to a ticket. At least one of [text] and
  /// [photoUrl] must carry content; the photo-only call is how a
  /// picked photo joins the thread after upload.
  Future<void> replySupportTicket({
    required String ticketId,
    String? text,
    String? photoUrl,
  }) async {
    await _functions.httpsCallable('replySupportTicket').call({
      'ticketId': ticketId,
      if (text != null && text.trim().isNotEmpty) 'text': text.trim(),
      if (photoUrl != null && photoUrl.isNotEmpty) 'photoUrl': photoUrl,
    });
  }

  /// Closes a ticket (owner or admin). Closed tickets accept no
  /// further replies; the thread stays readable.
  Future<void> closeSupportTicket({required String ticketId}) async {
    await _functions
        .httpsCallable('closeSupportTicket')
        .call({'ticketId': ticketId});
  }

  /// Clears the unread flag for the signed-in user on this ticket.
  /// Fire and forget from the thread screen: a failure only means
  /// the dot survives until the next reply, so it never blocks
  /// reading the thread.
  Future<void> markSupportTicketRead({required String ticketId}) async {
    await _functions
        .httpsCallable('markSupportTicketRead')
        .call({'ticketId': ticketId});
  }

  // ------------------------------------------------------------- referrals

  /// The caller's referral code and attribution state.
  Future<Map<String, dynamic>> getReferralInfo() async {
    final result =
        await _functions.httpsCallable('getReferralInfo').call();
    return Map<String, dynamic>.from(result.data as Map);
  }

  /// Attributes this account to the owner of [code]. First login
  /// only: the server refuses when the account is already
  /// attributed or was created more than 7 days ago, and refuses
  /// self-referral. Callers render the refusal and never block
  /// signup on it.
  Future<void> attributeReferral({required String code}) async {
    await _functions
        .httpsCallable('attributeReferral')
        .call({'code': code.trim().toUpperCase()});
  }

  /// Attaches a UPI ID to one of the caller's referral payouts,
  /// moving it from `pending_details` to `ready`. With
  /// [saveForReuse] the server also stores the UPI ID in the
  /// caller's private payout doc, only with the consent the UI
  /// collected. A UPI ID is never shown to another user.
  Future<void> submitPayoutUpi({
    required String payoutId,
    required String upiId,
    required bool saveForReuse,
  }) async {
    await _functions.httpsCallable('submitPayoutUpi').call({
      'payoutId': payoutId,
      'upiId': upiId.trim(),
      'saveForReuse': saveForReuse,
    });
  }

  // ---------------------------------------------------------- safety

  /// Blocks [targetUid] for the caller. The server hides the
  /// target's listings from the caller (the app filters on the
  /// blocked list), refuses offers between the pair in both
  /// directions, and rejects open offers between them. Returns
  /// how many open offers the block rejected. The blocked user
  /// is never notified.
  Future<int> blockUser({required String targetUid}) async {
    final result =
        await _functions.httpsCallable('blockUser').call({
      'targetUid': targetUid,
    });
    final data = result.data;
    if (data is Map && data['rejectedBids'] is num) {
      return (data['rejectedBids'] as num).toInt();
    }
    return 0;
  }

  /// Removes a block. Visibility returns at once; offers the
  /// block rejected stay rejected, a fresh offer may be sent.
  Future<void> unblockUser({required String targetUid}) async {
    await _functions.httpsCallable('unblockUser').call({
      'targetUid': targetUid,
    });
  }

  // ---------------------------------------------------------- account

  /// Deletes the caller's account and every record tied to it, server-side:
  /// profile, listings (+ photos), bids, orders, reviews, reports,
  /// notifications, KYC, and the Auth user itself. No undo, the UI
  /// confirms explicitly before calling this.
  Future<void> deleteAccount() async {
    await _functions.httpsCallable('deleteAccount').call();
  }
}

