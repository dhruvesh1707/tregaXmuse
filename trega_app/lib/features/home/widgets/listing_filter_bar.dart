import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/models/category.dart';
import '../../../core/models/product.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/trega_toast.dart';
import '../providers/listing_providers.dart';

/// One price bucket chip: label plus inclusive bounds.
typedef _PriceBucket = ({String label, double? min, double? max});

const _priceBuckets = <_PriceBucket>[
  (label: 'Any price', min: null, max: null),
  (label: 'Under ₹5k', min: null, max: 5000),
  (label: '₹5k to ₹10k', min: 5000, max: 10000),
  (label: '₹10k to ₹25k', min: 10000, max: 25000),
  (label: '₹25k to ₹50k', min: 25000, max: 50000),
  (label: '₹50k+', min: 50000, max: null),
];

/// Filter chips for listing grids: price range, condition, city,
/// and (when [categories] is given) category.
///
/// Collapsed by default: the header row (Filters toggle, Clear,
/// Save search) is always visible, and the chip rows open only
/// when the buyer taps Filters, so listings lead the screen.
/// A small count pill on the header shows how many filters are
/// on while the rows are closed.
///
/// Controlled widget: the caller owns the [FeedFilter] and applies
/// it with [applyFeedFilter]. Filtering is client-side over the
/// fetched feed, which is the honest scale for a 50-listing feed;
/// the chips say exactly what they filter.
///
/// The save-search button stores the current query plus filter
/// server-side through the `saveSearch` callable (cap 10, enforced
/// server-side). Failures are rendered as toasts, never silent.
class ListingFilterBar extends ConsumerStatefulWidget {
  final FeedFilter filter;
  final ValueChanged<FeedFilter> onChanged;

  /// Cities present in the current feed, for the city chips.
  final List<String> cities;

  /// When non-null, a category chip row is shown.
  final List<Category>? categories;

  /// Query text saved with the search (Search screen passes its
  /// field text; Home passes empty).
  final String saveQuery;

  /// Category saved with the search when the screen is already
  /// scoped to one (Category screen). Falls back to the filter's
  /// category when null.
  final String? saveCategoryId;

  final bool showSaveSearch;

  /// Sort choice shown as a chip row when [onSortChanged] is
  /// set. Recommended sorts by the server `rankScore`; Newest
  /// is chronological. Sorting runs client-side over the
  /// loaded pages.
  final FeedSort sort;
  final ValueChanged<FeedSort>? onSortChanged;

  /// Whether the chip rows start open. Defaults to closed so the
  /// listings lead; the buyer opens them from the Filters header.
  final bool initiallyExpanded;

  const ListingFilterBar({
    super.key,
    required this.filter,
    required this.onChanged,
    this.cities = const [],
    this.categories,
    this.saveQuery = '',
    this.saveCategoryId,
    this.showSaveSearch = true,
    this.sort = FeedSort.recommended,
    this.onSortChanged,
    this.initiallyExpanded = false,
  });

  @override
  ConsumerState<ListingFilterBar> createState() =>
      _ListingFilterBarState();
}

class _ListingFilterBarState extends ConsumerState<ListingFilterBar> {
  late bool _expanded = widget.initiallyExpanded;

  FeedFilter get filter => widget.filter;
  ValueChanged<FeedFilter> get onChanged => widget.onChanged;
  List<String> get cities => widget.cities;
  List<Category>? get categories => widget.categories;
  String get saveQuery => widget.saveQuery;
  String? get saveCategoryId => widget.saveCategoryId;
  bool get showSaveSearch => widget.showSaveSearch;
  FeedSort get sort => widget.sort;
  ValueChanged<FeedSort>? get onSortChanged => widget.onSortChanged;

  /// How many filter groups differ from their defaults. Drives
  /// the count pill shown while the chip rows are closed.
  int get _activeCount {
    var count = 0;
    if (filter.minPrice != null || filter.maxPrice != null) count++;
    if (filter.condition != null) count++;
    if (filter.city != null && filter.city!.trim().isNotEmpty) count++;
    if (filter.categoryId != null && filter.categoryId!.isNotEmpty) {
      count++;
    }
    if (sort != FeedSort.recommended) count++;
    return count;
  }

