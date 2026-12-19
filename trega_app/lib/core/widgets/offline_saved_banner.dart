import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';

import '../network/connectivity_service.dart';
import '../theme/app_colors.dart';

/// Inline "you are offline, showing saved data" banner.
///
/// The global offline pill in [TregaScaffold] says the device is
/// offline; this banner adds the screen-level context that what is
/// on screen came from the local cache (Firestore persistence plus
/// the feed disk cache), so stale prices or photos are never passed
/// off as live. Renders nothing while online.
class OfflineSavedBanner extends StatelessWidget {
  final String message;

  const OfflineSavedBanner({
    super.key,
    this.message = 'You are offline, showing saved listings',
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: ConnectivityService.instance.isOnline,
      builder: (context, online, _) {
        if (online) return const SizedBox.shrink();
        return Container(
          margin: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: AppColors.accentSoft,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(
            children: [
              const Icon(
                PhosphorIconsRegular.cloudSlash,
                size: 16,
                color: AppColors.primaryDark,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: AppColors.primaryDark,
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// True when the device currently reports no connectivity.
///
/// Network actions check this first and show a clear retry message
/// instead of failing silently or hanging on a dead connection.
bool get isDeviceOffline => !ConnectivityService.instance.isOnline.value;
