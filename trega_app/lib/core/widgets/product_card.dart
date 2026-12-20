import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../delivery/express_delivery.dart';
import '../firebase/firebase_providers.dart';
import '../models/listing.dart';
import '../models/product.dart';
import '../theme/app_shadows.dart';
import '../theme/app_theme.dart';
import '../utils/format.dart';
import 'condition_badge.dart';
import 'express_widgets.dart';
import 'motion.dart';
import 'price_drop_pill.dart';
import 'trega_network_image.dart';

/// Card used in home feed, search results, category and wishlist grids.
///
/// The product photo is a [Hero] into the listing detail gallery
/// (tag `listing-photo-<id>`), and the heart toggles the wishlist via
/// Firestore with a springy pop + haptic.
///
/// Flat white card, radius 24, hairline border and the one shadow. The
/// photo is clipped to the top corners so badges stay inside the card.
class ProductCard extends ConsumerWidget {
  final Listing listing;
  final VoidCallback? onTap;
  final VoidCallback? onLikeToggle;

  const ProductCard({
    super.key,
    required this.listing,
    this.onTap,
    this.onLikeToggle,
  });

  Future<void> _toggleLike(WidgetRef ref) async {
    final uid = ref.read(currentUidProvider);
    if (uid == null) return;
    await ref
        .read(firestoreServiceProvider)
        .toggleLike(listing.id, uid, listing.isLiked);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final product = listing.product;
    final expressConfig = ref.watch(expressConfigProvider).valueOrNull ??
        ExpressDeliveryConfig.defaults;
    final expressEligible = expressConfig.isCityEligible(listing.city);
    // W3 price-drop + location label additions. Image loading above
    // and below this block is untouched (coordinator merges the iOS
    // photo fix into this file separately).
    final dropped = hasPriceDrop(
      price: listing.price,
      previousPrice: listing.previousPrice,
    );
    final city = listing.city.trim();
    // Tactile press: the whole card dips slightly on touch-down, like an
    // iOS collection cell. Tap handling comes from the card's InkWell.
    // One spoken summary per card: title, price, city. The
    // wishlist heart keeps its own button semantics inside.
    return Semantics(
      container: true,
      button: true,
      label: '${product.title}, ${formatINR(listing.price)}'
          '${dropped ? ', price dropped from ${formatINR(listing.previousPrice!)}' : ''}'
          ', ${product.condition.label}'
          '${expressEligible ? ', Express delivery available' : ''}'
          '${city.isEmpty ? '' : ', $city'}',
      child: PressScale(
      child: Container(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: AppColors.divider, width: 1),
          boxShadow: AppShadows.card,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(24),
            onTap: onTap,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ClipRRect(
                  borderRadius: const BorderRadius.only(
                    topLeft: Radius.circular(24),
                    topRight: Radius.circular(24),
                  ),
                  child: AspectRatio(
                    aspectRatio: 1,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (product.imageUrls.isNotEmpty)
                          Hero(
                            tag: 'listing-photo-${listing.id}',
                            child: TregaNetworkImage(
                              imageUrl: product.imageUrls.first,
                              fit: BoxFit.cover,
                              // The card label covers the
                              // photo; a second image label
                              // would read the title twice.
                              // Decode at card size, not full camera
                              // resolution: a 4000px photo decodes to
                              // ~48 MB of RAM and janks the scroll.
                              // 600px covers the card at 3x density.
                              // No disk-cache cap on purpose: the disk
                              // file is shared with the detail gallery
                              // by URL, and capping it would soften the
                              // full-screen view.
                              memCacheWidth: 600,
                              memCacheHeight: 600,
                              // Solid placeholder, not shimmer: a
                              // remounted card whose photo resolves
                              // a frame later swaps calm colour to
                              // photo. Animated shimmer made that
                              // swap read as flicker mid-scroll.
                              placeholder: (context, url) => Container(
                                color: AppColors.tileBackground,
                              ),
                              errorWidget: (context, url, error) => Container(
                                color: AppColors.primarySoft,
                                child: const Icon(
                                  PhosphorIconsRegular.prohibit,
                                  color: AppColors.textSecondary,
                                ),
                              ),
                            ),
                          )
                        else
                          Container(
                            color: AppColors.primarySoft,
                            child: const Icon(
                              PhosphorIconsRegular.image,
                              color: AppColors.textSecondary,
                              size: 40,
                            ),
                          ),
                        Positioned(
                          top: 8,
                          left: 8,
                          child: ExcludeSemantics(
                            child: ConditionBadge(
                                condition: product.condition),
                          ),
                        ),
                        Positioned(
                          top: 4,
                          right: 4,
                          // Espresso backing chip: a bare heart
                          // vanishes on busy or dark photos.
                          child: Container(
                            decoration: BoxDecoration(
                              color: AppColors.espresso
                                  .withValues(alpha: 0.55),
                              shape: BoxShape.circle,
                            ),
                            child: LikeButton(
                              isLiked: listing.isLiked,
                              unlikedColor: Colors.white,
                              onTap:
                                  onLikeToggle ?? () => _toggleLike(ref),
                            ),
                          ),
                        ),
                        if (expressEligible)
                          const Positioned(
                            bottom: 8,
                            left: 8,
                            child: ExcludeSemantics(child: ExpressBadge()),
                          ),
                        if (dropped)
                          Positioned(
                            bottom: 8,
                            right: 8,
                            child: ExcludeSemantics(
                            child: PriceDropPill(
                              price: listing.price,
                              previousPrice: listing.previousPrice!,
                            ),
                          ),
                          ),
                      ],
                    ),
                  ),
                ),
                ExcludeSemantics(
                  child: Padding(
                  padding: const EdgeInsets.all(10),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        product.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              formatINR(listing.price),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context)
                                  .textTheme
                                  .titleMedium
                                  ?.copyWith(
                                    color: AppColors.primary,
                                    fontWeight: FontWeight.w800,
                                  ),
                            ),
                          ),
                          if (dropped) ...[
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                formatINR(listing.previousPrice!),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(
                                      decoration:
                                          TextDecoration.lineThrough,
                                      color: AppColors.textSecondary,
                                    ),
                              ),
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 2),
                      Text(
                        city.isEmpty
                            ? timeAgo(listing.createdAt)
                            : '$city · ${timeAgo(listing.createdAt)}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
      ),
    );
  }
}
