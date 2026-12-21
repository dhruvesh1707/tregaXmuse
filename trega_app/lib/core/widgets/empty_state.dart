import 'package:flutter/material.dart';

import '../theme/app_colors.dart';
import '../theme/app_gradients.dart';
import '../theme/app_shadows.dart';
import 'motion.dart';
import 'trega_button.dart';

/// Friendly placeholder for empty lists (wishlist, bids, orders, …).
class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title;
  final String subtitle;
  final String? actionLabel;
  final VoidCallback? onAction;

  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    this.actionLabel,
    this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    // Keyed so the play-once registry matches across remounts:
    // an unkeyed FadeSlideIn replays its fade and rise every
    // time a loading swap remounts the empty state, which reads
    // as flicker in sections that swap skeleton and content.
    return FadeSlideIn(
      key: ValueKey('empty-state-$title'),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 88,
                height: 88,
                decoration: const BoxDecoration(
                  gradient: AppGradients.heroBrown,
                  shape: BoxShape.circle,
                  boxShadow: AppShadows.button,
                ),
                child: Icon(icon, size: 40, color: Colors.white),
              ),
              const SizedBox(height: 16),
              Text(
                title,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              Text(
                subtitle,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: AppColors.textSecondary,
                    ),
              ),
              if (actionLabel != null) ...[
                const SizedBox(height: 16),
                TregaButton(
                  label: actionLabel!,
                  secondary: true,
                  expanded: false,
                  onPressed: onAction,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
