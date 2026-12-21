import 'package:cloud_firestore/cloud_firestore.dart' hide Order;

import '../models/app_notification.dart';
import '../models/bid.dart';
import '../models/blocked_user.dart';
import '../models/category.dart';
import '../models/kyc_verification.dart';
import '../models/listing.dart';
import '../models/order.dart';
import '../models/rating.dart';
import '../models/referral.dart';
import '../models/support_ticket.dart';
import '../models/saved_address.dart';
import '../models/saved_search.dart';
import '../models/user.dart';

/// Typed Firestore access for Trega.
///
/// Field names match the canonical Cloud Functions data model
/// (`~/workspace/trega/trega_functions/FIRESTORE_MODEL.md`). The legacy
/// REST client in `core/api/` is DEPRECATED and kept only as a reference,
/// all UI flows go through here.
///
/// Write rules of thumb (enforced by `firestore.rules`):
/// - Listings are created as `draft` via [createListingDraft]. Media
///   uploads next (Storage rules need the listing to exist), then one
///   final [publishListingMedia] update attaches photos, hashes,
///   video and location together. The server runs its safety checks
///   when that update lands and flips the listing to `live` or
///   `pending` for review. Clients never write `status` directly.
/// - Bids and orders are written ONLY by Cloud Functions callables
///   ([FunctionsService]), never `set()`/`add()` from the client.
/// - User docs are created once on sign-in; `role`/`verifiedSeller`/`kycStatus`
///   are server-managed.
/// - `listings/{id}/private/details` holds owner-only data (pickup address)
///  never on the public listing doc.
class FirestoreService {
  FirestoreService(this._db);

  final FirebaseFirestore _db;

  CollectionReference<Map<String, dynamic>> get _users =>
      _db.collection('users');
  CollectionReference<Map<String, dynamic>> get _listings =>
      _db.collection('listings');
  CollectionReference<Map<String, dynamic>> get _bids =>
      _db.collection('bids');
  CollectionReference<Map<String, dynamic>> get _orders =>
      _db.collection('orders');
  CollectionReference<Map<String, dynamic>> get _categories =>
      _db.collection('categories');
  CollectionReference<Map<String, dynamic>> get _kyc =>
      _db.collection('kycVerifications');
  CollectionReference<Map<String, dynamic>> get _ratings =>
      _db.collection('ratings');
  CollectionReference<Map<String, dynamic>> get _savedSearches =>
      _db.collection('savedSearches');
  CollectionReference<Map<String, dynamic>> get _supportTickets =>
      _db.collection('supportTickets');
  CollectionReference<Map<String, dynamic>> get _referrals =>
      _db.collection('referrals');
  CollectionReference<Map<String, dynamic>> get _referralPayouts =>
      _db.collection('referralPayouts');

  CollectionReference<Map<String, dynamic>> _notifications(String uid) =>
      _users.doc(uid).collection('notifications');

  // ── Users ──────────────────────────────────────────────────────────────

  Future<AppUser?> getUser(String uid) async {
    final doc = await _users.doc(uid).get();
    if (!doc.exists) return null;
    return AppUserFirestore.fromFirestore(doc.data()!, uid);
  }

  /// Creates the user doc on first sign-in (phone, name, role=buyer,
  /// kycStatus=unverified). Never overwrites an existing doc so server-managed
  /// fields (`role`, `verifiedSeller`, `kycStatus`) survive.
  ///
  /// Returns `true` when the doc was just created (first-ever sign-in) so
  /// the UI can route new users through profile setup.
  Future<bool> ensureUser(String uid, {required String phone}) async {
    final doc = await _users.doc(uid).get();
    if (doc.exists) return false;
    await _users.doc(uid).set({
      'phone': phone,
      'name': '',
      'email': '',
      'role': 'buyer',
      'kycStatus': 'unverified',
      'verifiedSeller': false,
      'createdAt': FieldValue.serverTimestamp(),
    });
    return true;
  }

  /// Updates the caller's own profile fields (name, email, avatarUrl).
  /// Server-managed fields stay untouched (enforced by `firestore.rules`).
  Future<void> updateProfile(
    String uid, {
    String? name,
    String? email,
    String? avatarUrl,
  }) {
    final data = <String, dynamic>{};
    if (name != null) data['name'] = name;
    if (email != null) data['email'] = email;
    if (avatarUrl != null) data['avatarUrl'] = avatarUrl;
    return _users.doc(uid).set(data, SetOptions(merge: true));
  }

  /// Owner-only private data under `users/{uid}/private/{docId}`
  /// (see `firestore.rules`): the payout UPI ID (`payout` doc) and saved
  /// pickup addresses (`address_<id>` docs with `kind: 'address'`).
  /// Never readable by other users, only the owner (and admins).
  CollectionReference<Map<String, dynamic>> _private(String uid) =>
      _users.doc(uid).collection('private');

