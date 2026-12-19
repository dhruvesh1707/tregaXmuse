import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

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
              data: (listings) {
                final filtered = applyFeedFilter(listings, _filter);
                return Column(
                  children: [
                    ListingFilterBar(
                      filter: _filter,
                      cities: feedCities(listings),
                      saveCategoryId: categoryId,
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
                              ? EmptyState(
                                  icon:
                                      PhosphorIconsRegular.magnifyingGlass,
                                  title: 'No listings match these filters',
                                  subtitle:
                                      'Try a wider price range, or clear the filters to see everything in $name.',
                                  actionLabel: 'Clear filters',
                                  onAction: () => setState(
                                    () => _filter = const FeedFilter(),
                                  ),
                                )
                              : GridView.builder(
                                  padding: const EdgeInsets.all(16),
                                  gridDelegate:
                                      const SliverGridDelegateWithFixedCrossAxisCount(
                                    crossAxisCount: 2,
                                    mainAxisSpacing: 12,
                                    crossAxisSpacing: 12,
                                    childAspectRatio: 0.68,
                                  ),
                                  itemCount: filtered.length,
                                  itemBuilder: (context, i) {
                                    final listing = filtered[i];
                                    return Entrance(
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
                  ],
                );
              },
              loading: () => GridView.builder(
                padding: const EdgeInsets.all(16),
                physics: const NeverScrollableScrollPhysics(),
                gridDelegate:
                    const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 2,
                  mainAxisSpacing: 12,
                  crossAxisSpacing: 12,
                  childAspectRatio: 0.68,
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
