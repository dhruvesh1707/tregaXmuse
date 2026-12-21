import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:modal_bottom_sheet/modal_bottom_sheet.dart';
import 'package:trega/core/icons/phosphor_icons.dart';

import '../firebase/firebase_providers.dart';
import '../firebase/functions_service.dart';
import '../theme/app_colors.dart';
import 'blocking_progress.dart';
import 'glass_dialog.dart';
import 'trega_toast.dart';

/// Shared safety actions (Guideline 1.2): block, unblock, and
/// report flows used by the listing page, the offers screen, the
/// ratings list, and the Blocked users screen.
///
/// Blocking hides the blocked seller's listings from the blocker
/// and stops offers between the pair in both directions. The
/// blocked user is never notified. There is no buyer-seller chat
/// in Trega, so offers are the only interaction a block governs.

/// Confirms and blocks [targetUid]. Returns true when the block
/// landed. [targetName] is the display name for the dialog; pass
/// null when it is not known yet.
Future<bool> confirmAndBlockUser(
  BuildContext context,
  WidgetRef ref, {
  required String targetUid,
  String? targetName,
}) async {
  final name =
      (targetName != null && targetName.trim().isNotEmpty)
          ? targetName.trim()
          : 'this user';
  final confirmed = await showGlassDialog<bool>(
    context: context,
    builder: (context) => GlassDialog(
      title: Text('Block $name?'),
      content: const Text(
        'Their listings will be hidden from you, and neither of '
        'you can make or accept offers with the other. Open '
        'offers between you will be cancelled. They will not be '
        'told. You can unblock anytime in Settings.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Block'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return false;
  final dismissProgress =
      showBlockingProgress(context, 'Blocking...');
  try {
    final rejected =
        await ref.read(functionsServiceProvider).blockUser(
              targetUid: targetUid,
            );
    dismissProgress();
    if (!context.mounted) return true;
    await showTregaToast(
      context,
      rejected > 0
          ? 'You will no longer see their listings. '
              '$rejected open ${rejected == 1 ? 'offer was' : 'offers were'} cancelled.'
          : 'You will no longer see their listings.',
      title: 'User blocked',
      kind: TregaToastKind.success,
    );
    return true;
  } catch (e) {
    dismissProgress();
    if (!context.mounted) return false;
    await showTregaToast(
      context,
      functionsErrorMessage(
        e,
        fallback: 'Could not block this user. Try again.',
      ),
      title: 'Something went wrong',
      kind: TregaToastKind.error,
    );
    return false;
  }
}

/// Confirms and unblocks [targetUid]. Returns true when the
/// unblock landed.
Future<bool> confirmAndUnblockUser(
  BuildContext context,
  WidgetRef ref, {
  required String targetUid,
  String? targetName,
}) async {
  final name =
      (targetName != null && targetName.trim().isNotEmpty)
          ? targetName.trim()
          : 'this user';
  final confirmed = await showGlassDialog<bool>(
    context: context,
    builder: (context) => GlassDialog(
      title: Text('Unblock $name?'),
      content: const Text(
        'Their listings will appear for you again, and you can '
        'make and accept offers with each other. Offers cancelled '
        'by the block stay cancelled.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Unblock'),
        ),
      ],
    ),
  );
  if (confirmed != true || !context.mounted) return false;
  final dismissProgress =
      showBlockingProgress(context, 'Unblocking...');
  try {
    await ref.read(functionsServiceProvider).unblockUser(
          targetUid: targetUid,
        );
    dismissProgress();
    if (!context.mounted) return true;
    await showTregaToast(
      context,
      'Their listings will appear for you again.',
      title: 'User unblocked',
      kind: TregaToastKind.success,
    );
    return true;
  } catch (e) {
    dismissProgress();
    if (!context.mounted) return false;
    await showTregaToast(
      context,
      functionsErrorMessage(
        e,
        fallback: 'Could not unblock this user. Try again.',
      ),
      title: 'Something went wrong',
      kind: TregaToastKind.error,
    );
    return false;
  }
}

/// Fixed report reasons for a user profile. Must stay inside the
/// reason set firestore.rules accepts.
const List<(String, IconData)> userReportReasons = [
  ('Abusive behavior', PhosphorIconsRegular.warning),
  ('Fraud or scam', PhosphorIconsRegular.warningCircle),
  ('Spam or misleading', PhosphorIconsRegular.flag),
  ('Inappropriate content', PhosphorIconsRegular.prohibit),
];

/// Fixed report reasons for a rating. Same rules set.
const List<(String, IconData)> ratingReportReasons = [
  ('Abusive language', PhosphorIconsRegular.warning),
  ('Inappropriate content', PhosphorIconsRegular.prohibit),
  ('Spam or misleading', PhosphorIconsRegular.flag),
  ('Fraud or scam', PhosphorIconsRegular.warningCircle),
];

/// Bottom sheet of fixed report reasons. Returns the chosen
/// reason, or null when dismissed. No free text, matching the
/// listing report sheet.
Future<String?> showReportReasonSheet(
  BuildContext context, {
  required String title,
  required String subtitle,
  required List<(String, IconData)> reasons,
}) {
  return showCupertinoModalBottomSheet<String>(
    context: context,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (_) => _ReportReasonSheet(
      title: title,
      subtitle: subtitle,
      reasons: reasons,
    ),
  );
}

class _ReportReasonSheet extends StatelessWidget {
  final String title;
  final String subtitle;
  final List<(String, IconData)> reasons;

  const _ReportReasonSheet({
    required this.title,
    required this.subtitle,
    required this.reasons,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    // Material wrapper: the Cupertino sheet provides no Material
    // ancestor and ListTile needs one (same fix as the listing
    // report sheet).
    return Material(
      color: AppColors.surface,
      borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: AppColors.divider,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Text(title, style: textTheme.titleMedium),
              const SizedBox(height: 4),
              Text(subtitle, style: textTheme.bodySmall),
              const SizedBox(height: 12),
              for (final (label, icon) in reasons)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(icon, color: AppColors.textSecondary),
                  title: Text(label, style: textTheme.bodyLarge),
                  onTap: () => Navigator.of(context).pop(label),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Reports a user profile: reason sheet, submit, toast. The
/// report goes to the team queue; the terms commit to action
/// within 24 hours.
Future<void> reportUserFlow(
  BuildContext context,
  WidgetRef ref, {
  required String targetUid,
  String? targetName,
}) async {
  final uid = ref.read(currentUidProvider);
  if (uid == null) {
    await showTregaToast(
      context,
      'Sign in to report a user.',
      kind: TregaToastKind.info,
    );
    return;
  }
  if (targetUid == uid) return;
  final reason = await showReportReasonSheet(
    context,
    title: 'Report user',
    subtitle:
        'What is wrong? Our team will review this account within 24 hours.',
    reasons: userReportReasons,
  );
  if (reason == null || !context.mounted) return;
  final dismissProgress =
      showBlockingProgress(context, 'Submitting your report...');
  try {
    await ref.read(firestoreServiceProvider).reportUser(
          targetUid: targetUid,
          reporterId: uid,
          reason: reason,
        );
    dismissProgress();
    if (!context.mounted) return;
    await showTregaToast(
      context,
      'Our team will review this account within 24 hours.',
      title: 'Report submitted',
      kind: TregaToastKind.success,
    );
  } catch (_) {
    dismissProgress();
    if (!context.mounted) return;
    await showTregaToast(
      context,
      'Could not submit the report. Try again.',
      title: 'Something went wrong',
      kind: TregaToastKind.error,
    );
  }
}

/// Reports one rating: reason sheet, submit, toast.
Future<void> reportRatingFlow(
  BuildContext context,
  WidgetRef ref, {
  required String ratingId,
}) async {
  final uid = ref.read(currentUidProvider);
  if (uid == null) {
    await showTregaToast(
      context,
      'Sign in to report a rating.',
      kind: TregaToastKind.info,
    );
    return;
  }
  final reason = await showReportReasonSheet(
    context,
    title: 'Report rating',
    subtitle:
        'What is wrong with this rating? Our team will review it within 24 hours.',
    reasons: ratingReportReasons,
  );
  if (reason == null || !context.mounted) return;
  final dismissProgress =
      showBlockingProgress(context, 'Submitting your report...');
  try {
    await ref.read(firestoreServiceProvider).reportRating(
          ratingId: ratingId,
          reporterId: uid,
          reason: reason,
        );
    dismissProgress();
    if (!context.mounted) return;
    await showTregaToast(
      context,
      'Our team will review this rating within 24 hours.',
      title: 'Report submitted',
      kind: TregaToastKind.success,
    );
  } catch (_) {
    dismissProgress();
    if (!context.mounted) return;
    await showTregaToast(
      context,
      'Could not submit the report. Try again.',
      title: 'Something went wrong',
      kind: TregaToastKind.error,
    );
  }
}
