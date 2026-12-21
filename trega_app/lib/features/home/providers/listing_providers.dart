import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/firestore_service.dart';
import '../../../core/models/category.dart';
import '../../../core/models/listing.dart';
import '../../../core/models/product.dart';
import '../../../core/models/user.dart';

/// Feed ordering. Recommended is the default: listings sort by
/// the server-computed `rankScore`, highest first, with newest
/// first among equals. Newest is plain chronological order.
///
/// Sorting is client-side over the loaded pages. The feed query
/// stays newest-first in Firestore (that is what the pagination
/// cursor walks), and the sort reorders what is on the phone.
/// Listings without a score yet (published before ranking
/// shipped) count as 0, so a fresh unscored listing never jumps
/// ahead of a scored one on the Recommended tab, and Newest
/// always shows it first.
enum FeedSort { recommended, newest }

extension FeedSortLabel on FeedSort {
  String get label => this == FeedSort.recommended ? 'Recommended' : 'Newest';
}

/// Sorts [listings] for display. Returns a new list; the input
/// (usually a provider snapshot) is never mutated.
List<Listing> sortListings(List<Listing> listings, FeedSort sort) {
  final sorted = [...listings];
  switch (sort) {
    case FeedSort.newest:
      sorted.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    case FeedSort.recommended:
      sorted.sort((a, b) {
        final byScore = (b.rankScore ?? 0).compareTo(a.rankScore ?? 0);
        if (byScore != 0) return byScore;
        return b.createdAt.compareTo(a.createdAt);
      });
  }
  return sorted;
}

/// Home feed sort choice. Search and Category keep their own
/// local choice, same pattern as [feedFilterProvider].
final feedSortProvider = StateProvider<FeedSort>(
  (ref) => FeedSort.recommended,
);

/// Page size for feed pagination. 24 cards is about twelve
/// scroll screens of grid; deeper pages load on scroll.
const int feedPageSize = 24;

/// The caller's blocked user ids (Guideline 1.2). Empty when
/// signed out. Feeds hide listings whose seller is in this set;
/// the server refuses offers between a blocked pair either way.
final blockedUidsProvider = StreamProvider<Set<String>>((ref) {
  final uid = ref.watch(currentUidProvider);
  if (uid == null) return Stream.value(const <String>{});
  return ref.watch(firestoreServiceProvider).watchBlockedUids(uid);
});

/// Removes listings from blocked sellers. The caller's own
/// listings always stay (a user cannot block themselves, the
/// guard just keeps the rule obvious).
List<Listing> hideBlockedSellers(
  List<Listing> listings,
  Set<String> blockedUids,
  String? currentUid,
) {
  if (blockedUids.isEmpty) return listings;
  return listings
      .where((l) =>
          l.seller.id == currentUid || !blockedUids.contains(l.seller.id),)
      .toList();
}

/// Paginated feed state: the listings loaded so far plus the
/// load-more bookkeeping the UI renders (spinner, retry, end
/// note). Filters and sorts apply over [listings] in memory;
/// loading more widens the set they see.
class FeedPageState {
  final List<Listing> listings;
  final bool hasMore;
  final bool loadingMore;

  /// Last load-more failure, rendered with a retry. Null when
  /// the last attempt succeeded or none ran yet.
  final Object? loadMoreError;

  const FeedPageState({
    required this.listings,
    this.hasMore = true,
    this.loadingMore = false,
    this.loadMoreError,
  });

  FeedPageState copyWith({
    List<Listing>? listings,
    bool? hasMore,
    bool? loadingMore,
    Object? loadMoreError,
    bool clearLoadMoreError = false,
  }) {
    return FeedPageState(
      listings: listings ?? this.listings,
      hasMore: hasMore ?? this.hasMore,
      loadingMore: loadingMore ?? this.loadingMore,
      loadMoreError:
          clearLoadMoreError ? null : (loadMoreError ?? this.loadMoreError),
    );
  }
}

/// Live marketplace feed with stale-while-revalidate local cache
/// and cursor pagination.
///
/// Page one is a live stream (limit [feedPageSize]); it shows
/// the last-known listings instantly, even on a cold start, then
/// refreshes from Firestore in the background. Deeper pages are
/// one-off `startAfterDocument` reads appended on scroll, so a
/// low-end phone decodes 24 cards at a time instead of the
/// whole catalog. Every fresh first page is persisted to disk,
/// so going back to the feed (or reopening the app) never
/// flashes an empty state again.
final liveListingsProvider =
    AsyncNotifierProvider<LiveListingsNotifier, FeedPageState>(
  LiveListingsNotifier.new,
);

class LiveListingsNotifier extends AsyncNotifier<FeedPageState> {
  static const _cacheKey = 'trega_cache_live_listings_v1';
  StreamSubscription<ListingPage>? _sub;

  /// Blocked seller ids for this viewer. Updated by a listener
  /// (not a watch) so blocking someone republishes the feed
  /// without tearing down pagination or the live subscription.
  Set<String> _blockedUids = const <String>{};

