import 'firestore_convert.dart';
import 'product.dart';
import 'user.dart';

/// Lifecycle of a listing, matching the Cloud Functions data model.
///
/// Clients create listings as [draft]; the `onListingCreate` trigger flips
/// them to [live] immediately (reactive moderation, the team flags
/// suspicious listings after the fact). [pending] is kept only for legacy
/// docs; [rejected] is now the flag/takedown state. [archived] is a sold
/// listing 48h after payment: it leaves the public view and only the
/// seller, the buyer and admins can still read it. Clients never write
/// status directly.
enum ListingStatus {
  draft,
  pending,
  live,
  sold,
  archived,
  rejected,
}

extension ListingStatusLabel on ListingStatus {
  String get label {
    switch (this) {
      case ListingStatus.draft:
        return 'Draft';
      case ListingStatus.pending:
        return 'In review';
      case ListingStatus.live:
        return 'Live';
      case ListingStatus.sold:
        return 'Sold';
      case ListingStatus.archived:
        return 'Archived';
      case ListingStatus.rejected:
        return 'Rejected';
    }
  }

  static ListingStatus fromJson(String value) {
    return ListingStatus.values.firstWhere(
      (s) => s.name == value,
      orElse: () => ListingStatus.draft,
    );
  }

  /// Firestore wire value is the lowercase enum name (identical here).
  static ListingStatus fromWire(String value) => fromJson(value);
}

/// A product listed for sale by a seller, with pricing and sale settings.
class Listing {
  final String id;
  final Product product;
  final AppUser seller;
  final double price;
  final bool negotiable;
  final bool biddingEnabled;
  final ListingStatus status;
  /// Set when the seller accepts a buyer's offer, the listing is reserved
  /// for that buyer until they pay (then it flips to `sold`).
  final String? acceptedBidId;
  /// Denormalized from the seller's pickup address at publish time.
  /// Drives Trega Express eligibility (badge on cards, banner on detail).
  /// Empty for listings published before this field existed.
  final String city;

  /// Price before the seller's last price edit, for price-drop
  /// display. Null until the price is edited once. Server-written by
  /// the `editListingPrice` callable.
  final double? previousPrice;

  /// When the price last changed. Server-written on price edits.
  final DateTime? priceUpdatedAt;

  /// One 64-bit dHash per photo as 16-char hex, computed on the
  /// seller's phone at publish. The server compares these across
  /// sellers to catch reused photos. Empty on older listings.
  final List<String> photoHashes;

  /// Server-written review flags (`duplicate_photo`,
  /// `duplicate_serial`, `new_seller_high_value`,
  /// `price_below_market`, `missing_video`, `location_unverified`).
  /// Empty when the listing passed every check.
  final List<String> reviewFlags;

  /// Masked serial or IMEI for display, last 4 characters only
  /// ("....1234"). The full value lives in `private/details` and is
  /// never on the public listing doc. Null for categories that do
  /// not capture a serial.
  final String? serialMasked;

  /// Pickup coordinates rounded to 2 decimal places (about a 1 km
  /// grid), safe to show publicly. Used for buyer distance buckets
  /// and Express range checks. Null when the seller used manual
  /// address entry. The precise point stays in `private/details`.
  final double? pickupLatApprox;
  final double? pickupLngApprox;

  /// True when the pickup point came from a GPS fix, false for
  /// manual address entry.
  final bool locationVerified;

  /// Server-computed relevance score for the Recommended sort.
  /// The server blends recency, seller rating, listing
  /// completeness, price sanity and view velocity into one
  /// number at publish and on price edits. Null on listings
  /// published before ranking shipped; the sort treats null as
  /// 0 and falls back to newest first among equals.
  final double? rankScore;
  /// Packed parcel size for courier shipping, captured in the sell
  /// flow (prefilled from category defaults, editable by the seller).
  /// Null for listings published before parcel capture shipped; the
  /// shipment backend falls back to category defaults then.
  final double? weightKg;
  final double? lengthCm;
  final double? breadthCm;
  final double? heightCm;
  final DateTime createdAt;
  final int viewsCount;
  final int likesCount;
  final bool isLiked;

  const Listing({
    required this.id,
    required this.product,
    required this.seller,
    required this.price,
    this.negotiable = true,
    this.biddingEnabled = false,
    this.status = ListingStatus.live,
    this.acceptedBidId,
    this.city = '',
    this.previousPrice,
    this.priceUpdatedAt,
    this.photoHashes = const [],
    this.reviewFlags = const [],
    this.serialMasked,
    this.pickupLatApprox,
    this.pickupLngApprox,
    this.locationVerified = false,
    this.rankScore,
    this.weightKg,
    this.lengthCm,
    this.breadthCm,
    this.heightCm,
    required this.createdAt,
    this.viewsCount = 0,
    this.likesCount = 0,
    this.isLiked = false,
  });