  /// Streams the seller's saved payout UPI ID (null when not set).
  Stream<String?> watchPayoutUpi(String uid) {
    return _private(uid).doc('payout').snapshots().map(
          (doc) => doc.data()?['upiId'] as String?,
        );
  }

  /// One-time read of the seller's saved payout UPI ID.
  Future<String?> getPayoutUpi(String uid) async {
    final doc = await _private(uid).doc('payout').get();
    return doc.data()?['upiId'] as String?;
  }

  /// Saves the seller's payout UPI ID (owner-only).
  Future<void> savePayoutUpi(String uid, String upiId) {
    return _private(uid).doc('payout').set(
      {
        'upiId': upiId,
        'updatedAt': FieldValue.serverTimestamp(),
      },
      SetOptions(merge: true),
    );
  }

  /// Streams the seller's saved pickup addresses, newest first.
  Stream<List<SavedAddress>> watchSavedAddresses(String uid) {
    return _private(uid)
        .where('kind', isEqualTo: 'address')
        .snapshots()
        .map(
          (snap) => snap.docs
              .map((d) => SavedAddress.fromFirestore(d.id, d.data()))
              .toList()
            ..sort((a, b) => b.createdAt.compareTo(a.createdAt)),
        );
  }

  /// One-time read of the seller's saved pickup addresses.
  Future<List<SavedAddress>> getSavedAddresses(String uid) async {
    final snap =
        await _private(uid).where('kind', isEqualTo: 'address').get();
    return snap.docs
        .map((d) => SavedAddress.fromFirestore(d.id, d.data()))
        .toList();
  }

  /// Saves a pickup address for reuse (owner-only). Returns the doc id.
  Future<String> saveAddress(String uid, SavedAddress address) async {
    final doc = await _private(uid).add(address.toMap());
    return doc.id;
  }

  /// Deletes a saved pickup address (owner-only).
  Future<void> deleteSavedAddress(String uid, String addressId) {
    return _private(uid).doc(addressId).delete();
  }

  /// Push consent, stored under `settings` on the user doc and
  /// honored server-side by every push path:
  ///
  /// - `pushTransactional` ("Order and offer updates"): bids,
  ///   offers, orders, delivery and other activity pushes.
  ///   Defaults to true. The legacy `notifications` key written
  ///   by older builds is read as this choice when the new key
  ///   is absent, and is kept in sync on write so older builds
  ///   still show the right toggle state.
  /// - `pushMarketing` ("Offers and promotions"): campaign
  ///   pushes. One unified permission covers everything:
  ///   granting the system notification permission turns both
  ///   choices on together (see [applyUnifiedPushConsent]).
  ///   Users who granted permission before this toggle existed
  ///   have no stored choice; they count as on while they hold
  ///   a live token, matching what the permission they granted
  ///   covers. An explicit false here always wins and keeps
  ///   `sendCampaign` away.
  ///
  /// Turning either off never hides the in-app notifications
  /// inbox; only the tray push is skipped.
  Future<void> updatePushTransactionalSetting(String uid, bool enabled) {
    return _users.doc(uid).set({
      'settings': {'pushTransactional': enabled, 'notifications': enabled},
    }, SetOptions(merge: true),);
  }

  Stream<bool> watchPushTransactionalSetting(String uid) {
    return _users.doc(uid).snapshots().map((doc) {
      final settings = doc.data()?['settings'];
      if (settings is Map<String, dynamic>) {
        return (settings['pushTransactional'] as bool?) ??
            (settings['notifications'] as bool?) ??
            true;
      }
      return true;
    });
  }

  Future<void> updatePushMarketingSetting(String uid, bool enabled) {
    return _users.doc(uid).set({
      'settings': {'pushMarketing': enabled},
    }, SetOptions(merge: true),);
  }

  Stream<bool> watchPushMarketingSetting(String uid) {
    return _users.doc(uid).snapshots().map((doc) {
      final data = doc.data();
      final settings = data?['settings'];
      if (settings is Map<String, dynamic>) {
        final stored = settings['pushMarketing'] as bool?;
        if (stored != null) return stored;
      }
      // No explicit choice stored: on while the user holds a
      // live token (they granted the unified permission),
      // matching the server rule in pushConsentFor.
      final tokens = data?['fcmTokens'];
      return tokens is List && tokens.isNotEmpty;
    });
  }

