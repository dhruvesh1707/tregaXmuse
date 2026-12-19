import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/models/category.dart';
import '../../../core/models/listing.dart';
import '../../../core/models/product.dart';
import '../../../core/models/user.dart';

/// Live marketplace feed with stale-while-revalidate local cache.
///
/// Shows the last-known listings instantly, even on a cold start, then
/// refreshes from Firestore in the background. Every fresh snapshot is
/// persisted to disk, so going back to the feed (or reopening the app)
/// never flashes an empty state again.
final liveListingsProvider =
    AsyncNotifierProvider<LiveListingsNotifier, List<Listing>>(
  LiveListingsNotifier.new,
);

class LiveListingsNotifier extends AsyncNotifier<List<Listing>> {
  static const _cacheKey = 'trega_cache_live_listings_v1';
  StreamSubscription<List<Listing>>? _sub;

  @override
  Future<List<Listing>> build() async {
    // Never auto-dispose: the feed stays warm for the app's lifetime.
    ref.keepAlive();

    final prefs = await SharedPreferences.getInstance();
    var seed = const <Listing>[];
    final raw = prefs.getString(_cacheKey);
    if (raw != null) {
      try {
        seed = (jsonDecode(raw) as List)
            .whereType<Map<String, dynamic>>()
            .map(_listingFromCacheJson)
            .toList();
      } catch (_) {
        // Corrupt cache, start empty and let the stream refill it.
      }
    }

    final service = ref.watch(firestoreServiceProvider);
    final uid = ref.watch(currentUidProvider);
    final stream = service.watchLiveListings(currentUid: uid);
    _sub?.cancel();
    _sub = stream.listen(
      (listings) {
        state = AsyncData(listings);
        unawaited(_persist(listings));
      },
      onError: (Object e, StackTrace st) {
        // Offline with a warm cache → keep showing it; without one,
        // surface the error so the UI can render its error state.
        if (seed.isEmpty) state = AsyncError(e, st);
      },
    );
    ref.onDispose(() => _sub?.cancel());

    if (seed.isNotEmpty) return seed;
    // No cache yet: hold the loading state until the first live snapshot
    // (Firestore serves its own disk cache first, so this stays fast).
    final first = await stream.first;
    unawaited(_persist(first));
    return first;
  }

  Future<void> _persist(List<Listing> listings) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        _cacheKey,
        jsonEncode(listings.map(_listingToCacheJson).toList()),
      );
    } catch (_) {
      // Cache writes must never break the feed.
    }
  }

  Map<String, dynamic> _listingToCacheJson(Listing l) => {
        'id': l.id,
        'title': l.product.title,
        'description': l.product.description,
        'categoryId': l.product.categoryId,
        'condition': l.product.condition.wireValue,
        'photos': l.product.imageUrls,
        'videoUrl': l.product.videoUrl,
        'videoPosterUrl': l.product.videoPosterUrl,
        'videoDurationSec': l.product.videoDurationSec,
        'sellerId': l.seller.id,
        'price': l.price,
        'previousPrice': l.previousPrice,
        'serialMasked': l.serialMasked,
        'pickupLatApprox': l.pickupLatApprox,
        'pickupLngApprox': l.pickupLngApprox,
        'locationVerified': l.locationVerified,
        'negotiable': l.negotiable,
        'status': l.status.name,
        'createdAt': l.createdAt.toIso8601String(),
        'viewCount': l.viewsCount,
        'likesCount': l.likesCount,
        'isLiked': l.isLiked,
        'city': l.city,
      };

  Listing _listingFromCacheJson(Map<String, dynamic> j) {
    final id = j['id'] as String;
    return Listing(
      id: id,
      product: Product(
        id: id,
        title: j['title'] as String? ?? '',
        description: j['description'] as String? ?? '',
        categoryId: j['categoryId'] as String? ?? '',
        condition:
            ConditionLabel.fromWire(j['condition'] as String? ?? ''),
        imageUrls:
            (j['photos'] as List?)?.whereType<String>().toList() ??
                const [],
        videoUrl: j['videoUrl'] as String?,
        videoPosterUrl: j['videoPosterUrl'] as String?,
        videoDurationSec: (j['videoDurationSec'] as num?)?.toInt(),
      ),
      seller: AppUser(
        id: j['sellerId'] as String? ?? '',
        name: '',
        phone: '',
      ),
      price: (j['price'] as num? ?? 0).toDouble(),
      previousPrice: (j['previousPrice'] as num?)?.toDouble(),
      serialMasked: j['serialMasked'] as String?,
      pickupLatApprox: (j['pickupLatApprox'] as num?)?.toDouble(),
      pickupLngApprox: (j['pickupLngApprox'] as num?)?.toDouble(),
      locationVerified: j['locationVerified'] as bool? ?? false,
      negotiable: j['negotiable'] as bool? ?? true,
      status: ListingStatusLabel.fromWire(j['status'] as String? ?? ''),
      createdAt:
          DateTime.tryParse(j['createdAt'] as String? ?? '') ??
              DateTime.now(),
      viewsCount: j['viewCount'] as int? ?? 0,
      likesCount: j['likesCount'] as int? ?? 0,
      isLiked: j['isLiked'] as bool? ?? false,
      city: j['city'] as String? ?? '',
    );
  }
}