  factory Listing.fromJson(Map<String, dynamic> json) {
    return Listing(
      id: json['id'] as String,
      product: Product.fromJson(json['product'] as Map<String, dynamic>),
      seller: AppUser.fromJson(json['seller'] as Map<String, dynamic>),
      price: (json['price'] as num).toDouble(),
      negotiable: json['negotiable'] as bool? ?? true,
      biddingEnabled: json['bidding_enabled'] as bool? ?? false,
      status: ListingStatusLabel.fromJson(json['status'] as String? ?? ''),
      city: json['city'] as String? ?? '',
      previousPrice: (json['previous_price'] as num?)?.toDouble(),
      priceUpdatedAt: json['price_updated_at'] == null
          ? null
          : DateTime.tryParse(json['price_updated_at'] as String),
      photoHashes: (json['photo_hashes'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList(),
      reviewFlags: (json['review_flags'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList(),
      serialMasked: json['serial_masked'] as String?,
      pickupLatApprox: (json['pickup_lat_approx'] as num?)?.toDouble(),
      pickupLngApprox: (json['pickup_lng_approx'] as num?)?.toDouble(),
      locationVerified: json['location_verified'] as bool? ?? false,
      rankScore: (json['rank_score'] as num?)?.toDouble(),
      createdAt: DateTime.parse(json['created_at'] as String),
      viewsCount: json['views_count'] as int? ?? 0,
      likesCount: json['likes_count'] as int? ?? 0,
      isLiked: json['is_liked'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'product': product.toJson(),
      'seller': seller.toJson(),
      'price': price,
      'negotiable': negotiable,
      'bidding_enabled': biddingEnabled,
      'status': status.name,
      'city': city,
      'previous_price': previousPrice,
      'price_updated_at': priceUpdatedAt?.toIso8601String(),
      'photo_hashes': photoHashes,
      'review_flags': reviewFlags,
      'serial_masked': serialMasked,
      'pickup_lat_approx': pickupLatApprox,
      'pickup_lng_approx': pickupLngApprox,
      'location_verified': locationVerified,
      'rank_score': rankScore,
      'created_at': createdAt.toIso8601String(),
      'views_count': viewsCount,
      'likes_count': likesCount,
      'is_liked': isLiked,
    };
  }

  Listing copyWith(
      {bool? isLiked,
      int? likesCount,
      ListingStatus? status,
      String? acceptedBidId,
      String? city,
      double? previousPrice,
      DateTime? priceUpdatedAt,
      List<String>? photoHashes,
      List<String>? reviewFlags,
      String? serialMasked,
      double? pickupLatApprox,
      double? pickupLngApprox,
      bool? locationVerified,
      double? rankScore,
      double? weightKg,
      double? lengthCm,
      double? breadthCm,
      double? heightCm,}) {
    return Listing(
      id: id,
      product: product,
      seller: seller,
      price: price,
      negotiable: negotiable,
      biddingEnabled: biddingEnabled,
      status: status ?? this.status,
      acceptedBidId: acceptedBidId ?? this.acceptedBidId,
      city: city ?? this.city,
      previousPrice: previousPrice ?? this.previousPrice,
      priceUpdatedAt: priceUpdatedAt ?? this.priceUpdatedAt,
      photoHashes: photoHashes ?? this.photoHashes,
      reviewFlags: reviewFlags ?? this.reviewFlags,
      serialMasked: serialMasked ?? this.serialMasked,
      pickupLatApprox: pickupLatApprox ?? this.pickupLatApprox,
      pickupLngApprox: pickupLngApprox ?? this.pickupLngApprox,
      locationVerified: locationVerified ?? this.locationVerified,
      rankScore: rankScore ?? this.rankScore,
      weightKg: weightKg ?? this.weightKg,
      lengthCm: lengthCm ?? this.lengthCm,
      breadthCm: breadthCm ?? this.breadthCm,
      heightCm: heightCm ?? this.heightCm,
      createdAt: createdAt,
      viewsCount: viewsCount,
      likesCount: likesCount ?? this.likesCount,
      isLiked: isLiked ?? this.isLiked,
    );
  }
}

/// Firestore serialization for `listings/{listingId}` documents.
///
/// Field names match the canonical Cloud Functions data model
/// (`~/workspace/trega/trega_functions/FIRESTORE_MODEL.md`):
/// `sellerId`, `title`, `description`, `categoryId`, `price`,
/// `condition` (`brand_new`…), `photos[]`, `videoUrl?`, `status`
/// (`draft`→`live` immediately on publish; `pending` legacy;
/// `sold` on payment, `archived` 48h later; `rejected`), `viewCount`, `createdAt`,
/// `weightKg?`, `lengthCm?`, `breadthCm?`, `heightCm?` (packed parcel size).
///
/// Additive (client-managed) fields not in the canonical doc:
/// `likedBy[]` / `likesCount` (wishlist). `negotiable`/`biddingEnabled` are
/// v1 client defaults (true) and are NOT persisted.
///
/// [fromFirestore] rebuilds the nested [Product]/[AppUser] the UI expects.
extension ListingFirestore on Listing {
  static Listing fromFirestore(
    Map<String, dynamic> data,
    String docId, {
    String? currentUid,
  }) {
    final likedBy = firestoreStringList(data['likedBy']);
    return Listing(
      id: docId,
      product: Product(
        id: docId,
        title: data['title'] as String? ?? '',
        description: data['description'] as String? ?? '',
        categoryId: data['categoryId'] as String? ?? '',
        condition:
            ConditionLabel.fromWire(data['condition'] as String? ?? ''),
        imageUrls: firestoreStringList(data['photos']),
        videoUrl: data['videoUrl'] as String?,
        videoPosterUrl: data['videoPosterUrl'] as String?,
        videoDurationSec: (data['videoDurationSec'] as num?)?.toInt(),
        specs: (data['specs'] as Map<String, dynamic>? ?? const {})
            .map((k, v) => MapEntry(k, v.toString())),
      ),
      seller: AppUser(
        id: data['sellerId'] as String? ?? '',
        name: '',
        phone: '',
      ),
      price: (data['price'] as num? ?? 0).toDouble(),
      negotiable: true,
      biddingEnabled: true,
      status: ListingStatusLabel.fromWire(data['status'] as String? ?? ''),
      acceptedBidId: data['acceptedBidId'] as String?,
      city: data['city'] as String? ?? '',
      previousPrice: (data['previousPrice'] as num?)?.toDouble(),
      priceUpdatedAt: data['priceUpdatedAt'] == null
          ? null
          : firestoreDate(data['priceUpdatedAt']),
      photoHashes: firestoreStringList(data['photoHashes']),
      reviewFlags: firestoreStringList(data['reviewFlags']),
      serialMasked: data['serialMasked'] as String?,
      pickupLatApprox: (data['pickupLatApprox'] as num?)?.toDouble(),
      pickupLngApprox: (data['pickupLngApprox'] as num?)?.toDouble(),
      locationVerified: data['locationVerified'] as bool? ?? false,
      rankScore: (data['rankScore'] as num?)?.toDouble(),
      weightKg: (data['weightKg'] as num?)?.toDouble(),
      lengthCm: (data['lengthCm'] as num?)?.toDouble(),
      breadthCm: (data['breadthCm'] as num?)?.toDouble(),
      heightCm: (data['heightCm'] as num?)?.toDouble(),
      createdAt: firestoreDate(data['createdAt']),
      viewsCount: data['viewCount'] as int? ?? 0,
      likesCount: data['likesCount'] as int? ?? 0,
      isLiked: currentUid != null && likedBy.contains(currentUid),
    );
  }

  /// Writes a new listing document. Callers must set `status: 'draft'`,
  /// the `onListingCreate` trigger moves it to `pending` for review.
  /// Use [FirestoreService.createListingDraft] instead of calling this
  /// directly so server timestamps and the draft status are enforced.
  Map<String, dynamic> toFirestore() {
    return {
      'sellerId': seller.id,
      'title': product.title,
      'description': product.description,
      'categoryId': product.categoryId,
      'price': price,
      'condition': product.condition.wireValue,
      'photos': product.imageUrls,
      'videoUrl': product.videoUrl,
      if (product.videoPosterUrl != null)
        'videoPosterUrl': product.videoPosterUrl,
      if (product.videoDurationSec != null)
        'videoDurationSec': product.videoDurationSec,
      if (photoHashes.isNotEmpty) 'photoHashes': photoHashes,
      if (serialMasked != null) 'serialMasked': serialMasked,
      if (pickupLatApprox != null) 'pickupLatApprox': pickupLatApprox,
      if (pickupLngApprox != null) 'pickupLngApprox': pickupLngApprox,
      'locationVerified': locationVerified,
      if (product.specs.isNotEmpty) 'specs': product.specs,
      if (weightKg != null) 'weightKg': weightKg,
      if (lengthCm != null) 'lengthCm': lengthCm,
      if (breadthCm != null) 'breadthCm': breadthCm,
      if (heightCm != null) 'heightCm': heightCm,
      'viewCount': 0,
      'likedBy': <String>[],
      'likesCount': 0,
    };
  }
}
