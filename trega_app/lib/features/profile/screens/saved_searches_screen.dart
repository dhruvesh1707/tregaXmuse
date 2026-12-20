
import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/models/saved_search.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/glass_dialog.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_toast.dart';
import '../../home/providers/listing_providers.dart';
import '../../search/screens/search_screen.dart';


/// Display helpers for [SavedSearch] rows.
extension SavedSearchDisplay on SavedSearch {
  String get headline =>
      query.trim().isEmpty ? 'All listings' : '"${query.trim()}"';

  String detailLine(String? categoryName) {
    final parts = <String>[
      if (categoryName != null && categoryName.isNotEmpty) categoryName,
      if (maxPrice != null) 'Under ${formatINR(maxPrice!)}',
      if (city != null && city!.trim().isNotEmpty) city!.trim(),
    ];
    return parts.isEmpty ? 'Any category, any price' : parts.join(' · ');
  }
}

/// Saved searches management: list, open, delete.
///
/// Cap is 10, enforced by the `saveSearch` callable; the screen
/// shows the count and, at the cap, tells the user to delete one
/// before saving another. Tapping a row opens Search preset with
/// the saved query and filter.
class SavedSearchesScreen extends ConsumerStatefulWidget {
  const SavedSearchesScreen({super.key});

  static const int cap = 10;

  @override
  ConsumerState<SavedSearchesScreen> createState() =>
      _SavedSearchesScreenState();
}

class _SavedSearchesScreenState extends ConsumerState<SavedSearchesScreen> {
  int _streamNonce = 0;

  Stream<List<SavedSearch>> _watch(String uid) {
    // Single-field uid query, sorted in code: no composite index.
    return ref
        .watch(firestoreProvider)
        .collection('savedSearches')
        .where('uid', isEqualTo: uid)
        .snapshots()
        .map((snap) {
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

  Future<void> _confirmDelete(SavedSearch search) async {
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: const Text('Delete saved search?'),
        content: Text(
          'You will stop getting alerts for ${search.headline}.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: TextButton.styleFrom(foregroundColor: AppColors.error),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (isDeviceOffline) {
      await showTregaToast(
        context,
        'You are offline. Reconnect and try again.',
        title: 'Could not delete',
        kind: TregaToastKind.error,
      );
      return;
    }
    try {
      await ref
          .read(functionsServiceProvider)
          .deleteSavedSearch(searchId: search.id);
      if (!mounted) return;
      await showTregaToast(
        context,
        'Alerts for this search are off.',
        title: 'Search deleted',
        kind: TregaToastKind.info,
      );
    } catch (e) {
      if (!mounted) return;
      await showTregaToast(
        context,
        functionsErrorMessage(
          e,
          fallback: 'Could not delete this search. Try again.',
        ),
        title: 'Something went wrong',
        kind: TregaToastKind.error,
      );
    }
  }

  void _openSearch(SavedSearch search) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => SearchScreen(
          initialQuery: search.query,
          initialFilter: FeedFilter(
            maxPrice: search.maxPrice,
            city: search.city,
            categoryId: search.categoryId,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final uid = ref.watch(currentUidProvider);
    final categories =
        ref.watch(categoriesProvider).valueOrNull ?? const [];
    String? categoryName(String? id) {
      if (id == null) return null;
      for (final c in categories) {
        if (c.id == id) return c.name;
      }
      return id;
    }

    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('Saved searches')),
      body: uid == null
          ? const EmptyState(
              icon: PhosphorIconsRegular.bell,
              title: 'Not signed in',
              subtitle: 'Sign in to save searches and get match alerts.',
            )
          : StreamBuilder<List<SavedSearch>>(
              key: ValueKey(_streamNonce),
              stream: _watch(uid),
              builder: (context, snap) {
                if (snap.connectionState == ConnectionState.waiting) {
                  return ListView(
                    padding: const EdgeInsets.all(16),
                    children: const [
                      RowSkeleton(),
                      SizedBox(height: 12),
                      RowSkeleton(),
                    ],
                  );
                }
                if (snap.hasError) {
                  return errorStateFor(
                    snap.error!,
                    title: 'Couldn\'t load saved searches',
                    onRetry: () => setState(() => _streamNonce++),
                  );
                }
                final items = snap.data ?? const <SavedSearch>[];
                if (items.isEmpty) {
                  return EmptyState(
                    icon: PhosphorIconsRegular.bell,
                    title: 'No saved searches yet',
                    subtitle:
                        'Save a search from the search screen and we will alert you when a matching listing goes live.',
                    actionLabel: 'Search listings',
                    onAction: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const SearchScreen(),
                      ),
                    ),
                  );
                }
                return ListView(
                  padding: const EdgeInsets.all(16),
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.accentSoft,
                        borderRadius: BorderRadius.circular(16),
                      ),
                      child: Text(
                        items.length >= SavedSearchesScreen.cap
                            ? 'Limit reached: ${items.length} of '
                                '${SavedSearchesScreen.cap} saved. '
                                'Delete one to save a new search.'
                            : '${items.length} of '
                                '${SavedSearchesScreen.cap} saved searches. '
                                'We alert you when a new listing matches.',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppColors.primaryDark,
                              fontWeight: FontWeight.w600,
                            ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    for (var i = 0; i < items.length; i++)
                      Entrance(
                        key: ValueKey(
                            'saved-search-${items[i].id}'),
                        index: i % 8,
                        child: Container(
                          margin: const EdgeInsets.only(bottom: 10),
                          decoration: BoxDecoration(
                            // NOTE: not const, Border.all has no const constructor.
                            borderRadius: BorderRadius.circular(24),
                            color: AppColors.surface,
                            border: Border.all(color: AppColors.divider),
                            boxShadow: AppShadows.soft,
                          ),
                          child: ListTile(
                            leading: Container(
                              width: 44,
                              height: 44,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: AppColors.primarySoft,
                                borderRadius: BorderRadius.circular(16),
                              ),
                              child: const Icon(
                                PhosphorIconsRegular.magnifyingGlass,
                                color: AppColors.primary,
                              ),
                            ),
                            title: Text(
                              items[i].headline,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            subtitle: Text(
                              items[i].detailLine(
                                categoryName(items[i].categoryId),
                              ),
                            ),
                            trailing: IconButton(
                              tooltip: 'Delete saved search',
                              icon: const Icon(
                                PhosphorIconsRegular.trash,
                                color: AppColors.error,
                              ),
                              onPressed: () => _confirmDelete(items[i]),
                            ),
                            onTap: () => _openSearch(items[i]),
                          ),
                        ),
                      ),
                  ],
                );
              },
            ),
    );
  }
}
