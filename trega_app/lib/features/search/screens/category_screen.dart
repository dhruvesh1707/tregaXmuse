import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/listing.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/product_card.dart';
import '../../home/providers/listing_providers.dart';
import '../../home/widgets/listing_filter_bar.dart';
import '../../listing_detail/screens/listing_detail_screen.dart';

/// Route arguments for [CategoryScreen].
class CategoryArgs {
  final String categoryId;
  final String categoryName;

  const CategoryArgs({required this.categoryId, required this.categoryName});
}

/// Listings within a single category, streamed from Firestore
/// (`listings` where `categoryId` == id and `status` == live).
///
/// Price, condition and city filters apply client-side over the
/// category feed, same as Home and Search. Save search stores this
/// category with the current filter, so alerts only fire for this
/// category.
class CategoryScreen extends ConsumerStatefulWidget {
  static const String routeName = '/category';

  final CategoryArgs? args;

  const CategoryScreen({super.key, this.args});

  @override
  ConsumerState<CategoryScreen> createState() => _CategoryScreenState();
}

class _CategoryScreenState extends ConsumerState<CategoryScreen> {
  FeedFilter _filter = const FeedFilter();
  FeedSort _sort = FeedSort.recommended;

  /// Memoized filtered and sorted results; recomputed only
  /// when the loaded listings, filter, or sort changes.
  List<Listing>? _cachedSource;
  FeedFilter? _cachedFilter;
  FeedSort? _cachedSort;
  List<Listing> _cachedResults = const [];

  List<Listing> _visible(List<Listing> listings) {
    if (identical(listings, _cachedSource) &&
        _filter == _cachedFilter &&
        _sort == _cachedSort) {
      return _cachedResults;
    }
    _cachedSource = listings;
    _cachedFilter = _filter;
    _cachedSort = _sort;
    _cachedResults = sortListings(applyFeedFilter(listings, _filter), _sort);
    return _cachedResults;
  }

