import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';

import '../theme/app_colors.dart';

/// Five-star display for a user's average rating.
///
/// Read-only: ratings are submitted from the order tracking screen
/// after delivery, never from a card. A zero average with no ratings
/// renders hollow stars; callers pair it with "No ratings yet" text
/// instead of a misleading 0.0.
class RatingStars extends StatelessWidget {
  /// Average rating, 0 to 5.
  final double ratingAvg;

  /// How many ratings the average is built from.
  final int ratingCount;

  final double size;

  /// Show the numeric average and count after the stars.
  final bool showLabel;

  const RatingStars({
    super.key,
    required this.ratingAvg,
    this.ratingCount = 0,
    this.size = 16,
    this.showLabel = true,
  });

  @override
  Widget build(BuildContext context) {
    final stars = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 1; i <= 5; i++)
          Icon(
            PhosphorIconsRegular.star,
            size: size,
            color: i <= ratingAvg.round()
                ? AppColors.accentDeep
                : AppColors.divider,
          ),
      ],
    );
    // One spoken summary instead of five bare star glyphs.
    final spoken = ratingCount == 0
        ? 'No ratings yet'
        : 'Rated ${ratingAvg.toStringAsFixed(1)} out of 5, '
            '$ratingCount ${ratingCount == 1 ? 'rating' : 'ratings'}';
    if (!showLabel) {
      return Semantics(label: spoken, child: ExcludeSemantics(child: stars));
    }
    final label = ratingCount == 0
        ? 'No ratings yet'
        : '${ratingAvg.toStringAsFixed(1)} ($ratingCount '
            '${ratingCount == 1 ? 'rating' : 'ratings'})';
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ExcludeSemantics(child: stars),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ],
    );
  }
}

/// One interactive star row for picking a rating, 1 to 5.
///
/// Used by the rating prompt after delivery. The selected value is
/// owned by the caller; tapping a star reports it through [onChanged].
class RatingStarPicker extends StatelessWidget {
  final int value;
  final ValueChanged<int> onChanged;
  final double size;

  const RatingStarPicker({
    super.key,
    required this.value,
    required this.onChanged,
    this.size = 36,
  });

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: value == 0
          ? 'Pick a rating, 1 to 5 stars'
          : 'Your rating: $value of 5 stars',
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 1; i <= 5; i++)
            Semantics(
              button: true,
              selected: i == value,
              label: 'Rate $i ${i == 1 ? 'star' : 'stars'}',
              child: IconButton(
                // 44dp minimum target: compact density shrank
                // the star buttons below it.
                constraints:
                    const BoxConstraints(minWidth: 44, minHeight: 44),
                iconSize: size,
                icon: Icon(
                  PhosphorIconsRegular.star,
                  color:
                      i <= value ? AppColors.accentDeep : AppColors.divider,
                ),
                onPressed: () => onChanged(i),
              ),
            ),
        ],
      ),
    );
  }
}
