import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/referral/referral_attribution.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_button.dart';
import '../../home/screens/home_screen.dart';
import 'phone_auth_screen.dart';

/// First-run profile setup, shown right after OTP sign-in when the user is
/// new (or never completed setup). Collects the display name and an
/// optional email for transactional mail (order updates and receipts).
/// Email can be skipped here and added or changed later in Settings.
class ProfileSetupScreen extends ConsumerStatefulWidget {
  static const String routeName = '/auth/setup';

  const ProfileSetupScreen({super.key});

  @override
  ConsumerState<ProfileSetupScreen> createState() =>
      _ProfileSetupScreenState();
}

class _ProfileSetupScreenState extends ConsumerState<ProfileSetupScreen> {
  final _nameController = TextEditingController();
  final _emailController = TextEditingController();
  final _referralController = TextEditingController();

  bool _saving = false;
  String? _error;

  /// Referral outcome, rendered under the code field. A failed
  /// code never blocks signup: [_referralFailed] reveals a
  /// continue-without-referral button.
  String? _referralMessage;
  bool _referralFailed = false;

  @override
  void initState() {
    super.initState();
    _prefillStashedCode();
  }

  /// A code from a shared link (stashed at deep-link time)
  /// prefills the field, so the invitee only confirms.
  Future<void> _prefillStashedCode() async {
    final code = await ReferralCodeStore.read();
    if (!mounted || code == null) return;
    if (_referralController.text.isEmpty) {
      setState(() => _referralController.text = code);
    }
  }

  static final _emailPattern =
      RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$');