  Future<void> _saveSearch(BuildContext context, WidgetRef ref) async {
    final uid = ref.read(currentUidProvider);
    if (uid == null) {
      await showTregaToast(
        context,
        'Sign in to save searches and get match alerts.',
        title: 'Sign in needed',
        kind: TregaToastKind.info,
      );
      return;
    }
    if (isDeviceOffline) {
      await showTregaToast(
        context,
        'You are offline. Reconnect and try again.',
        title: 'Could not save search',
        kind: TregaToastKind.error,
      );
      return;
    }
    try {
      await ref.read(functionsServiceProvider).saveSearch(
            query: saveQuery.trim().toLowerCase(),
            categoryId: saveCategoryId ?? filter.categoryId,
            maxPrice: filter.maxPrice,
            city: filter.city?.trim().toLowerCase(),
          );
      if (!context.mounted) return;
      await showTregaToast(
        context,
        'We will notify you when a matching listing goes live.',
        title: 'Search saved',
        kind: TregaToastKind.success,
      );
    } catch (e) {
      if (!context.mounted) return;
      await showTregaToast(
        context,
        functionsErrorMessage(
          e,
          fallback: 'Could not save this search. Try again.',
        ),
        title: 'Could not save search',
        kind: TregaToastKind.error,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final activeCount = _activeCount;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Semantics(
                  button: true,
                  expanded: _expanded,
                  label: _expanded ? 'Hide filters' : 'Show filters',
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () =>
                          setState(() => _expanded = !_expanded),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(
                          children: [
                            const Icon(
                              PhosphorIconsRegular.squaresFour,
                              size: 16,
                              color: AppColors.primary,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              'Filters',
                              style: textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            if (activeCount > 0) ...[
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 2,
                                ),
                                decoration: const BoxDecoration(
                                  color: AppColors.primary,
                                  borderRadius: BorderRadius.all(
                                    Radius.circular(999),
                                  ),
                                ),
                                child: Text(
                                  '$activeCount on',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(width: 2),
                            AnimatedRotation(
                              turns: _expanded ? 0.25 : 0,
                              duration:
                                  const Duration(milliseconds: 200),
                              child: const Icon(
                                PhosphorIconsRegular.caretRight,
                                size: 16,
                                color: AppColors.primary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              if (filter.isActive)
                TextButton(
                  onPressed: () => onChanged(const FeedFilter()),
                  child: const Text('Clear'),
                ),
              if (showSaveSearch)
                TextButton.icon(
                  onPressed: () => _saveSearch(context, ref),
                  icon: const Icon(
                    PhosphorIconsRegular.bell,
                    size: 16,
                  ),
                  label: const Text('Save search'),
                ),
            ],
          ),
          AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: _expanded
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
          if (onSortChanged != null)
            _chipRow(
              context,
              label: 'Sort',
              chips: [
                for (final option in FeedSort.values)
                  _FilterChip(
                    label: option.label,
                    selected: sort == option,
                    onTap: () => onSortChanged!(option),
                  ),
              ],
            ),
          _chipRow(
            context,
            label: 'Price',
            chips: [
              for (final bucket in _priceBuckets)
                _FilterChip(
                  label: bucket.label,
                  selected: filter.minPrice == bucket.min &&
                      filter.maxPrice == bucket.max,
                  onTap: () => onChanged(
                    filter.copyWith(
                      minPrice: bucket.min,
                      maxPrice: bucket.max,
                    ),
                  ),
                ),
            ],
          ),
          _chipRow(
            context,
            label: 'Condition',
            chips: [
              _FilterChip(
                label: 'All',
                selected: filter.condition == null,
                onTap: () =>
                    onChanged(filter.copyWith(condition: null)),
              ),
              for (final c in Condition.values)
                _FilterChip(
                  label: c.label,
                  selected: filter.condition == c,
                  onTap: () =>
                      onChanged(filter.copyWith(condition: c)),
                ),
            ],
          ),
          if (cities.isNotEmpty)
            _chipRow(
              context,
              label: 'City',
              chips: [
                _FilterChip(
                  label: 'All cities',
                  selected: filter.city == null,
                  onTap: () => onChanged(filter.copyWith(city: null)),
                ),
                for (final city in cities)
                  _FilterChip(
                    label: city,
                    selected: filter.city == city,
                    onTap: () =>
                        onChanged(filter.copyWith(city: city)),
                  ),
              ],
            ),
          if (categories != null && categories!.isNotEmpty)
            _chipRow(
              context,
              label: 'Category',
              chips: [
                _FilterChip(
                  label: 'All',
                  selected: filter.categoryId == null,
                  onTap: () =>
                      onChanged(filter.copyWith(categoryId: null)),
                ),
                for (final c in categories!)
                  _FilterChip(
                    label: c.name,
                    selected: filter.categoryId == c.id,
                    onTap: () =>
                        onChanged(filter.copyWith(categoryId: c.id)),
                  ),
              ],
            ),
                    ],
                  )
                : const SizedBox(width: double.infinity, height: 0),
          ),
        ],
      ),
    );
  }

  Widget _chipRow(
    BuildContext context, {
    required String label,
    required List<Widget> chips,
  }) {
    // Row height follows the text scale so chip labels never
    // clip at large accessibility text sizes; 48dp is the
    // floor, not a fixed height.
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final rowHeight = (48 * textScale.clamp(1.0, 1.8)).toDouble();
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(
                label,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: AppColors.textSecondary,
                    ),
              ),
            ),
          ),
          Expanded(
            child: SizedBox(
              height: rowHeight,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: chips,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Flat pill chip on the cream body: primary fill when selected,
/// white with a hairline border when not. Row-centered label with
/// a 44pt minimum touch target, never Center/Align.
class _FilterChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    const radius = BorderRadius.all(Radius.circular(999));
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: Semantics(
        button: true,
        selected: selected,
        label: label,
        child: Pressable(
          child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
          child: Material(
            color: selected ? AppColors.primary : AppColors.surface,
            borderRadius: radius,
            child: InkWell(
              borderRadius: radius,
              onTap: onTap,
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: radius,
                  border: Border.all(
                    color:
                        selected ? AppColors.primary : AppColors.divider,
                  ),
                ),
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      label,
                      style: TextStyle(
                        color: selected
                            ? Colors.white
                            : AppColors.textPrimary,
                        fontWeight: FontWeight.w600,
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          ),
        ),
      ),
    );
  }
}
