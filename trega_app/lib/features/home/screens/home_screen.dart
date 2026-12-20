import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:easy_refresh/easy_refresh.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/models/category.dart';
import '../../../core/models/listing.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/widgets/app_tour.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/floating_tab_bar.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/product_card.dart';
import '../../../core/widgets/section_header.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../bids/screens/bids_offers_screen.dart';
import '../../listing_detail/screens/listing_detail_screen.dart';
import '../../notifications/screens/notifications_screen.dart';
import '../../profile/screens/profile_screen.dart';
import '../../search/screens/category_screen.dart';
import '../../search/screens/search_screen.dart';
import '../../sell/screens/sell_flow_screen.dart';
import '../providers/listing_providers.dart';
import '../widgets/listing_filter_bar.dart';
import '../widgets/promo_banner_carousel.dart';
import '../widgets/recently_viewed_row.dart';

/// The home header's single gradient: solid espresso at the top edge,
/// seamless with the toolbar, flowing to espressoLight at the bottom
/// of the categories block. The toolbar, the refresh reveal area, and
/// the categories block all share it, so the header reads as one
/// surface with one light, never two stacked gradients.
const _homeHeaderGradient = LinearGradient(
  begin: Alignment.topCenter,
  end: Alignment.bottomCenter,
  colors: [AppColors.espresso, AppColors.espressoLight],
);

/// How far the promo cards overlap the header: exactly half
/// the promo card height, which grows with the text scale
/// (see promoCarouselHeight). The header container extends
/// down by this amount below the category rail, and the
/// carousel is Positioned over the seam inside the same
/// Stack sliver, so each card sits half on the espresso
/// header and half on the cream body at every text size.
/// The header stays one surface, the same gradient
/// container, only taller.
double _promoCardOverlap(BuildContext context) =>
    (promoCarouselHeight(context) - 12) / 2;

/// Main marketplace feed: search entry, "Explore by Passion" categories,
/// and the live listing feed.
///
/// Two-tone page: a deep espresso header zone holds the wordmark, the
/// search and notifications actions, and the category photo tiles; the
/// promo carousel straddles the header's bottom edge, half on the
/// espresso zone and half on the warm cream body below, and the
/// listing feed follows on cream. Surfaces are flat and solid, no
/// frosted glass.
///
/// Data comes from Firestore (`listings` where `status == live`,
/// `categories` where `active == true`). Errors surface an inline error
/// state, no demo data is ever shown.
class HomeScreen extends ConsumerWidget {
  static const String routeName = '/home';

  const HomeScreen({super.key});

  /// The first-run tour gate runs at most once per app session; the
  /// account-level decision lives in Firestore (see shouldShowTour).
  static bool _tourGateChecked = false;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final listingsAsync = ref.watch(liveListingsProvider);
    final categoriesAsync = ref.watch(categoriesProvider);
    final unread = ref.watch(unreadNotificationsProvider).valueOrNull ?? 0;
    final feedFilter = ref.watch(feedFilterProvider);
    final feedSort = ref.watch(feedSortProvider);
    // Filtered and sorted in a derived provider, so the sort
    // runs only when the feed, filter, or sort changes.
    final feedListings = ref.watch(homeFeedListingsProvider);
    final recentlyViewed =
        ref.watch(recentlyViewedProvider).valueOrNull ?? const <Listing>[];