  @override
  Widget build(BuildContext context) {
    final name = widget.args?.categoryName ?? 'Category';
    final categoryId = widget.args?.categoryId ?? '';

    final listingsAsync = categoryId.isEmpty
        ? null
        : ref.watch(categoryListingsProvider(categoryId));

    return TregaScaffold(
      appBar: TregaAppBar(title: Text(name)),
      body: listingsAsync == null
          ? EmptyState(
              icon: PhosphorIconsRegular.squaresFour,
              title: 'Pick a category to browse',
              subtitle:
                  'Go back and choose a category from the home screen.',
              actionLabel: 'Go back',
              onAction: () => Navigator.of(context).pop(),
            )
          : listingsAsync.when(
              data: (feed) {
                final listings = feed.listings;
                final filtered = _visible(listings);
                final textScale =
                    MediaQuery.textScalerOf(context).scale(14) / 14;
                final cardAspect = 0.68 / textScale.clamp(1.0, 1.8);
                return Column(
                  children: [
                    ListingFilterBar(
                      filter: _filter,
                      cities: feedCities(listings),
                      saveCategoryId: categoryId,
                      sort: _sort,
                      onSortChanged: (sort) =>
                          setState(() => _sort = sort),
                      onChanged: (f) => setState(() => _filter = f),
                    ),
                    Expanded(
                      child: listings.isEmpty
                          ? const EmptyState(
                              icon: PhosphorIconsRegular.package,
                              title: 'No listings yet',
                              subtitle:
                                  'Be the first to list gear in this category. Save this search and we will alert you when one appears.',
                            )
                          : filtered.isEmpty
                              ? Column(
                                  children: [
                                    Expanded(
                                      child: EmptyState(
                                        icon: PhosphorIconsRegular
                                            .magnifyingGlass,
                                        title:
                                            'No listings match these filters',
                                        subtitle: feed.hasMore
                                            ? 'Filters apply to loaded listings. Load more to search deeper, or clear the filters to see everything in $name.'
                                            : 'Try a wider price range, or clear the filters to see everything in $name.',
                                        actionLabel: 'Clear filters',
                                        onAction: () => setState(
                                          () =>
                                              _filter = const FeedFilter(),
                                        ),
                                      ),
                                    ),
                                    if (feed.hasMore)
                                      Padding(
                                        padding: const EdgeInsets.only(
                                            bottom: 16),
                                        child: TextButton(
                                          onPressed: feed.loadingMore
                                              ? null
                                              : () => ref
                                                  .read(
                                                      categoryListingsProvider(
                                                              categoryId)
                                                          .notifier)
                                                  .loadMore(),
                                          child: Text(
                                            feed.loadingMore
                                                ? 'Loading...'
                                                : 'Load more listings',
                                          ),
                                        ),
                                      ),
                                  ],
                                )
                              : NotificationListener<ScrollNotification>(
                                  onNotification: (notification) {
                                    final metrics = notification.metrics;
                                    if (metrics.axis == Axis.vertical &&
                                        metrics.pixels >=
                                            metrics.maxScrollExtent - 600) {
                                      ref
                                          .read(categoryListingsProvider(
                                                  categoryId)
                                              .notifier)
                                          .loadMore();
                                    }
                                    return false;
                                  },
                                  child: GridView.builder(
                                  padding: const EdgeInsets.all(16),
                                  gridDelegate:
                                      SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount: 2,
                                    mainAxisSpacing: 12,
                                    crossAxisSpacing: 12,
                                    childAspectRatio: cardAspect,
                                  ),
                                  itemCount: filtered.length + 1,
                                  itemBuilder: (context, i) {
                                    if (i == filtered.length) {
                                      return _CategoryFooter(
                                        feed: feed,
                                        onLoadMore: () => ref
                                            .read(categoryListingsProvider(
                                                    categoryId)
                                                .notifier)
                                            .loadMore(),
                                      );
                                    }
                                    final listing = filtered[i];
                                    return Entrance(
                                      key: ValueKey(
                                          'category-listing-${listing.id}'),
                                      index: i % 8,
                                      child: ProductCard(
                                        listing: listing,
                                        onTap: () =>
                                            Navigator.of(context).pushNamed(
                                          ListingDetailScreen.routeName,
                                          arguments: ListingDetailArgs(
                                            listingId: listing.id,
                                            initial: listing,
                                          ),
                                        ),
                                      ),
                                    );
                                  },
                                  ),
                                ),
                    ),
                  ],
                );
              },
              loading: () => GridView.builder(
                padding: const EdgeInsets.all(16),
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2,
                  mainAxisSpacing: 12,
                  crossAxisSpacing: 12,
                  childAspectRatio: 0.68 /
                      (MediaQuery.textScalerOf(context).scale(14) / 14)
                          .clamp(1.0, 1.8),
                ),
                itemCount: 6,
                itemBuilder: (context, i) => const ProductCardSkeleton(),
              ),
              error: (e, __) => errorStateFor(
                e,
                title: 'Couldn\'t load listings',
                onRetry: () =>
                    ref.invalidate(categoryListingsProvider(categoryId)),
              ),
            ),
    );
  }
}

/// Last grid cell: category pagination state.
class _CategoryFooter extends StatelessWidget {
  final FeedPageState feed;
  final VoidCallback onLoadMore;

  const _CategoryFooter({required this.feed, required this.onLoadMore});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    if (feed.loadingMore) {
      return const Center(child: CircularProgressIndicator());
    }
    if (feed.loadMoreError != null) {
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            'Could not load more listings.',
            textAlign: TextAlign.center,
            style: textTheme.bodyMedium?.copyWith(color: AppColors.error),
          ),
          TextButton(
            onPressed: onLoadMore,
            child: const Text('Try again'),
          ),
        ],
      );
    }
    if (feed.hasMore) {
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Text(
            'More listings in this category.',
            textAlign: TextAlign.center,
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
          TextButton(
            onPressed: onLoadMore,
            child: const Text('Load more listings'),
          ),
        ],
      );
    }
    return Center(
      child: Text(
        'End of listings.',
        style: textTheme.bodySmall?.copyWith(
          color: AppColors.textSecondary,
        ),
      ),
    );
  }
}
