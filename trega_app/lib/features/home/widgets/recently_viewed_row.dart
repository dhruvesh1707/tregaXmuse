import 'package:flutter/material.dart';

import '../../../core/models/listing.dart';
import '../../../core/widgets/product_card.dart';
import '../../../core/widgets/section_header.dart';
import '../../listing_detail/screens/listing_detail_screen.dart';

/// Horizontal "Recently viewed" rail on Home.
///
/// Renders nothing when the buyer has no viewing history, so a
/// first-run home screen is unchanged. Cards are the standard
/// [ProductCard] at rail width, so price-drop and Express badges
/// behave exactly as in the feed. Clear wipes the on-device
/// history through [onClear].
class RecentlyViewedRow extends StatelessWidget {
  final List<Listing> listings;
  final VoidCallback onClear;

  const RecentlyViewedRow({
    super.key,
    required this.listings,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    if (listings.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SectionHeader(
          title: 'Recently viewed',
          actionLabel: 'Clear',
          onAction: onClear,
        ),
        SizedBox(
          height: 248,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: listings.length,
            separatorBuilder: (_, __) => const SizedBox(width: 12),
            itemBuilder: (context, i) {
              final listing = listings[i];
              return SizedBox(
                width: 160,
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
            },
          ),
        ),
      ],
    );
  }
}
