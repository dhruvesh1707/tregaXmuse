import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';

import '../theme/app_colors.dart';
import '../theme/app_shadows.dart';
import '../utils/format.dart';

/// True when the listing carries a previous price higher than the
/// current one, i.e. the seller dropped the price through
/// `editListingPrice` (which stamps `previousPrice` server-side).
bool hasPriceDrop({required double price, double? previousPrice}) =>
    previousPrice != null && previousPrice > price;

/// Small "Price dropped" pill for cards and the detail page.
///
/// Solid accent fill with dark text, same contrast pair as the
/// Express badge. [showWasPrice] adds the old price so the drop is
/// concrete, never a bare claim.
class PriceDropPill extends StatelessWidget {
  final double price;
  final double previousPrice;
  final bool showWasPrice;

  const PriceDropPill({
    super.key,
    required this.price,
    required this.previousPrice,
    this.showWasPrice = false,
  });

  @override
  Widget build(BuildContext context) {
    final pct = previousPrice > 0
        ? ((previousPrice - price) / previousPrice * 100).round()
        : 0;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: AppColors.accent,
        borderRadius: BorderRadius.circular(999),
        boxShadow: AppShadows.glass,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(
            PhosphorIconsRegular.trendUp,
            size: 13,
            color: AppColors.primaryDark,
          ),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              showWasPrice
                  ? 'Price dropped, was ${formatINR(previousPrice)}'
                  : (pct > 0 ? 'Price dropped $pct%' : 'Price dropped'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 11.5,
                fontWeight: FontWeight.w700,
                color: AppColors.primaryDark,
                height: 1.2,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
