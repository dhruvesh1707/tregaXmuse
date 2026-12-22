import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/models/blocked_user.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/widgets/glass_dialog.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/widgets/trega_toast.dart';
import '../../auth/screens/phone_auth_screen.dart';
import 'blocked_users_screen.dart';
import '../../home/providers/listing_providers.dart';
import 'help_screen.dart';
import 'saved_addresses_screen.dart';

/// App settings: notification preference, profile editing, about.
class SettingsScreen extends ConsumerWidget {
  static const String routeName = '/profile/settings';

  const SettingsScreen({super.key});

  Future<void> _editProfile(
      BuildContext context, WidgetRef ref, String uid,) async {
    final service = ref.read(firestoreServiceProvider);
    final user = await service.getUser(uid);
    if (!context.mounted) return;
    final nameController =
        TextEditingController(text: user?.name ?? '');
    final emailController =
        TextEditingController(text: user?.email ?? '');
    var saving = false;
    String? error;

    await showGlassDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => GlassDialog(
          title: const Text('Edit profile'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: nameController,
                textCapitalization: TextCapitalization.words,
                decoration: const InputDecoration(
                  labelText: 'Full name',
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: emailController,
                keyboardType: TextInputType.emailAddress,
                autofillHints: const [AutofillHints.email],
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Email',
                  hintText: 'you@example.com',
                  helperText: 'For order updates and receipts',
                ),
              ),
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(error!,
                    style: const TextStyle(
                        color: AppColors.error, fontSize: 13,),),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: saving
                  ? null
                  : () async {
                      final name =
                          nameController.text.trim();
                      final email = emailController.text
                          .trim()
                          .toLowerCase();
                      if (name.length < 2) {
                        setDialogState(() =>
                            error = 'Enter your name.',);
                        return;
                      }
                      // Email is optional: empty clears it, a
                      // non-empty value must be valid or the
                      // save is blocked with the error rendered
                      // in the dialog.
                      if (email.isNotEmpty &&
                          !RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$')
                              .hasMatch(email)) {
                        setDialogState(() =>
                            error =
                                'Enter a valid email.',);
                        return;
                      }
                      setDialogState(() {
                        saving = true;
                        error = null;
                      });
                      try {
                        // An empty email is written as '' so
                        // clearing the field removes the saved
                        // address; absent, null and '' all mean
                        // no email (see FIRESTORE_MODEL.md).
                        await service.updateProfile(uid,
                            name: name, email: email,);
                        if (!ctx.mounted) return;
                        Navigator.of(ctx).pop();
                        await showTregaToast(
                          context,
                          'Your name and email are up to date.',
                          title: 'Profile updated',
                          kind: TregaToastKind.success,
                        );
                      } catch (e) {
                        setDialogState(() {
                          saving = false;
                          error = e.toString().contains(
                                  'permission-denied',)
                              ? 'Save was blocked by the server. Update the app and try again.'
                              : 'Could not save. Try again.';
                        });
                      }
                    },
              child: saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                          strokeWidth: 2,),
                    )
                  : const Text('Save'),
            ),
          ],
        ),
      ),
    );
    nameController.dispose();
    emailController.dispose();
  }

  /// Edits the seller's payout UPI ID. Owner-only, never shown to
  /// other users; used to release payouts after successful transactions.
  Future<void> _editPayoutUpi(
      BuildContext context, WidgetRef ref, String uid,) async {
    final service = ref.read(firestoreServiceProvider);
    final current = await service.getPayoutUpi(uid);
    if (!context.mounted) return;
    final upiController = TextEditingController(text: current ?? '');
    var saving = false;
    String? error;

    await showGlassDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => GlassDialog(
          title: const Text('Payout UPI ID'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'We send your sale payouts here after a successful '
                'transaction. Only you and the Trega team can see this.',
                style: TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: upiController,
                keyboardType: TextInputType.text,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'UPI ID',
                  hintText: 'yourname@okhdfcbank',
                ),
              ),
              if (error != null) ...[
                const SizedBox(height: 8),
                Text(error!,
                    style: const TextStyle(
                        color: AppColors.error, fontSize: 13,),),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: saving
                  ? null
                  : () async {
                      final upi = upiController.text.trim();
                      if (!_isValidUpi(upi)) {
                        setDialogState(() => error =
                            'Enter a valid UPI ID (e.g. name@okhdfcbank).',);
                        return;
                      }
                      setDialogState(() {
                        saving = true;
                        error = null;
                      });
                      try {
                        await service.savePayoutUpi(uid, upi);
                        if (!ctx.mounted) return;
                        Navigator.of(ctx).pop();
                        await showTregaToast(
                          context,
                          'Sale payouts will go to this UPI ID.',
                          title: 'Payout UPI saved',
                          kind: TregaToastKind.success,
                        );
                      } catch (_) {
                        setDialogState(() {
                          saving = false;
                          error = 'Could not save. Try again.';
                        });
                      }
                    },
              child: saving
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2,),
                    )
                  : const Text('Save'),
            ),
          ],
        ),
      ),
    );
    upiController.dispose();
  }

  static bool _isValidUpi(String upi) =>
      RegExp(r'^[\w.\-]{2,64}@[a-zA-Z]{2,64}$').hasMatch(upi);

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final uid = ref.watch(currentUidProvider);
    final service = ref.watch(firestoreServiceProvider);

  /// Deletes the account and its personal data, after an explicit
  /// confirmation. On success the user is signed out and returned to the
  /// sign-in screen.
  Future<void> deleteAccount(BuildContext context, WidgetRef ref) async {
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (_) => const _DeleteAccountDialog(),
    );
    if (confirmed != true || !context.mounted) return;
    showGlassDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CircularProgressIndicator()),
    );
    try {
      await ref.read(functionsServiceProvider).deleteAccount();
      // The recently viewed list lives only on this device; clear it
      // so the next account on this phone never sees it.
      await RecentlyViewedStore.clear();
      await ref.read(authServiceProvider).signOut();
      if (context.mounted) {
        Navigator.of(context).pop(); // Dismiss progress.
        Navigator.of(context).pushNamedAndRemoveUntil(
          PhoneAuthScreen.routeName,
          (_) => false,
        );
      }
    } catch (e) {
      if (context.mounted) {
        Navigator.of(context).pop(); // Dismiss progress.
        await showTregaToast(
          context,
          functionsErrorMessage(e,
              fallback: 'Could not complete that. Try again.',),
          title: 'Something went wrong',
          kind: TregaToastKind.error,
        );
      }
    }
  }

    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('Settings')),
      body: uid == null
          ? const Center(child: Text('You are not signed in.'))
          : ListView(
              padding: const EdgeInsets.only(bottom: 24),
              children: [
                _settingsGroup(
                  context,
                  title: 'Notifications',
                  child: Column(
                    children: [
                      StreamBuilder<bool>(
                        stream: service
                            .watchPushTransactionalSetting(uid),
                        builder: (context, snap) {
                          final enabled = snap.data ?? true;
                          return SwitchListTile(
                            title: const Text(
                                'Order and offer updates',),
                            subtitle: const Text(
                                'Bids, offers, orders and delivery updates',),
                            value: enabled,
                            activeThumbColor: AppColors.primary,
                            onChanged: (v) {
                              service.updatePushTransactionalSetting(
                                  uid, v,);
                              if (v) {
                                // Turning updates on is also the
                                // moment to ask the system for
                                // permission if it was never
                                // granted.
                                ref
                                    .read(authServiceProvider)
                                    .requestPushPermissionAndRegister(
                                        uid,);
                              }
                            },
                          );
                        },
                      ),
                      StreamBuilder<bool>(
                        stream:
                            service.watchPushMarketingSetting(uid),
                        builder: (context, snap) {
                          final enabled = snap.data ?? false;
                          return SwitchListTile(
                            title: const Text(
                                'Offers and promotions',),
                            subtitle: const Text(
                                'Trega offers, price drops and news. Turn off anytime; order updates stay on.',),
                            value: enabled,
                            activeThumbColor: AppColors.primary,
                            onChanged: (v) {
                              service.updatePushMarketingSetting(
                                  uid, v,);
                              if (v) {
                                ref
                                    .read(authServiceProvider)
                                    .requestPushPermissionAndRegister(
                                        uid,);
                              }
                            },
                          );
                        },
                      ),
                      const Padding(
                        padding: EdgeInsets.fromLTRB(16, 4, 16, 12),
                        child: Text(
                          'Allowing notifications turns on both '
                          'kinds. Every update also appears in '
                          'your notifications inbox in the app, '
                          'even with push turned off.',
                          style: TextStyle(
                              color: AppColors.textSecondary,
                              fontSize: 12.5,),
                        ),
                      ),
                    ],
                  ),
                ),
                _settingsGroup(
                  context,
                  title: 'Account',
                  child: ListTile(
                    leading: const Icon(
                        PhosphorIconsRegular.user,
                        color: AppColors.primary,),
                    title: const Text('Edit profile'),
                    subtitle:
                        const Text('Name and email address'),
                    trailing: const Icon(PhosphorIconsRegular.caretRight,
                        color: AppColors.textSecondary,),
                    onTap: () =>
                        _editProfile(context, ref, uid),
                  ),
                ),
                _settingsGroup(
                  context,
                  title: 'Selling',
                  child: Column(
                    children: [
                      StreamBuilder<String?>(
                        stream: service.watchPayoutUpi(uid),
                        builder: (context, snap) {
                          final upi = snap.data;
                          return ListTile(
                            leading: const Icon(PhosphorIconsRegular.wallet,
                                color: AppColors.primary,),
                            title: const Text('Payout UPI ID'),
                            subtitle: Text(
                              upi ?? 'Not set, add it to receive payouts',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: const Icon(PhosphorIconsRegular.caretRight,
                                color: AppColors.textSecondary,),
                            onTap: () =>
                                _editPayoutUpi(context, ref, uid),
                          );
                        },
                      ),
                      const Divider(height: 1),
                      ListTile(
                        leading: const Icon(PhosphorIconsRegular.mapPin,
                            color: AppColors.primary,),
                        title: const Text('Saved pickup addresses'),
                        subtitle:
                            const Text('Reuse them across listings'),
                        trailing: const Icon(PhosphorIconsRegular.caretRight,
                            color: AppColors.textSecondary,),
                        onTap: () => Navigator.of(context).pushNamed(
                            SavedAddressesScreen.routeName,),
                      ),
                    ],
                  ),
                ),
                _settingsGroup(
                  context,
                  title: 'Safety',
                  child: StreamBuilder<List<BlockedUser>>(
                    stream: service.watchBlockedUsers(uid),
                    builder: (context, snap) {
                      final count = snap.data?.length ?? 0;
                      return ListTile(
                        leading: const Icon(
                            PhosphorIconsRegular.prohibit,
                            color: AppColors.primary,),
                        title: const Text('Blocked users'),
                        subtitle: Text(
                          count == 0
                              ? 'Nobody blocked'
                              : '$count ${count == 1 ? 'person' : 'people'} blocked',
                        ),
                        trailing: const Icon(
                            PhosphorIconsRegular.caretRight,
                            color: AppColors.textSecondary,),
                        onTap: () => Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const BlockedUsersScreen(),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                _settingsGroup(
                  context,
                  child: ListTile(
                    leading: const Icon(PhosphorIconsRegular.question,
                        color: AppColors.primary,),
                    title: const Text('Help & Support'),
                    trailing: const Icon(PhosphorIconsRegular.caretRight,
                        color: AppColors.textSecondary,),
                    onTap: () => Navigator.of(context)
                        .pushNamed(HelpScreen.routeName),
                  ),
                ),
                _settingsGroup(
                  context,
                  title: 'About',
                  child: const ListTile(
                    leading: Icon(PhosphorIconsRegular.info,
                        color: AppColors.primary,),
                    title: Text('Trega'),
                    subtitle: Text(
                      'Version 1.0.0 • India’s marketplace for pre-owned gear',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                _settingsGroup(
                  context,
                  title: 'Danger zone',
                  danger: true,
                  child: ListTile(
                    leading: const Icon(
                        PhosphorIconsRegular.trash,
                        color: AppColors.error,),
                    title: const Text('Delete account',
                        style: TextStyle(color: AppColors.error),),
                    subtitle: const Text(
                        'Delete your account and personal data',),
                    onTap: () => deleteAccount(context, ref),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Text(
                    'Made with care for India’s pre-owned gear community.',
                    textAlign: TextAlign.center,
                    style:
                        Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
    );
  }
}


/// A settings section: small header label over a flat white card of rows.
Widget _settingsGroup(
  BuildContext context, {
  String? title,
  bool danger = false,
  required Widget child,
}) {
  return Padding(
    padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (title != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 8),
            child: Text(
              title,
              style: danger
                  ? const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: AppColors.error,
                    )
                  : Theme.of(context)
                      .textTheme
                      .labelSmall
                      ?.copyWith(color: AppColors.textSecondary),
            ),
          ),
        Container(
          decoration: BoxDecoration(
            // NOTE: not const, Border.all has no const constructor.
            borderRadius: BorderRadius.circular(24),
            color: AppColors.surface,
            border: Border.all(
              color: danger
                  ? AppColors.error.withValues(alpha: 0.35)
                  : AppColors.divider,
            ),
            boxShadow: AppShadows.soft,
          ),
          child: child,
        ),
      ],
    ),
  );
}



/// Confirmation for account deletion: spells out exactly what disappears
/// and requires an explicit acknowledgment before the destructive action
/// is enabled.
class _DeleteAccountDialog extends StatefulWidget {
  const _DeleteAccountDialog();

  @override
  State<_DeleteAccountDialog> createState() => _DeleteAccountDialogState();
}

class _DeleteAccountDialogState extends State<_DeleteAccountDialog> {
  bool _acknowledged = false;

  @override
  Widget build(BuildContext context) {
    return GlassDialog(
      title: const Text('Delete account?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'This permanently deletes your account and personal data, '
            'including:',
          ),
          const SizedBox(height: 8),
          const Text('• Your profile, photo and seller verification'),
          const Text('• Your listings, photos and videos'),
          const Text('• Your bids, offers, ratings and saved searches'),
          const Text('• Your support tickets, reports and notifications'),
          const Text('• Your payout UPI IDs and referral records'),
          const SizedBox(height: 8),
          const Text(
            'Completed order and dispute records stay in anonymized '
            'form for tax and dispute records, with your account link '
            'and personal details removed. If your account was banned, '
            'one-way identity hashes stay so the ban cannot be escaped. '
            'Deletion is refused while an order is in progress, a '
            'dispute is open, or a payout, refund, or referral reward '
            'is still to be settled. Your account stays usable until '
            'then, and you can delete once those settle.',
            style: TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 12),
          CheckboxListTile(
            value: _acknowledged,
            onChanged: (v) =>
                setState(() => _acknowledged = v ?? false),
            title: const Text(
              'I understand this cannot be undone.',
              style: TextStyle(fontSize: 13),
            ),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            dense: true,
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Cancel'),
        ),
        TextButton(
          onPressed: _acknowledged
              ? () => Navigator.of(context).pop(true)
              : null,
          child: const Text(
            'Delete my account',
            style: TextStyle(color: AppColors.error),
          ),
        ),
      ],
    );
  }
}