    // First-run spotlight tour: brand-new accounts only, shown once.
    final uid = ref.watch(currentUidProvider);
    if (uid != null && !_tourGateChecked) {
      _tourGateChecked = true;
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final service = ref.read(firestoreServiceProvider);
        var show = false;
        try {
          show = await service.shouldShowTour(uid);
        } catch (_) {
          show = false; // Offline or read failed: no tour, no crash.
        }
        if (!show) return;
        // Give the feed a moment to land so the tour can point at a
        // real listing and open it for the offer-button step.
        var listings = const <Listing>[];
        for (var i = 0; i < 10; i++) {
          listings =
              ref.read(liveListingsProvider).valueOrNull?.listings ??
                  const [];
          if (listings.isNotEmpty) break;
          await Future<void>.delayed(const Duration(milliseconds: 250));
        }
        if (!context.mounted) return;
        final first = listings.isEmpty ? null : listings.first;
        AppTour.start(
          context: context,
          hasListings: first != null,
          openFirstListing: () {
            if (first == null) return;
            Navigator.of(context).pushNamed(
              ListingDetailScreen.routeName,
              arguments: ListingDetailArgs(
                listingId: first.id,
                initial: first,
              ),
            );
          },
          onDone: () => service.markTourSeen(uid),
        );
      });
    }

    return TregaScaffold(
      body: Stack(
        children: [
          EasyRefresh.builder(
            // Seamless refresh: the reveal area paints the same
            // espresso gradient as the header zone, so pulling down
            // stretches the main block instead of tearing it open
            // with a white gap. Text and icon stay cream on espresso.
            // Builder form on purpose: the refresh physics is scoped
            // to the feed's CustomScrollView only. The plain
            // EasyRefresh form applies its physics to every
            // descendant scroll view, so swiping the horizontal
            // category rail or promo carousel drove the header
            // sideways onto the left edge. With the builder, nested
            // scroll views keep platform physics and refresh only
            // ever comes from the top.
            header: const ClassicHeader(
              boxDecoration: BoxDecoration(
                gradient: _homeHeaderGradient,
              ),
              textStyle: TextStyle(color: Colors.white, fontSize: 12),
              messageStyle: TextStyle(
                  color: AppColors.onEspressoSecondary, fontSize: 12),
              iconTheme: IconThemeData(color: AppColors.accent),
              processedText: 'All caught up',
            ),
            onRefresh: () async {
              // The feed notifier serves its disk cache first, so this
              // completes fast and the stream refills in the background.
              ref.invalidate(recentlyViewedProvider);
              await Future.wait([
                ref.refresh(liveListingsProvider.future),
                ref.refresh(categoriesProvider.future),
              ]);
            },
            childBuilder: (context, physics) =>
                NotificationListener<ScrollNotification>(
              // Pagination: near the bottom, pull the next
              // cursor page. The notifier no-ops while a page
              // is loading or the feed is exhausted.
              onNotification: (notification) {
                final metrics = notification.metrics;
                if (metrics.axis == Axis.vertical &&
                    metrics.pixels >= metrics.maxScrollExtent - 600) {
                  ref.read(liveListingsProvider.notifier).loadMore();
                }
                return false;
              },
              child: CustomScrollView(
              physics: physics,
              slivers: [
                SliverAppBar(
                  // Pinned: the espresso header (logo, search,
                  // notifications) stays visible while the feed scrolls
                  // underneath it. The toolbar is solid espresso and the
                  // categories block below continues the same gradient
                  // from espresso, so the whole header is one surface.
                  pinned: true,
                  floating: true,
                  backgroundColor: AppColors.espresso,
                  foregroundColor: Colors.white,
                  surfaceTintColor: Colors.transparent,
                  iconTheme: const IconThemeData(color: Colors.white),
                  title: Image.asset(
                    'assets/logo/trega_logo_light.png',
                    height: 28,
                    semanticLabel: 'Trega',
                  ),
                  actions: [
                    IconButton(
                      key: TourKeys.search,
                      icon: const Icon(PhosphorIconsRegular.magnifyingGlass),
                      tooltip: 'Search',
                      onPressed: () => Navigator.of(context)
                          .pushNamed(SearchScreen.routeName),
                    ),
                    IconButton(
                      tooltip: unread > 0
                          ? 'Notifications, $unread unread'
                          : 'Notifications',
                      icon: unread > 0
                          ? Badge(
                              label: Text(unread > 99 ? '99+' : '$unread'),
                              child: const Icon(PhosphorIconsRegular.bell),
                            )
                          : const Icon(PhosphorIconsRegular.bell),
                      onPressed: () => Navigator.of(context)
                          .pushNamed(NotificationsScreen.routeName),
                    ),
                  ],
                ),
                // Header + promo cards in ONE sliver. The sizing Column
                // holds the espresso header (extended down by the
                // overlap) plus room for the card's lower half, and the
                // carousel is Positioned over the seam, so each card
                // sits half on the header and half on the cream body.
                // The carousel stays fully inside the Stack's layout
                // box, so it paints and hit-tests in full. (The earlier
                // Transform.translate overlap did not render on device
                // at all on ab387abd6f, so it is not used here.)
                SliverToBoxAdapter(
                  child: Stack(
                    children: [
                      SizedBox(
                        width: double.infinity,
                        child: Column(
                          children: [
                            Container(
                              decoration: const BoxDecoration(
                                gradient: _homeHeaderGradient,
                                borderRadius: BorderRadius.vertical(
                                  bottom: Radius.circular(24),
                                ),
                              ),
                              child: Stack(
                                children: [
                                  const Positioned.fill(
                                    child: _HeaderGlow(
                                      borderRadius: BorderRadius.vertical(
                                        bottom: Radius.circular(24),
                                      ),
                                    ),
                                  ),
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Padding(
                                        padding:
                                            const EdgeInsets.fromLTRB(
                                                20, 4, 20, 12),
                                        child: Text(
                                          'Explore by Passion',
                                          style: Theme.of(context)
                                              .textTheme
                                              .titleLarge
                                              ?.copyWith(
                                                  color: Colors.white),
                                        ),
                                      ),
                                      KeyedSubtree(
                                        key: TourKeys.categories,
                                        child: _CategoryRail(
                                            categoriesAsync:
                                                categoriesAsync),
                                      ),
                                      const SizedBox(height: 20),
                                      // The header extends down by the
                                      // card overlap, so the promo
                                      // cards can sit half on it. Same
                                      // gradient container, same glow,
                                      // one surface, only taller.
                                      SizedBox(
                                          height:
                                              _promoCardOverlap(context)),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            // Room for the card's lower half, the
                            // carousel's 12px shadow room, and the 4px
                            // gap below it.
                            SizedBox(
                                height: _promoCardOverlap(context) + 16),
                          ],
                        ),
                      ),
                      Positioned(
                        left: 0,
                        right: 0,
                        bottom: 4,
                        child: PromoBannerCarousel(),
                      ),
                    ],
                  ),
                ),
                // Offline context: the global pill says the device is
                // offline; this banner says the feed below is the
                // saved copy, so cached prices are never passed off
                // as live. Self-hides while online.
                const SliverToBoxAdapter(child: OfflineSavedBanner()),
                if (recentlyViewed.isNotEmpty)
                  SliverToBoxAdapter(
                    child: RecentlyViewedRow(
                      listings: recentlyViewed,
                      onClear: () async {
                        await RecentlyViewedStore.clear();
                        ref.invalidate(recentlyViewedProvider);
                      },
                    ),
                  ),
                SliverToBoxAdapter(
                  child: SectionHeader(
                    title: feedFilter.isActive
                        ? 'Filtered listings'
                        : (feedSort == FeedSort.recommended
                            ? 'Recommended for you'
                            : 'Fresh listings'),
                    actionLabel: 'See all',
                    onAction: () => Navigator.of(context)
                        .pushNamed(SearchScreen.routeName),
                  ),
                ),
                // Filters run client-side over the fetched feed (the
                // feed is capped at 50 live listings); city chips
                // come from the listings actually on screen.
                SliverToBoxAdapter(
                  child: ListingFilterBar(
                    filter: feedFilter,
                    cities: feedCities(
                      listingsAsync.valueOrNull?.listings ??
                          const <Listing>[],
                    ),
                    sort: feedSort,
                    onSortChanged: (sort) =>
                        ref.read(feedSortProvider.notifier).state = sort,
                    onChanged: (f) =>
                        ref.read(feedFilterProvider.notifier).state = f,
                  ),
                ),
                listingsAsync.when(
                  data: (feed) {
                    final filtered = feedListings ?? const <Listing>[];
                    if (feed.listings.isEmpty) {
                      return const SliverToBoxAdapter(
                        child: EmptyState(
                          icon: PhosphorIconsRegular.package,
                          title: 'No listings yet',
                          subtitle:
                              'Be the first to list your gear on Trega.',
                        ),
                      );
                    }
                    if (filtered.isEmpty) {
                      return SliverToBoxAdapter(
                        child: EmptyState(
                          icon: PhosphorIconsRegular.magnifyingGlass,
                          title: 'No listings match these filters',
                          subtitle:
                              'Try a wider price range, or clear the filters to see everything.',
                          actionLabel: 'Clear filters',
                          onAction: () => ref
                              .read(feedFilterProvider.notifier)
                              .state = const FeedFilter(),
                        ),
                      );
                    }
                    return SliverMainAxisGroup(
                      slivers: [
                        _ListingGrid(
                          listings: filtered,
                          firstCardKey: TourKeys.firstCard,
                        ),
                        SliverToBoxAdapter(
                          child: _FeedFooter(
                            feed: feed,
                            onLoadMore: () => ref
                                .read(liveListingsProvider.notifier)
                                .loadMore(),
                          ),
                        ),
                      ],
                    );
                  },
                  loading: () => SliverPadding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    sliver: SliverGrid(
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: 2,
                        mainAxisSpacing: 12,
                        crossAxisSpacing: 12,
                        childAspectRatio: _cardAspectRatio(context),
                      ),
                      delegate: SliverChildBuilderDelegate(
                        (context, i) => const ProductCardSkeleton(),
                        childCount: 6,
                      ),
                    ),
                  ),
                  error: (e, __) => SliverToBoxAdapter(
                    child: errorStateFor(
                      e,
                      title: 'Couldn\'t load listings',
                      onRetry: () => ref.invalidate(liveListingsProvider),
                    ),
                  ),
                ),
                const SliverToBoxAdapter(child: SizedBox(height: 120)),
              ],
              ),
            ),
          ),
          Positioned(
            left: 20,
            right: 20,
            bottom: 0,
            child: SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: FloatingTabBar(
                  currentIndex: 0,
                  itemKeys: [
                    null,
                    null,
                    TourKeys.tabSell,
                    TourKeys.tabBids,
                    TourKeys.tabProfile,
                  ],
                  onTap: (i) {
                    // Bottom-nav destinations: Home / Search / Sell / Bids /
                    // Profile. (Haptics live inside FloatingTabBar.)
                    switch (i) {
                      case 1:
                        Navigator.of(context)
                            .pushNamed(SearchScreen.routeName);
                      case 2:
                        Navigator.of(context)
                            .pushNamed(SellFlowScreen.routeName);
                      case 3:
                        Navigator.of(context)
                            .pushNamed(BidsOffersScreen.routeName);
                      case 4:
                        Navigator.of(context)
                            .pushNamed(ProfileScreen.routeName);
                      case 0:
                      default:
                        break; // Already on Home.
                    }
                  },
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Soft warm glow over an espresso header surface, matching the
/// reference frames' ambient light. The light pools low around the
/// category tiles and fades to transparent at the top edge, so the
/// categories block meets the solid toolbar with no tone step and the
/// header reads as one surface. Pure decoration, no interaction.
class _HeaderGlow extends StatelessWidget {
  const _HeaderGlow({this.borderRadius});

  final BorderRadiusGeometry? borderRadius;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        gradient: RadialGradient(
          center: const Alignment(0.0, 0.75),
          radius: 1.15,
          colors: [
            AppColors.primaryLight.withValues(alpha: 0.28),
            Colors.transparent,
          ],
        ),
      ),
    );
  }
}

/// Maps a category to its photo tile asset, matching in order the
/// category id, then slug, then lowercased name, against the known
/// category photo keys. Returns null for unknown or admin-added
/// categories, which fall back to the Phosphor icon tile.
String? _categoryPhotoAsset(Category category) {
  for (final raw in <String>[category.id, category.slug, category.name]) {
    final key = _categoryPhotoKey(raw);
    if (key != null) return 'assets/categories/$key.jpg';
  }
  return null;
}

/// Normalizes one raw category key (id, slug, or name) to a photo key,
/// or null when it matches nothing known. Separators are ignored, so
/// 'home appliances', 'home_appliances' and 'home-appliances' all map
/// to the appliances photo. Plurals and common aliases map to their
/// photo key, and an unmatched key ending in 's' is retried singular,
/// so a plural id like 'laptops' still finds the laptop photo.
String? _categoryPhotoKey(String raw) {
  final normalized = raw
      .trim()
      .toLowerCase()
      .replaceAll(' ', '')
      .replaceAll('_', '')
      .replaceAll('-', '');
  const known = <String>{
    'gaming',
    'mobile',
    'laptop',
    'camera',
    'music',
    'fashion',
    'furniture',
    'appliances',
    'cycles',
    'books',
    'watch',
    'collectible',
    'others',
  };
  const aliases = <String, String>{
    'mobiles': 'mobile',
    'laptops': 'laptop',
    'cameras': 'camera',
    'phones': 'mobile',
    'cellphones': 'mobile',
    'homeappliances': 'appliances',
    'watches': 'watch',
    'collectibles': 'collectible',
    'bicycles': 'cycles',
  };
  final alias = aliases[normalized];
  if (alias != null) return alias;
  if (known.contains(normalized)) return normalized;
  if (normalized.endsWith('s') && normalized.length > 2) {
    final singular = normalized.substring(0, normalized.length - 1);
    if (known.contains(singular)) return singular;
  }
  return null;
}

class _CategoryRail extends StatelessWidget {
  const _CategoryRail({required this.categoriesAsync});

  final AsyncValue<List<Category>> categoriesAsync;

  @override
  Widget build(BuildContext context) {
    final categories = categoriesAsync.valueOrNull ?? const <Category>[];
    // Rail height follows the text scale so two-line category
    // names never clip at large accessibility text sizes.
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final railHeight = (120 * textScale.clamp(1.0, 1.6)).toDouble();
    return SizedBox(
      height: railHeight,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        itemCount: categories.length,
        separatorBuilder: (_, __) => const SizedBox(width: 12),
        itemBuilder: (context, i) {
          final category = categories[i];
          return Entrance(
            // Stable key: the entrance plays once per category,
            // scroll rebuilds render settled (no flicker).
            key: ValueKey('home-category-${category.id}'),
            index: i,
            child: Semantics(
              button: true,
              label: 'Browse ${category.name}',
              child: InkWell(
              borderRadius: BorderRadius.circular(24),
              onTap: () => Navigator.of(context).pushNamed(
                CategoryScreen.routeName,
                arguments: CategoryArgs(
                  categoryId: category.id,
                  categoryName: category.name,
                ),
              ),
              child: SizedBox(
                width: 76,
                child: Column(
                  children: [
                    _CategoryTile(category: category),
                    const SizedBox(height: 8),
                    Text(
                      category.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(
                            color: AppColors.onEspressoSecondary,
                            fontWeight: FontWeight.w600,
                          ),
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
              ),
          );
        },
      ),
    );
  }
}

/// Category photo tile: a cream squircle holding the category photo,
/// clipped cover. Unknown or admin-added categories, and any photo
/// asset that fails to load, fall back to the Phosphor icon tile, so
/// the rail never shows a blank tile.
class _CategoryTile extends StatelessWidget {
  const _CategoryTile({required this.category});

  final Category category;

  @override
  Widget build(BuildContext context) {
    final asset = _categoryPhotoAsset(category);
    if (asset == null) return _CategoryIconTile(category: category);
    return ClipRRect(
      borderRadius: BorderRadius.circular(24),
      child: Container(
        width: 72,
        height: 72,
        color: AppColors.tileBackground,
        child: Image.asset(
          asset,
          width: 72,
          height: 72,
          fit: BoxFit.cover,
          excludeFromSemantics: true,
          errorBuilder: (_, __, ___) =>
              _CategoryIconTile(category: category),
        ),
      ),
    );
  }
}

/// Fallback tile for categories with no photo: the category icon on a
/// cream squircle.
class _CategoryIconTile extends StatelessWidget {
  const _CategoryIconTile({required this.category});

  final Category category;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 72,
      height: 72,
      decoration: BoxDecoration(
        color: AppColors.tileBackground,
        borderRadius: BorderRadius.circular(24),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(category.icon, size: 28, color: AppColors.primary),
        ],
      ),
    );
  }
}

class _ListingGrid extends StatelessWidget {
  const _ListingGrid({required this.listings, this.firstCardKey});

  final List<Listing> listings;

  /// Anchor for the first card, used by the first-run tour.
  final Key? firstCardKey;

  @override
  Widget build(BuildContext context) {
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      sliver: SliverGrid(
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: 12,
          crossAxisSpacing: 12,
          childAspectRatio: _cardAspectRatio(context),
        ),
        delegate: SliverChildBuilderDelegate(
          (context, i) {
            final listing = listings[i];
            final card = Entrance(
              // Stable key per listing: identity survives filter
              // and sort changes, and the entrance plays once per
              // listing instead of replaying on scroll rebuilds.
              key: ValueKey('home-listing-${listing.id}'),
              // Staggered entrance: the cascade restarts every 8 items
              // so long scrolls keep feeling alive.
              index: i % 8,
              child: ProductCard(
                listing: listing,
                onTap: () => Navigator.of(context).pushNamed(
                  ListingDetailScreen.routeName,
                  arguments: ListingDetailArgs(
                    listingId: listing.id,
                    initial: listing,
                  ),
                ),
              ),
            );
            // The tour points at the first real card in the feed.
            if (i == 0 && firstCardKey != null) {
              return KeyedSubtree(key: firstCardKey, child: card);
            }
            return card;
          },
          childCount: listings.length,
          // Match rebuilt children to listings by key, so a
          // filter or sort change moves card state with its
          // listing instead of rebuilding every card in place.
          findChildIndexCallback: (key) {
            if (firstCardKey != null && key == firstCardKey) return 0;
            if (key is ValueKey<String> &&
                key.value.startsWith('home-listing-')) {
              final id = key.value.substring('home-listing-'.length);
              final index = listings.indexWhere((l) => l.id == id);
              return index >= 0 ? index : null;
            }
            return null;
          },
        ),
      ),
    );
  }
}

/// Card aspect ratio that grows taller as text scales up, so
/// card text never clips at large accessibility text sizes.
/// The photo keeps its square; the extra height goes to the
/// title, price, and meta lines.
double _cardAspectRatio(BuildContext context) {
  final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
  return 0.68 / textScale.clamp(1.0, 1.8);
}

/// Feed footer: load-more spinner, a rendered retry on
/// failure, a manual load button, or the end-of-feed note.
/// Filters and sorts apply over loaded pages, so loading
/// more also widens what a filter can match.
class _FeedFooter extends StatelessWidget {
  final FeedPageState feed;
  final VoidCallback onLoadMore;

  const _FeedFooter({required this.feed, required this.onLoadMore});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    if (feed.loadingMore) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 20),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [CircularProgressIndicator()],
        ),
      );
    }
    if (feed.loadMoreError != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(
          children: [
            Text(
              'Could not load more listings. Check your '
              'connection and try again.',
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: AppColors.error,
              ),
            ),
            const SizedBox(height: 10),
            TextButton(
              onPressed: onLoadMore,
              child: const Text('Try again'),
            ),
          ],
        ),
      );
    }
    if (feed.hasMore) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            TextButton(
              onPressed: onLoadMore,
              child: const Text('Load more listings'),
            ),
          ],
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Flexible(
            child: Text(
              'You have seen every live listing.',
              textAlign: TextAlign.center,
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