  /// Records the unified permission grant: both notification
  /// choices turn on together. Only choices the user has
  /// never explicitly set are filled in, so a deliberate off
  /// in Settings is never overridden by a later token save.
  Future<void> applyUnifiedPushConsent(String uid) async {
    final snap = await _users.doc(uid).get();
    final settings = snap.data()?['settings'];
    final updates = <String, bool>{};
    bool? stored(String key) =>
        settings is Map<String, dynamic> ? settings[key] as bool? : null;
    if (stored('pushTransactional') == null) {
      updates['pushTransactional'] = true;
      updates['notifications'] = true;
    }
    if (stored('pushMarketing') == null) {
      updates['pushMarketing'] = true;
    }
    if (updates.isEmpty) return;
    await _users.doc(uid).set(
      {'settings': updates},
      SetOptions(merge: true),
    );
  }

  /// First-run spotlight tour: records that this account has finished
  /// or skipped it (`settings.tourSeen`), so it never shows again.
  Future<void> markTourSeen(String uid) {
    return _users.doc(uid).set({
      'settings': {'tourSeen': true},
    }, SetOptions(merge: true),);
  }

  /// True only for a brand-new account (created within the last 7
  /// days) that has not finished or skipped the first-run tour yet.
  /// Older accounts never see it.
  Future<bool> shouldShowTour(String uid) async {
    final doc = await _users.doc(uid).get();
    final data = doc.data();
    if (data == null) return false;
    final settings = data['settings'];
    if (settings is Map && settings['tourSeen'] == true) return false;
    final createdAt = data['createdAt'];
    if (createdAt is Timestamp) {
      return DateTime.now().difference(createdAt.toDate()).inDays < 7;
    }
    return false;
  }

  Stream<AppUser?> watchUser(String uid) {
    return _users.doc(uid).snapshots().map((doc) {
      if (!doc.exists) return null;
      return AppUserFirestore.fromFirestore(doc.data()!, uid);
    });
  }

  /// Stores/refreshes the device's FCM push token on the user doc so
  /// Cloud Functions can target this device with notifications.
  /// Tokens are kept in an array, one user can have several devices.
  Future<void> saveFcmToken(String uid, String token) async {
    await _users.doc(uid).set({
      'fcmTokens': FieldValue.arrayUnion([token]),
      'fcmTokenUpdatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true),);
  }

  // ── Notifications (in-app inbox) ───────────────────────────────────────

  /// User inbox at `users/{uid}/notifications`. Written server-side by Cloud
  /// Functions (bid/order/listing events); clients only flip `read`.
  Stream<List<AppNotification>> watchNotifications(String uid) {
    return _notifications(uid)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => AppNotification.fromFirestore(d.data(), d.id))
            .toList(),);
  }

  Future<void> markNotificationRead(String uid, String notificationId) {
    return _notifications(uid).doc(notificationId).update({'read': true});
  }

  Future<void> markAllNotificationsRead(String uid) async {
    final snap =
        await _notifications(uid).where('read', isEqualTo: false).get();
    if (snap.docs.isEmpty) return;
    final batch = _db.batch();
    for (final doc in snap.docs) {
      batch.update(doc.reference, {'read': true});
    }
    await batch.commit();
  }

  // ── Listings ───────────────────────────────────────────────────────────

  /// Public feed: only `live` listings, newest first.
  Stream<List<Listing>> watchLiveListings({
    String? currentUid,
    int limit = 50,
  }) {
    return watchLiveListingsPage(currentUid: currentUid, limit: limit)
        .map((page) => page.listings);
  }

  /// First feed page as a live stream, with the last document
  /// kept as the cursor for [fetchLiveListingsPage]. The home
  /// feed paginates with this pair: page one stays live, deeper
  /// pages load on scroll with `startAfterDocument`, so a
  /// low-end phone never decodes the whole catalog at once.
  Stream<ListingPage> watchLiveListingsPage({
    String? currentUid,
    int limit = 24,
  }) {
    return _listings
        .where('status', isEqualTo: 'live')
        .orderBy('createdAt', descending: true)
        .limit(limit)
        .snapshots()
        .map((snap) => ListingPage(
              listings: snap.docs
                  .map((d) => ListingFirestore.fromFirestore(
                        d.data(),
                        d.id,
                        currentUid: currentUid,
                      ),)
                  .toList(),
              lastDoc: snap.docs.isEmpty ? null : snap.docs.last,
            ),);
  }

  /// One more feed page after [startAfter], one-off read.
  Future<ListingPage> fetchLiveListingsPage({
    String? currentUid,
    required DocumentSnapshot<Map<String, dynamic>> startAfter,
    int limit = 24,
  }) async {
    final snap = await _listings
        .where('status', isEqualTo: 'live')
        .orderBy('createdAt', descending: true)
        .startAfterDocument(startAfter)
        .limit(limit)
        .get();
    return ListingPage(
      listings: snap.docs
          .map((d) => ListingFirestore.fromFirestore(
                d.data(),
                d.id,
                currentUid: currentUid,
              ),)
          .toList(),
      lastDoc: snap.docs.isEmpty ? null : snap.docs.last,
    );
  }

