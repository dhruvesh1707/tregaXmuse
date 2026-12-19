import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:easy_refresh/easy_refresh.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/models/listing.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/product_card.dart';
import '../../home/providers/listing_providers.dart';
import '../../home/widgets/listing_filter_bar.dart';
import '../../listing_detail/screens/listing_detail_screen.dart';
import '../../profile/screens/saved_searches_screen.dart';

/// Search over live listings with condition filters.
///
/// Firestore has no full-text search; v1 filters the live feed client-side
/// by title/description match. (If the catalog grows, swap this for an
/// Algolia/Typesense integration behind the same UI.)
class SearchScreen extends ConsumerStatefulWidget {
  static const String routeName = '/search';

  /// Preset from a saved search tap. The named route builds the
  /// plain screen; saved searches push this with values filled in.
  final String initialQuery;
  final FeedFilter initialFilter;

  const SearchScreen({
    super.key,
    this.initialQuery = '',
    this.initialFilter = const FeedFilter(),
  });

  @override
  ConsumerState<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends ConsumerState<SearchScreen> {
  late final TextEditingController _controller;
  late FeedFilter _filter;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialQuery);
    _filter = widget.initialFilter;
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  List<Listing> _applyFilters(List<Listing> listings) {
    final q = _controller.text.trim().toLowerCase();
    final byFilter = applyFeedFilter(listings, _filter);
    if (q.isEmpty) return byFilter;
    return byFilter.where((l) {
      final haystack =
          '${l.product.title} ${l.product.description}'.toLowerCase();
      return haystack.contains(q);
    }).toList();
  }

  void _clearAll() {
    setState(() {
      _controller.clear();
      _filter = const FeedFilter();
    });
  }

  @override
  Widget build(BuildContext context) {
    final liveAsync = ref.watch(liveListingsProvider);
    final results = liveAsync.when(
      data: (listings) => _applyFilters(listings),
      loading: () => const <Listing>[],
      error: (_, __) => const <Listing>[],
    );

    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('Search')),
      body: Column(
        children: [
          Container(
            decoration: BoxDecoration(
              gradient: AppGradients.headerEspresso,
              borderRadius: const BorderRadius.vertical(
                bottom: Radius.circular(24),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(0, 8, 0, 12),
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 0),
                  child: TextField(
                    controller: _controller,
                    textInputAction: TextInputAction.search,
                    decoration: InputDecoration(
                      hintText: 'Search PS5, iPhone, DSLR…',
                      filled: true,
                      fillColor: AppColors.surface,
                      hintStyle: const TextStyle(
                        color: AppColors.textSecondary,
                      ),
                      prefixIcon: const Icon(
                        PhosphorIconsRegular.magnifyingGlass,
                        color: AppColors.textSecondary,
                      ),
                      suffixIcon: _controller.text.isEmpty
                          ? null
                          : IconButton(
                              icon: const Icon(
                                PhosphorIconsRegular.x,
                                color: AppColors.textSecondary,
                              ),
                              onPressed: () =>
                                  setState(() => _controller.clear()),
                            ),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(999),
                        borderSide:
                            const BorderSide(color: AppColors.divider),
                      ),
                      enabledBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(999),
                        borderSide:
                            const BorderSide(color: AppColors.divider),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(999),
                        borderSide: const BorderSide(
                          color: AppColors.primary,
                          width: 1.5,
                        ),
                      ),
                      errorBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(999),
                        borderSide:
                            const BorderSide(color: AppColors.error),
                      ),
                      focusedErrorBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(999),
                        borderSide: const BorderSide(
                          color: AppColors.error,
                          width: 1.5,
                        ),
                      ),
                    ),
                    onChanged: (_) => setState(() {}),
                    onSubmitted: (_) {
                      // TODO: trigger search request.
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                  child: Row(
                    children: [
                      TextButton.icon(
                        onPressed: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const SavedSearchesScreen(),
                          ),
                        ),
                        icon: const Icon(
                          PhosphorIconsRegular.bell,
                          size: 16,
                          color: AppColors.accent,
                        ),
                        label: const Text(
                          'Saved searches',
                          style: TextStyle(color: Colors.white),
                        ),
                      ),
                      const Spacer(),
                      Text(
                        'Get alerts for new matches',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppColors.onEspressoSecondary,
                            ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          // Shared filter bar on the cream body: price, condition,
          // city, category, plus Save search for the current query.
          ListingFilterBar(
            filter: _filter,
            cities: feedCities(
              liveAsync.valueOrNull ?? const <Listing>[],
            ),
            categories:
                ref.watch(categoriesProvider).valueOrNull,
            saveQuery: _controller.text,
            onChanged: (f) => setState(() => _filter = f),
          ),
          Expanded(
            child: liveAsync.isLoading
                ? GridView.builder(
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
                    itemBuilder: (context, i) =>
                        const ProductCardSkeleton(),
                  )
                : liveAsync.hasError
                    ? errorStateFor(
                        liveAsync.error!,
                        title: "Couldn't load listings",
                        onRetry: () =>
                            ref.invalidate(liveListingsProvider),
                      )
                    : results.isEmpty
                        ? EmptyState(
                            icon: PhosphorIconsRegular.magnifyingGlass,
                            title: 'No matches',
                            subtitle:
                                'Nothing live matches this search right now. Save the search to get an alert when one is listed, or clear it to browse everything.',
                            actionLabel: 'Clear search and filters',
                            onAction: _clearAll,
                          )
                        : EasyRefresh(
                            header: const ClassicHeader(
                              textStyle: TextStyle(
                                  color: AppColors.textSecondary,
                                  fontSize: 12,),
                              iconTheme:
                                  IconThemeData(color: AppColors.primary),
                              processedText: 'All caught up',
                            ),
                            onRefresh: () =>
                                ref.refresh(liveListingsProvider.future),
                            child: GridView.builder(
                              padding: const EdgeInsets.all(16),
                              gridDelegate:
                                  const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 2,
                                mainAxisSpacing: 12,
                                crossAxisSpacing: 12,
                                childAspectRatio: 0.68,
                              ),
                              itemCount: results.length,
                              itemBuilder: (context, i) {
                                final listing = results[i];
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
          ),
        ],
      ),
    );
  }

}