/// Marketplace categories from Firestore (`categories` collection).
final categoriesProvider = StreamProvider<List<Category>>((ref) {
  return ref.watch(firestoreServiceProvider).watchCategories();
});

/// Single listing detail stream.
final listingDetailProvider =
    StreamProvider.family<Listing?, String>((ref, listingId) {
  final uid = ref.watch(currentUidProvider);
  return ref
      .watch(firestoreServiceProvider)
      .watchListing(listingId, currentUid: uid);
});

/// Listings in one category.
final categoryListingsProvider =
    StreamProvider.family<List<Listing>, String>((ref, categoryId) {
  final uid = ref.watch(currentUidProvider);
  return ref
      .watch(firestoreServiceProvider)
      .watchCategoryListings(categoryId, currentUid: uid);
});

/// Unread in-app notification count for the app-bar bell badge.
///
/// Reads the live inbox (`users/{uid}/notifications`) so the badge always
/// matches reality, 0 (or signed out) means no badge at all.
final unreadNotificationsProvider = StreamProvider<int>((ref) {
  final user = ref.watch(authStateProvider).valueOrNull;
  if (user == null) return Stream.value(0);
  return ref
      .watch(firestoreServiceProvider)
      .watchNotifications(user.uid)
      .map((items) => items.where((n) => !n.read).length);
});

// ------------------------------------------------------------ feed filters

/// Client-side feed filters: price range, condition, city, category.
///
/// Firestore cannot compose these cheaply at this catalog size (the
/// feed is capped at 50 live listings), so filtering happens in
/// memory over the fetched feed. Every screen that shows a listing
/// grid applies the same [applyFeedFilter], so "Under 10k, Like New,
/// Pune" means the same thing on Home, Search and Category.
class FeedFilter {
  final double? minPrice;
  final double? maxPrice;
  final Condition? condition;

  /// Display city as stored on listings; compared case-insensitively.
  final String? city;
  final String? categoryId;

  const FeedFilter({
    this.minPrice,
    this.maxPrice,
    this.condition,
    this.city,
    this.categoryId,
  });

  static const _unset = Object();

  FeedFilter copyWith({
    Object? minPrice = _unset,
    Object? maxPrice = _unset,
    Object? condition = _unset,
    Object? city = _unset,
    Object? categoryId = _unset,
  }) {
    return FeedFilter(
      minPrice:
          identical(minPrice, _unset) ? this.minPrice : minPrice as double?,
      maxPrice:
          identical(maxPrice, _unset) ? this.maxPrice : maxPrice as double?,
      condition: identical(condition, _unset)
          ? this.condition
          : condition as Condition?,
      city: identical(city, _unset) ? this.city : city as String?,
      categoryId: identical(categoryId, _unset)
          ? this.categoryId
          : categoryId as String?,
    );
  }