  Stream<Listing?> watchListing(String id, {String? currentUid}) {
    return _listings.doc(id).snapshots().map((doc) {
      if (!doc.exists) return null;
      return ListingFirestore.fromFirestore(
        doc.data()!,
        id,
        currentUid: currentUid,
      );
    });
  }

  Stream<List<Listing>> watchCategoryListings(String categoryId,
      {String? currentUid, int limit = 50,}) {
    return watchCategoryListingsPage(
      categoryId,
      currentUid: currentUid,
      limit: limit,
    ).map((page) => page.listings);
  }

  /// First category page as a live stream, cursor included.
  /// Same pagination pair as the home feed.
  Stream<ListingPage> watchCategoryListingsPage(
    String categoryId, {
    String? currentUid,
    int limit = 24,
  }) {
    return _listings
        .where('status', isEqualTo: 'live')
        .where('categoryId', isEqualTo: categoryId)
        .orderBy('createdAt', descending: true)
        .limit(limit)
        .snapshots()
        .map((snap) => ListingPage(
              listings: snap.docs
                  .map((d) => ListingFirestore.fromFirestore(
                        d.data(),
                        d.id,
                        currentUid: currentUid,
                      ),)
                  .toList(),
              lastDoc: snap.docs.isEmpty ? null : snap.docs.last,
            ),);
  }

  /// One more category page after [startAfter], one-off read.
  Future<ListingPage> fetchCategoryListingsPage(
    String categoryId, {
    String? currentUid,
    required DocumentSnapshot<Map<String, dynamic>> startAfter,
    int limit = 24,
  }) async {
    final snap = await _listings
        .where('status', isEqualTo: 'live')
        .where('categoryId', isEqualTo: categoryId)
        .orderBy('createdAt', descending: true)
        .startAfterDocument(startAfter)
        .limit(limit)
        .get();
    return ListingPage(
      listings: snap.docs
          .map((d) => ListingFirestore.fromFirestore(
                d.data(),
                d.id,
                currentUid: currentUid,
              ),)
          .toList(),
      lastDoc: snap.docs.isEmpty ? null : snap.docs.last,
    );
  }