  /// Listings from the live first page, replaced on every
  /// snapshot. Deeper pages live in [_extraPages] and survive
  /// first-page refreshes, deduplicated by id.
  List<Listing> _firstPage = const [];
  List<Listing> _extraPages = const [];
  DocumentSnapshot<Map<String, dynamic>>? _lastDoc;
  bool _hasMore = true;
  bool _loadingMore = false;
  Object? _loadMoreError;

  @override
  Future<FeedPageState> build() async {
    // Never auto-dispose: the feed stays warm for the app's lifetime.
    ref.keepAlive();

    // Fresh pagination on every (re)build, e.g. after a uid
    // change: deeper pages from a previous session must not
    // leak into the new one.
    _firstPage = const [];
    _extraPages = const [];
    _lastDoc = null;
    _hasMore = true;
    _loadingMore = false;
    _loadMoreError = null;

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

    _blockedUids =
        ref.read(blockedUidsProvider).valueOrNull ?? const <String>{};
    ref.listen<AsyncValue<Set<String>>>(blockedUidsProvider, (_, next) {
      final value = next.valueOrNull;
      if (value == null) return;
      _blockedUids = value;
      _publish();
    });

    final service = ref.watch(firestoreServiceProvider);
    final uid = ref.watch(currentUidProvider);
    final stream =
        service.watchLiveListingsPage(currentUid: uid, limit: feedPageSize);
    _sub?.cancel();
    _sub = stream.listen(
      (page) {
        _firstPage = page.listings;
        if (_extraPages.isEmpty) {
          _lastDoc = page.lastDoc;
          _hasMore = page.listings.length >= feedPageSize;
        }
        _publish();
        unawaited(_persist(page.listings));
      },
      onError: (Object e, StackTrace st) {
        // Offline with a warm cache: keep showing it; without
        // one, surface the error so the UI can render its
        // error state.
        if (seed.isEmpty && _firstPage.isEmpty) {
          state = AsyncError(e, st);
        }
      },
    );
    ref.onDispose(() => _sub?.cancel());

    if (seed.isNotEmpty) {
      _firstPage = seed;
      return _snapshot();
    }
    // No cache yet: hold the loading state until the first live
    // snapshot (Firestore serves its own disk cache first, so
    // this stays fast).
    final first = await stream.first;
    _firstPage = first.listings;
    _lastDoc = first.lastDoc;
    _hasMore = first.listings.length >= feedPageSize;
    unawaited(_persist(first.listings));
    return _snapshot();
  }

  FeedPageState _snapshot() {
    final seen = <String>{};
    final merged = <Listing>[];
    for (final listing in [..._firstPage, ..._extraPages]) {
      if (seen.add(listing.id)) merged.add(listing);
    }
    return FeedPageState(
      listings: hideBlockedSellers(
        merged,
        _blockedUids,
        ref.read(currentUidProvider),
      ),
      hasMore: _hasMore,
      loadingMore: _loadingMore,
      loadMoreError: _loadMoreError,
    );
  }

  String? _lastSignature;

  /// Cheap identity of what the feed renders. The first page is
  /// a live stream: any write to a listed doc (a view count, a
  /// like) ticks a snapshot, and publishing every tick rebuilds
  /// the whole home screen mid-scroll. Publishing only when
  /// the rendered signature changes keeps scroll frames for
  /// scrolling.
  String _signatureOf(List<Listing> listings) {
    final b = StringBuffer();
    for (final l in listings) {
      b
        ..write(l.id)
        ..write('|')
        ..write(l.price)
        ..write('|')
        ..write(l.previousPrice)
        ..write('|')
        ..write(l.status)
        ..write('|')
        ..write(l.isLiked)
        ..write('|')
        ..write(l.viewsCount)
        ..write(';');
    }
    return b.toString();
  }

  void _publish() {
    if (state.hasValue || state.isLoading) {
      final snap = _snapshot();
      final signature =
          '${_signatureOf(snap.listings)}#${snap.hasMore}#${snap.loadingMore}#${snap.loadMoreError != null}';
      if (signature == _lastSignature) return;
      _lastSignature = signature;
      state = AsyncData(snap);
    }
  }