  bool get isActive =>
      minPrice != null ||
      maxPrice != null ||
      condition != null ||
      (city != null && city!.trim().isNotEmpty) ||
      (categoryId != null && categoryId!.isNotEmpty);

  bool matches(Listing l) {
    if (minPrice != null && l.price < minPrice!) return false;
    if (maxPrice != null && l.price > maxPrice!) return false;
    if (condition != null && l.product.condition != condition) {
      return false;
    }
    if (city != null && city!.trim().isNotEmpty) {
      if (l.city.trim().toLowerCase() != city!.trim().toLowerCase()) {
        return false;
      }
    }
    if (categoryId != null && categoryId!.isNotEmpty) {
      if (l.product.categoryId != categoryId) return false;
    }
    return true;
  }
}

/// Applies [filter] to an already-fetched listing list.
List<Listing> applyFeedFilter(List<Listing> listings, FeedFilter filter) {
  if (!filter.isActive) return listings;
  return listings.where(filter.matches).toList();
}

/// Home feed filter state. Search and Category keep their own local
/// state so a filter set while searching does not silently follow
/// the user back to the home feed.
final feedFilterProvider = StateProvider<FeedFilter>(
  (ref) => const FeedFilter(),
);

/// Distinct cities present in a listing list, sorted, for the city
/// filter chips. Derived from real feed data, never a hardcoded
/// list that could offer cities with nothing in them.
List<String> feedCities(List<Listing> listings) {
  final seen = <String, String>{};
  for (final l in listings) {
    final city = l.city.trim();
    if (city.isEmpty) continue;
    seen[city.toLowerCase()] = city;
  }
  final cities = seen.values.toList()..sort();
  return cities;
}

// ------------------------------------------------------- recently viewed

/// Recently viewed listing ids, newest first, capped at 20.
///
/// Stored on-device only (shared_preferences): viewing history is
/// the buyer's own business and never leaves the phone. The detail
/// screen records on open; Home reads and resolves the ids.
class RecentlyViewedStore {
  static const _key = 'trega_recently_viewed_v1';
  static const _max = 20;

  static Future<List<String>> readIds() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getStringList(_key) ?? const [];
    } catch (_) {
      return const [];
    }
  }

  static Future<void> record(String listingId) async {
    if (listingId.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final ids = (prefs.getStringList(_key) ?? const <String>[])
          .where((id) => id != listingId)
          .toList();
      ids.insert(0, listingId);
      await prefs.setStringList(_key, ids.take(_max).toList());
    } catch (_) {
      // Viewing history must never break the detail page.
    }
  }

  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key);
    } catch (_) {
      // Nothing to surface: the row simply stays as it was.
    }
  }
}

/// Recently viewed listings, resolved by id against Firestore.
///
/// Each id is fetched directly (bounded at 20 reads) and only live
/// listings are kept, in viewed order, so a sold or removed item
/// drops out of the row instead of opening a dead page. A single
/// failed read skips that id; the row is a convenience, the feed
/// below it carries the real error states.
final recentlyViewedProvider = FutureProvider<List<Listing>>((ref) async {
  final ids = await RecentlyViewedStore.readIds();
  if (ids.isEmpty) return const [];
  final db = ref.watch(firestoreProvider);
  final uid = ref.watch(currentUidProvider);
  final docs = await Future.wait(
    ids.map((id) async {
      try {
        return await db.collection('listings').doc(id).get();
      } catch (_) {
        return null;
      }
    }),
  );
  final listings = <Listing>[];
  for (var i = 0; i < ids.length; i++) {
    final doc = docs[i];
    final data = doc?.data();
    if (doc == null || !doc.exists || data == null) continue;
    final listing = ListingFirestore.fromFirestore(
      data,
      ids[i],
      currentUid: uid,
    );
    if (listing.status == ListingStatus.live) listings.add(listing);
  }
  return listings;
});