  Stream<List<Listing>> watchSellerListings(String sellerId) {
    return _listings
        .where('sellerId', isEqualTo: sellerId)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => ListingFirestore.fromFirestore(d.data(), d.id))
            .toList(),);
  }

  /// Step 1 of the sell flow: creates a `draft` listing and returns
  /// its ID. The draft carries no media yet; [publishListingMedia]
  /// completes the publish once uploads finish.
  Future<String> createListingDraft({
    required String sellerId,
    required String title,
    required String description,
    required String categoryId,
    required double price,
    required String condition,
    bool negotiable = true,
    String city = '',
    Map<String, String> specs = const {},
  }) async {
    final ref = await _listings.add({
      'sellerId': sellerId,
      'title': title,
      'description': description,
      'categoryId': categoryId,
      'price': price,
      'city': city,
      'condition': condition,
      'negotiable': negotiable,
      if (specs.isNotEmpty) 'specs': specs,
      'photos': <String>[],
      'viewCount': 0,
      'likedBy': <String>[],
      'likesCount': 0,
      'status': 'draft',
      'createdAt': FieldValue.serverTimestamp(),
    });
    return ref.id;
  }

  /// Streams the `config/delivery` doc (Trega Express: enabled flag,
  /// expressCities, cutoffHour). Null when the doc doesn't exist, callers
  /// fall back to [ExpressDeliveryConfig.defaults].
  Stream<Map<String, dynamic>?> watchDeliveryConfig() {
    return _db
        .collection('config')
        .doc('delivery')
        .snapshots()
        .map((doc) => doc.data());
  }

  /// One-shot read of the `config/app` doc (force-update minimum builds,
  /// minAndroidBuild/minIosBuild). Null when the doc doesn't exist,
  /// callers fall back to the bundled defaults. One-shot on purpose: the
  /// splash gate needs a single bounded read, not a stream.
  Future<Map<String, dynamic>?> getAppConfig() async {
    final doc = await _db.collection('config').doc('app').get();
    return doc.data();
  }

  /// Streams the `config/app` doc for the feature-flags reader
  /// (`FeatureFlags` in `core/config/app_config.dart`), so a console
  /// flip reaches open apps. Null when the doc doesn't exist; the
  /// flags reader falls back to bundled defaults.
  Stream<Map<String, dynamic>?> watchAppConfig() {
    return _db
        .collection('config')
        .doc('app')
        .snapshots()
        .map((doc) => doc.data());
  }

  /// Console-owned `config/fees` doc (public read): marketplace pricing,
  /// seller/buyer fee percents, fixed delivery fee, GST. Null when the doc
  /// doesn't exist, callers fall back to [FeeConfig.defaults].
  Stream<Map<String, dynamic>?> watchFeeConfig() {
    return _db
        .collection('config')
        .doc('fees')
        .snapshots()
        .map((doc) => doc.data());
  }

  /// Step 2 of the sell flow: attaches uploaded photo URLs to the draft.
  /// Kept for compatibility; new publish code uses
  /// [publishListingMedia], which attaches everything in one update.
  Future<void> updateListingMedia(
      String listingId, List<String> photoUrls,) async {
    await _listings.doc(listingId).update({'photos': photoUrls});
  }

  /// Refreshes the editable fields of a draft on a publish retry,
  /// so edits made after a failed attempt are what actually
  /// publishes. Drafts only: the server checks run on the final
  /// [publishListingMedia] update, never on this one.
  Future<void> updateListingDraftFields({
    required String listingId,
    required String title,
    required String description,
    required String categoryId,
    required double price,
    required String condition,
    required bool negotiable,
    required String city,
    Map<String, String> specs = const {},
  }) async {
    await _listings.doc(listingId).update({
      'title': title,
      'description': description,
      'categoryId': categoryId,
      'price': price,
      'condition': condition,
      'negotiable': negotiable,
      'city': city,
      'specs': specs,
    });
  }

  /// Final step of the sell flow: one update that attaches every
  /// publish artifact together, photos, photo hashes, video, poster,
  /// masked serial and the rounded pickup point.
  ///
  /// A single update matters: the server runs its listing checks
  /// (duplicate photo and serial, new-seller limits, price sanity,
  /// missing video) the first time photos and video are both
  /// present on a draft. Splitting the fields across updates could
  /// run those checks against half-written data. The full serial
  /// and the precise coordinates never touch this doc; they live in
  /// `private/details` via [saveListingPrivateDetails].
  Future<void> publishListingMedia({
    required String listingId,
    required List<String> photoUrls,
    required List<String> photoHashes,
    String? videoUrl,
    String? videoPosterUrl,
    int? videoDurationSec,
    String? serialMasked,
    required String city,
    double? pickupLatApprox,
    double? pickupLngApprox,
    required bool locationVerified,
  }) async {
    await _listings.doc(listingId).update({
      'photos': photoUrls,
      'photoHashes': photoHashes,
      'videoUrl': videoUrl,
      'videoPosterUrl': videoPosterUrl,
      'videoDurationSec': videoDurationSec,
      'serialMasked': serialMasked,
      'city': city,
      'pickupLatApprox': pickupLatApprox,
      'pickupLngApprox': pickupLngApprox,
      'locationVerified': locationVerified,
    });
  }

  /// How many of the seller's listings currently count against the
  /// new-seller cap: live plus pending. Single-field query on
  /// `sellerId` with the status filter in code, so no composite
  /// index is needed. The server enforces the same cap; this count
  /// lets the sell flow explain the limit before publish.
  Future<int> countSellerActiveListings(String sellerId) async {
    final snap =
        await _listings.where('sellerId', isEqualTo: sellerId).limit(100).get();
    var count = 0;
    for (final doc in snap.docs) {
      final status = doc.data()['status'] as String?;
      if (status == 'live' || status == 'pending') count++;
    }
    return count;
  }

  /// Owner-only listing data (pickup address, full serial, precise
  /// pickup point). Stored under `listings/{id}/private/details`,
  /// readable only by the seller and admins (see
  /// `firestore.rules`), never by the public.
  ///
  /// The address is a structured map: `line1`, `line2` (optional
  /// landmark), `city`, `state`, `pincode`. The full
  /// [serialNumber] and the precise [pickupLat]/[pickupLng] live
  /// only here; the public listing carries the masked serial and
  /// coordinates rounded to 2 decimal places. [pickupPointVersion]
  /// starts at 1 and the pickup-edit callable bumps it, so booked
  /// orders can tell which point they snapshotted.
  Future<void> saveListingPrivateDetails(
    String listingId, {
    required Map<String, String> pickupAddress,
    String? serialNumber,
    double? pickupLat,
    double? pickupLng,
    double? pickupAccuracyM,
    DateTime? pickupCapturedAt,
    String locationSource = 'manual',
  }) {
    return _listings
        .doc(listingId)
        .collection('private')
        .doc('details')
        .set({
      'pickupAddress': pickupAddress,
      if (serialNumber != null) 'serialNumber': serialNumber,
      if (pickupLat != null) 'pickupLat': pickupLat,
      if (pickupLng != null) 'pickupLng': pickupLng,
      if (pickupAccuracyM != null) 'pickupAccuracyM': pickupAccuracyM,
      if (pickupCapturedAt != null)
        'pickupCapturedAt': Timestamp.fromDate(pickupCapturedAt),
      'pickupPointVersion': 1,
      'locationSource': locationSource,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true),);
  }

  /// Streams the owner-only details for a listing (seller/admin view).
  Stream<Map<String, dynamic>?> watchListingPrivateDetails(String listingId) {
    return _listings
        .doc(listingId)
        .collection('private')
        .doc('details')
        .snapshots()
        .map((doc) => doc.exists ? doc.data() : null);
  }

  Future<void> deleteListing(String listingId) async {
    await _listings.doc(listingId).delete();
  }

  Future<void> toggleLike(String listingId, String uid, bool liked) async {
    await _listings.doc(listingId).update({
      'likedBy':
          liked ? FieldValue.arrayRemove([uid]) : FieldValue.arrayUnion([uid]),
      'likesCount': FieldValue.increment(liked ? -1 : 1),
    });
  }

  /// Listings the user liked. Single-field `arrayContains` query (no
  /// composite index needed); `status == live` is filtered client-side so
  /// sellers' sold/withdrawn items disappear gracefully.
  Stream<List<Listing>> watchWishlist(String uid) {
    return _listings
        .where('likedBy', arrayContains: uid)
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => ListingFirestore.fromFirestore(
                  d.data(),
                  d.id,
                  currentUid: uid,
                ),)
            .where((l) => l.status == ListingStatus.live)
            .toList(),);
  }

  // ── Bids (read-only; writes go through FunctionsService) ───────────────

  Stream<List<Bid>> watchMyBids(String uid) {
    return _bids
        .where('buyerId', isEqualTo: uid)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => BidFirestore.fromFirestore(d.data(), d.id))
            .toList(),);
  }

  Stream<List<Bid>> watchOffersReceived(String uid) {
    return _bids
        .where('sellerId', isEqualTo: uid)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => BidFirestore.fromFirestore(d.data(), d.id))
            .toList(),);
  }

  Stream<List<Bid>> watchListingBids(String listingId) {
    return _bids
        .where('listingId', isEqualTo: listingId)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => BidFirestore.fromFirestore(d.data(), d.id))
            .toList(),);
  }

  /// The caller's own offers on one listing (any status, newest first).
  ///
  /// Composite index: bids (buyerId ASC, listingId ASC). Used by the
  /// listing detail screen to decide between "Make an Offer",
  /// "Offer sent, awaiting seller" and the winner's "Buy Now".
  Stream<List<Bid>> watchMyBidsForListing(String uid, String listingId) {
    return _bids
        .where('buyerId', isEqualTo: uid)
        .where('listingId', isEqualTo: listingId)
        .limit(20)
        .snapshots()
        .map((snap) {
          final bids = snap.docs
              .map((d) => BidFirestore.fromFirestore(d.data(), d.id))
              .toList();
          bids.sort((a, b) => b.createdAt.compareTo(a.createdAt));
          return bids;
        });
  }

  /// Single offer stream (checkout screen, offer management).
  /// Readable by the buyer, the seller and admins (see firestore.rules).
  Stream<Bid?> watchBid(String bidId) {
    return _bids.doc(bidId).snapshots().map(
          (d) => d.data() == null
              ? null
              : BidFirestore.fromFirestore(d.data()!, d.id),
        );
  }

  // ── Orders (read-only; written by createCashfreeOrder) ────────────────

  Stream<List<Order>> watchMyOrders(String uid) {
    return _orders
        .where('buyerId', isEqualTo: uid)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => OrderFirestore.fromFirestore(d.data(), d.id))
            .toList(),);
  }

  Stream<List<Order>> watchSellerOrders(String uid) {
    return _orders
        .where('sellerId', isEqualTo: uid)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => OrderFirestore.fromFirestore(d.data(), d.id))
            .toList(),);
  }

  Stream<Order?> watchOrder(String orderId) {
    return _orders.doc(orderId).snapshots().map((doc) {
      if (!doc.exists) return null;
      return OrderFirestore.fromFirestore(doc.data()!, orderId);
    });
  }

  // ── Categories ─────────────────────────────────────────────────────────

  /// Marketplace categories. Falls back to the bundled defaults when the
  /// Firestore `categories` collection is empty (e.g. before the admin
  /// panel seeds it) so the sell flow's category picker always works.
  /// IDs match the canonical seed in FIRESTORE_MODEL.md.
  static List<Category> get defaultCategories => [
        Category(
            id: 'gaming',
            name: 'Gaming',
            slug: 'gaming',
            icon: Category.iconKeyToIconData('gaming'),),
        Category(
            id: 'mobiles',
            name: 'Mobiles',
            slug: 'mobiles',
            icon: Category.iconKeyToIconData('mobile'),),
        Category(
            id: 'laptops',
            name: 'Laptops',
            slug: 'laptops',
            icon: Category.iconKeyToIconData('laptop'),),
        Category(
            id: 'cameras',
            name: 'Cameras',
            slug: 'cameras',
            icon: Category.iconKeyToIconData('camera'),),
        Category(
            id: 'music',
            name: 'Music',
            slug: 'music',
            icon: Category.iconKeyToIconData('music'),),
        Category(
            id: 'fashion',
            name: 'Fashion',
            slug: 'fashion',
            icon: Category.iconKeyToIconData('fashion'),),
        Category(
            id: 'furniture',
            name: 'Furniture',
            slug: 'furniture',
            icon: Category.iconKeyToIconData('furniture'),),
        Category(
            id: 'appliances',
            name: 'Home Appliances',
            slug: 'appliances',
            icon: Category.iconKeyToIconData('appliances'),),
        Category(
            id: 'cycles',
            name: 'Cycles',
            slug: 'cycles',
            icon: Category.iconKeyToIconData('cycles'),),
        Category(
            id: 'watches',
            name: 'Watches',
            slug: 'watches',
            icon: Category.iconKeyToIconData('watch'),),
        Category(
            id: 'collectibles',
            name: 'Collectibles',
            slug: 'collectibles',
            icon: Category.iconKeyToIconData('collectible'),),
        Category(
            id: 'books',
            name: 'Books',
            slug: 'books',
            icon: Category.iconKeyToIconData('books'),),
        Category(
            id: 'others',
            name: 'Others',
            slug: 'others',
            icon: Category.iconKeyToIconData('others'),),
      ];

  Stream<List<Category>> watchCategories() {
    return _categories
        .where('active', isEqualTo: true)
        .orderBy('sortOrder')
        .snapshots()
        .map((snap) {
          final list = snap.docs
              .map((d) => Category.fromFirestore(d.data(), d.id))
              .toList();
          return list.isEmpty ? defaultCategories : list;
        });
  }

  Future<Category?> getCategory(String id) async {
    final doc = await _categories.doc(id).get();
    if (doc.exists) return Category.fromFirestore(doc.data()!, id);
    for (final c in defaultCategories) {
      if (c.id == id) return c;
    }
    return null;
  }

  // ── KYC ────────────────────────────────────────────────────────────────

  Stream<KycVerification> watchKyc(String uid) {
    return _kyc.doc(uid).snapshots().map((doc) {
      if (!doc.exists || doc.data() == null) {
        return KycVerification(uid: uid);
      }
      return KycVerification.fromFirestore(doc.data()!, uid);
    });
  }

  // ── Ratings and saved searches (read-only; callables write) ───────────

  /// Visible ratings received by [uid], newest first.
  ///
  /// Two equality filters (`rateeUid`, `hidden == false`): Firestore
  /// serves multiple equality filters by merging single-field
  /// indexes, so no composite index is needed, and the hidden
  /// filter keeps the query provable against the ratings read rule
  /// (hidden ratings are readable only by the rater and admins).
  /// Sorting happens in code.
  Stream<List<UserRating>> watchUserRatings(String uid) {
    return _ratings
        .where('rateeUid', isEqualTo: uid)
        .where('hidden', isEqualTo: false)
        .snapshots()
        .map((snap) {
      final items = snap.docs
          .map((d) => UserRating.fromFirestore(d.data(), d.id))
          .toList();
      items.sort((a, b) {
        final at = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bt = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        return bt.compareTo(at);
      });
      return items;
    });
  }

  /// The caller's saved searches, newest first. Single-field `uid`
  /// query with in-code sort; creates and deletes go through the
  /// `saveSearch` / `deleteSavedSearch` callables.
  Stream<List<SavedSearch>> watchSavedSearches(String uid) {
    return _savedSearches.where('uid', isEqualTo: uid).snapshots().map((snap) {
      final items = snap.docs
          .map((d) => SavedSearch.fromFirestore(d.data(), d.id))
          .toList();
      items.sort((a, b) {
        final at = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        final bt = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
        return bt.compareTo(at);
      });
      return items;
    });
  }

  // ── Reports (reactive moderation) ──────────────────────────────────────

  /// Reports a listing for team review.
  ///
  /// The doc ID `{listingId}_{reporterId}` guarantees one report per user
  /// per listing without needing a query. Clients can only create; reads
  /// are admin-only (see firestore.rules).
  // ── Support tickets ────────────────────────────────────────────────

  /// The caller's support tickets, newest activity first.
  /// Single-field query on `uid` plus an in-code sort, so no
  /// composite index is needed at this scale. Writes go through
  /// callables only; these streams are read-only.
  Stream<List<SupportTicket>> watchMySupportTickets(String uid) {
    return _supportTickets.where('uid', isEqualTo: uid).snapshots().map(
      (snap) {
        final tickets = snap.docs
            .map((d) => SupportTicket.fromFirestore(d.data(), d.id))
            .toList();
        tickets.sort((a, b) {
          final at = a.activityAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bt = b.activityAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bt.compareTo(at);
        });
        return tickets;
      },
    );
  }

  /// One ticket doc, live. Null when the ticket is gone or not
  /// readable (rules allow the owner and admins only).
  Stream<SupportTicket?> watchSupportTicket(String ticketId) {
    return _supportTickets.doc(ticketId).snapshots().map((doc) {
      if (!doc.exists) return null;
      return SupportTicket.fromFirestore(doc.data()!, ticketId);
    });
  }

  /// Messages of one ticket, oldest first.
  Stream<List<SupportMessage>> watchSupportMessages(String ticketId) {
    return _supportTickets
        .doc(ticketId)
        .collection('messages')
        .orderBy('createdAt')
        .snapshots()
        .map((snap) => snap.docs
            .map((d) => SupportMessage.fromFirestore(d.data(), d.id))
            .toList(),);
  }

  // ── Referrals ──────────────────────────────────────────────────────

  /// Invites where the caller is the referrer, newest first.
  /// Single-field query plus in-code sort. The invitee's identity
  /// is never exposed here; only status and timing.
  Stream<List<ReferralInvite>> watchMyReferralInvites(String uid) {
    return _referrals.where('referrerUid', isEqualTo: uid).snapshots().map(
      (snap) {
        final invites = snap.docs
            .map((d) => ReferralInvite.fromFirestore(d.data(), d.id))
            .toList();
        invites.sort((a, b) {
          final at = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bt = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bt.compareTo(at);
        });
        return invites;
      },
    );
  }

  /// Rewards owed to the caller, newest first.
  Stream<List<ReferralPayout>> watchMyReferralPayouts(String uid) {
    return _referralPayouts.where('uid', isEqualTo: uid).snapshots().map(
      (snap) {
        final payouts = snap.docs
            .map((d) => ReferralPayout.fromFirestore(d.data(), d.id))
            .toList();
        payouts.sort((a, b) {
          final at = a.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bt = b.createdAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bt.compareTo(at);
        });
        return payouts;
      },
    );
  }

  Future<void> reportListing({
    required String listingId,
    required String reporterId,
    required String reason,
  }) {
    return _db.collection('reports').doc('${listingId}_$reporterId').set({
      'listingId': listingId,
      'targetType': 'listing',
      'targetId': listingId,
      'reporterId': reporterId,
      'reason': reason,
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  /// Reports a user profile for team review. The doc ID
  /// `user_{targetUid}_{reporterId}` guarantees one report per
  /// user per target without needing a query.
  Future<void> reportUser({
    required String targetUid,
    required String reporterId,
    required String reason,
  }) {
    return _db
        .collection('reports')
        .doc('user_${targetUid}_$reporterId')
        .set({
      'targetType': 'user',
      'targetId': targetUid,
      'reporterId': reporterId,
      'reason': reason,
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  /// Reports one rating for team review. The doc ID
  /// `rating_{ratingId}_{reporterId}` guarantees one report per
  /// user per rating. Admins hide reported ratings that break
  /// the community standards.
  Future<void> reportRating({
    required String ratingId,
    required String reporterId,
    required String reason,
  }) {
    return _db
        .collection('reports')
        .doc('rating_${ratingId}_$reporterId')
        .set({
      'targetType': 'rating',
      'targetId': ratingId,
      'reporterId': reporterId,
      'reason': reason,
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  // ── Blocks (Guideline 1.2) ─────────────────────────────────────────────

  /// The caller's block list, newest block first. Owner-only read
  /// (see firestore.rules); writes go through the `blockUser` /
  /// `unblockUser` callables so open offers between the pair are
  /// rejected server-side in the same transaction.
  Stream<List<BlockedUser>> watchBlockedUsers(String uid) {
    return _users.doc(uid).collection('blocked').snapshots().map(
      (snap) {
        final items = snap.docs
            .map((d) => BlockedUser.fromFirestore(d.data(), d.id))
            .toList();
        items.sort((a, b) {
          final at = a.blockedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          final bt = b.blockedAt ?? DateTime.fromMillisecondsSinceEpoch(0);
          return bt.compareTo(at);
        });
        return items;
      },
    );
  }

  /// The caller's blocked uids as a set, for feed filtering.
  Stream<Set<String>> watchBlockedUids(String uid) {
    return watchBlockedUsers(uid)
        .map((items) => items.map((b) => b.uid).toSet());
  }
}

/// One page of listings plus the cursor for the next page.
///
/// [lastDoc] is null when the page is empty. Paginators treat a
/// page shorter than the requested limit as the end of the feed.
class ListingPage {
  final List<Listing> listings;
  final DocumentSnapshot<Map<String, dynamic>>? lastDoc;

  const ListingPage({required this.listings, required this.lastDoc});
}
