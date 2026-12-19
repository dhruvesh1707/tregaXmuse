import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/models/support_ticket.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/widgets/glass_sheet.dart';
import '../../../core/widgets/status_chip.dart';

/// Status pill for a support ticket: open waits for the team,
/// answered means the team replied last, closed is done.
class SupportStatusChip extends StatelessWidget {
  final String status;

  const SupportStatusChip({super.key, required this.status});

  @override
  Widget build(BuildContext context) {
    final (background, foreground) = switch (status) {
      SupportTicketStatus.answered => (
          AppColors.info,
          AppColors.info,
        ),
      SupportTicketStatus.closed => (
          AppColors.textSecondary,
          AppColors.textSecondary,
        ),
      _ => (AppColors.accent, AppColors.textPrimary),
    };
    return StatusChip(
      label: SupportTicketStatus.labelFor(status),
      background: background,
      foreground: foreground,
    );
  }
}

/// Unread dot with a spoken label, so the state is never carried
/// by colour alone.
class SupportUnreadDot extends StatelessWidget {
  const SupportUnreadDot({super.key});

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Unread reply',
      child: Container(
        width: 10,
        height: 10,
        decoration: const BoxDecoration(
          color: AppColors.primary,
          shape: BoxShape.circle,
        ),
      ),
    );
  }
}

/// Inline error banner. Every failure in the support flow
/// renders through here (or a field error), never silently.
class SupportErrorBanner extends StatelessWidget {
  final String message;

  const SupportErrorBanner({super.key, required this.message});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.error.withValues(alpha: 0.35)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            PhosphorIconsRegular.warningCircle,
            color: AppColors.error,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: AppColors.error,
                  ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Picks one support photo from camera or gallery.
///
/// Support photos may come from the gallery, unlike listing
/// photos: a screenshot of a payment error is exactly what
/// support needs. Returns null when the user backs out.
Future<XFile?> pickSupportPhoto(BuildContext context) async {
  final source = await showGlassSheet<ImageSource>(
    context: context,
    builder: (sheetContext) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ListTile(
          leading: const Icon(PhosphorIconsRegular.camera),
          title: const Text('Take a photo'),
          onTap: () => Navigator.of(sheetContext).pop(ImageSource.camera),
        ),
        ListTile(
          leading: const Icon(PhosphorIconsRegular.images),
          title: const Text('Choose from gallery'),
          onTap: () => Navigator.of(sheetContext).pop(ImageSource.gallery),
        ),
      ],
    ),
  );
  if (source == null || !context.mounted) return null;
  return ImagePicker().pickImage(
    source: source,
    maxWidth: 2048,
    maxHeight: 2048,
    imageQuality: 85,
  );
}