  /// Loads the next page after the current cursor. Safe to call
  /// repeatedly: it no-ops while a load is running, at the end
  /// of the feed, or before page one lands. Failures land in
  /// [FeedPageState.loadMoreError] for the UI to render with a
  /// retry; the loaded listings stay on screen.
  Future<void> loadMore() async {
    if (_loadingMore || !_hasMore || _lastDoc == null) return;
    _loadingMore = true;
    _loadMoreError = null;
    _publish();
    try {
      final service = ref.read(firestoreServiceProvider);
      final uid = ref.read(currentUidProvider);
      final page = await service.fetchLiveListingsPage(
        currentUid: uid,
        // The cursor is the last document of the deepest page
        // loaded so far.
        startAfter: _lastDoc!,
        limit: feedPageSize,
      );
      _extraPages = [..._extraPages, ...page.listings];
      _lastDoc = page.lastDoc ?? _lastDoc;
      _hasMore = page.listings.length >= feedPageSize;
      _loadingMore = false;
      _publish();
    } catch (e) {
      _loadingMore = false;
      _loadMoreError = e;
      _publish();
    }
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
        'rankScore': l.rankScore,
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
      rankScore: (j['rankScore'] as num?)?.toDouble(),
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

/// Listings in one category, paginated like the home feed:
/// live first page plus `startAfterDocument` pages on scroll.
final categoryListingsProvider =
    AsyncNotifierProvider.family<CategoryListingsNotifier, FeedPageState,
        String>(
  CategoryListingsNotifier.new,
);

class CategoryListingsNotifier
    extends FamilyAsyncNotifier<FeedPageState, String> {
  StreamSubscription<ListingPage>? _sub;
  List<Listing> _firstPage = const [];
  List<Listing> _extraPages = const [];
  DocumentSnapshot<Map<String, dynamic>>? _lastDoc;
  bool _hasMore = true;
  bool _loadingMore = false;
  Object? _loadMoreError;
  Set<String> _blockedUids = const <String>{};

  @override
  Future<FeedPageState> build(String categoryId) async {
    _firstPage = const [];
    _extraPages = const [];
    _lastDoc = null;
    _hasMore = true;
    _loadingMore = false;
    _loadMoreError = null;
    _blockedUids =
        ref.read(blockedUidsProvider).valueOrNull ?? const <String>{};
    ref.listen<AsyncValue<Set<String>>>(blockedUidsProvider, (_, next) {
      final value = next.valueOrNull;
      if (value == null) return;
      _blockedUids = value;
      _publish();
    });
    final service = ref.watch(firestoreServiceProvider);
    final uid = ref.watch(currentUidProvider);
    final stream = service.watchCategoryListingsPage(
      categoryId,
      currentUid: uid,
      limit: feedPageSize,
    );
    _sub?.cancel();
    _sub = stream.listen(
      (page) {
        _firstPage = page.listings;
        if (_extraPages.isEmpty) {
          _lastDoc = page.lastDoc;
          _hasMore = page.listings.length >= feedPageSize;
        }
        _publish();
      },
      onError: (Object e, StackTrace st) {
        if (_firstPage.isEmpty) state = AsyncError(e, st);
      },
    );
    ref.onDispose(() => _sub?.cancel());
    final first = await stream.first;
    _firstPage = first.listings;
    _lastDoc = first.lastDoc;
    _hasMore = first.listings.length >= feedPageSize;
    return _snapshot();
  }

  FeedPageState _snapshot() {
    final seen = <String>{};
    final merged = <Listing>[];
    for (final listing in [..._firstPage, ..._extraPages]) {
      if (seen.add(listing.id)) merged.add(listing);
    }
    return FeedPageState(
      listings: hideBlockedSellers(
        merged,
        _blockedUids,
        ref.read(currentUidProvider),
      ),
      hasMore: _hasMore,
      loadingMore: _loadingMore,
      loadMoreError: _loadMoreError,
    );
  }

  void _publish() {
    if (state.hasValue || state.isLoading) {
      state = AsyncData(_snapshot());
    }
  }

  /// Loads the next category page. Same contract as the home
  /// feed: no-op while loading or at the end, failures render
  /// through [FeedPageState.loadMoreError].
  Future<void> loadMore() async {
    if (_loadingMore || !_hasMore || _lastDoc == null) return;
    _loadingMore = true;
    _loadMoreError = null;
    _publish();
    try {
      final service = ref.read(firestoreServiceProvider);
      final uid = ref.read(currentUidProvider);
      final page = await service.fetchCategoryListingsPage(
        arg,
        currentUid: uid,
        startAfter: _lastDoc!,
        limit: feedPageSize,
      );
      _extraPages = [..._extraPages, ...page.listings];
      _lastDoc = page.lastDoc ?? _lastDoc;
      _hasMore = page.listings.length >= feedPageSize;
      _loadingMore = false;
      _publish();
    } catch (e) {
      _loadingMore = false;
      _loadMoreError = e;
      _publish();
    }
  }
}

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

/// Home grid contents: loaded pages, filtered, then sorted.
///
/// A derived provider, so the filter and sort run only when the
/// feed, the filter, or the sort actually changes, never on
/// every rebuild of the home screen. Null while the feed is
/// still loading or in error; the screen reads those states
/// from [liveListingsProvider] directly.
final homeFeedListingsProvider = Provider<List<Listing>?>((ref) {
  final feed = ref.watch(liveListingsProvider).valueOrNull;
  if (feed == null) return null;
  final filter = ref.watch(feedFilterProvider);
  final sort = ref.watch(feedSortProvider);
  return sortListings(applyFeedFilter(feed.listings, filter), sort);
});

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
  final blockedUids =
      ref.watch(blockedUidsProvider).valueOrNull ?? const <String>{};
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
  // Blocked sellers drop out of the row, same as the feed.
  return hideBlockedSellers(listings, blockedUids, uid);
});