  @override
  void dispose() {
    _nameController.dispose();
    _emailController.dispose();
    _referralController.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _nameController.text.trim();
    final email = _emailController.text.trim().toLowerCase();
    if (name.length < 2) {
      setState(() => _error = 'Please tell us your name.');
      return;
    }
    // Email is optional: empty skips it, a non-empty value must
    // be a valid address or the save is blocked with the error
    // rendered under the form.
    if (email.isNotEmpty && !_emailPattern.hasMatch(email)) {
      setState(() => _error = 'Enter a valid email address.');
      return;
    }
    final uid = ref.read(currentUidProvider);
    if (uid == null) {
      if (!mounted) return;
      Navigator.of(context).pushNamedAndRemoveUntil(
        PhoneAuthScreen.routeName,
        (route) => false,
      );
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
      _referralMessage = null;
      _referralFailed = false;
    });
    try {
      await ref
          .read(firestoreServiceProvider)
          // Empty email is omitted (null), matching the nullable
          // users/{uid}.email model; updateProfile only writes
          // non-null fields.
          .updateProfile(uid,
              name: name, email: email.isEmpty ? null : email);
      if (!mounted) return;
      // Referral attribution runs after the profile save and
      // never blocks it: an invalid code renders its reason
      // and offers continue-without-referral.
      final code = _referralController.text.trim();
      if (code.isNotEmpty) {
        final result = await attemptReferralAttribution(
          ref.read(functionsServiceProvider),
          code,
        );
        if (!mounted) return;
        if (!result.applied) {
          setState(() {
            _saving = false;
            _referralFailed = true;
            _referralMessage = result.message;
          });
          return;
        }
      }
      if (!mounted) return;
      // Profile done, home becomes the root of the stack.
      Navigator.of(context).pushNamedAndRemoveUntil(
        HomeScreen.routeName,
        (route) => false,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = _friendlySaveError(e);
      });
    }
  }

  /// Leaves setup after a referral refusal. The profile is
  /// already saved; only the code was rejected.
  void _continueWithoutReferral() {
    Navigator.of(context).pushNamedAndRemoveUntil(
      HomeScreen.routeName,
      (route) => false,
    );
  }

  /// Surfaces the real failure reason instead of a generic message, so a
  /// blocked save (e.g. stale Firestore rules on the backend) is
  /// diagnosable instead of mysterious.
  String _friendlySaveError(Object e) {
    final msg = e.toString();
    if (msg.contains('permission-denied')) {
      return 'Save was blocked by the server (permission-denied). '
          'Please pull the latest app update and try again.';
    }
    if (msg.contains('unavailable') || msg.contains('network')) {
      return 'No connection. Check your internet and try again.';
    }
    return 'Could not save your profile. Please try again. ($msg)';
  }

  @override
  Widget build(BuildContext context) {
    return TregaScaffold(
      appBar: AppBar(
        backgroundColor: AppColors.espresso,
        foregroundColor: Colors.white,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        flexibleSpace: Container(
          decoration: BoxDecoration(
            gradient: AppGradients.headerEspresso,
          ),
        ),
      ),
      body: SafeArea(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              decoration: BoxDecoration(
                gradient: AppGradients.headerEspresso,
                borderRadius: BorderRadius.only(
                  bottomLeft: Radius.circular(24),
                  bottomRight: Radius.circular(24),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Set up your profile',
                    style: Theme.of(context)
                        .textTheme
                        .displaySmall
                        ?.copyWith(color: Colors.white),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Buyers and sellers will see your name. Add your email '
                    'for order updates and receipts, or skip it for now.',
                    style: Theme.of(context)
                        .textTheme
                        .bodyLarge
                        ?.copyWith(color: AppColors.onEspressoSecondary),
                  ),
                ],
              ),
            ),
            Expanded(
              child: SingleChildScrollView(
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Image.asset(
                      'assets/logo/trega_logo.png',
                      width: 120,
                      semanticLabel: 'Trega logo',
                    ),
                    const SizedBox(height: 24),
                    Container(
                      padding: const EdgeInsets.all(20),
                      decoration: BoxDecoration(
                        color: AppColors.surface,
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(color: AppColors.divider),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          TextField(
                            controller: _nameController,
                            textCapitalization: TextCapitalization.words,
                            decoration: const InputDecoration(
                              labelText: 'Full name',
                              hintText: 'e.g. Aarav Sharma',
                            ),
                          ),
                          const SizedBox(height: 12),
                          TextField(
                            controller: _emailController,
                            keyboardType: TextInputType.emailAddress,
                            autofillHints: const [AutofillHints.email],
                            autocorrect: false,
                            decoration: const InputDecoration(
                              labelText: 'Email',
                              hintText: 'you@example.com',
                              helperText:
                                  'For order updates and receipts',
                            ),
                          ),
                          const SizedBox(height: 12),
                          TextField(
                            controller: _referralController,
                            textCapitalization:
                                TextCapitalization.characters,
                            autocorrect: false,
                            decoration: const InputDecoration(
                              labelText: 'Referral code (optional)',
                              hintText: 'A friend invited you? Add '
                                  'their code',
                              helperText: 'You and your friend each '
                                  'get Rs 100 on UPI after your '
                                  'first completed order of '
                                  'Rs 500 or more.',
                              helperMaxLines: 3,
                            ),
                          ),
                          if (_referralMessage != null) ...[
                            const SizedBox(height: 12),
                            Container(
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: AppColors.surface,
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: AppColors.error
                                      .withValues(alpha: 0.35),
                                ),
                              ),
                              child: Text(
                                _referralMessage!,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodyMedium
                                    ?.copyWith(color: AppColors.error),
                              ),
                            ),
                          ],
                          if (_error != null) ...[
                            const SizedBox(height: 12),
                            Text(
                              _error!,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodyMedium
                                  ?.copyWith(color: AppColors.error),
                            ),
                          ],
                          const SizedBox(height: 16),
                          // Keep the button mounted while saving (label swaps and it
                          // disables) so the layout doesn't jump.
                          TregaButton(
                            label: _saving ? 'Saving...' : 'Continue',
                            onPressed: _saving ? null : _save,
                          ),
                          if (_referralFailed) ...[
                            const SizedBox(height: 10),
                            TregaButton(
                              label: 'Continue without referral',
                              secondary: true,
                              onPressed:
                                  _saving ? null : _continueWithoutReferral,
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      'You can update these later from Profile, '
                      'under Settings.',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
