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
/// - `verifyAadhaarOtp`  ({refId, otp}) -> {success, verified, name?, dob?, ...}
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

  /// Step 2: verifies the OTP against BulkPe. Returns the verified
  /// demographic fields (name, dob, gender, address) on success.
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

  // ---------------------------------------------------------- account

  /// Deletes the caller's account and every record tied to it, server-side:
  /// profile, listings (+ photos), bids, orders, reviews, reports,
  /// notifications, KYC, and the Auth user itself. No undo, the UI
  /// confirms explicitly before calling this.
  Future<void> deleteAccount() async {
    await _functions.httpsCallable('deleteAccount').call();
  }
}

