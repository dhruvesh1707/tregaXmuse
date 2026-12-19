import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../../core/config/app_config.dart';
import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/models/referral.dart';
import '../../../core/network/connectivity_service.dart';
import '../../../core/referral/referral_attribution.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/status_chip.dart';
import '../../../core/widgets/trega_button.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/widgets/trega_toast.dart';

/// Refer and earn: share a code, track invites, collect Rs 100
/// UPI rewards.
///
/// Copy is exact per the program design: "Get Rs 100 on UPI
/// when your friend completes their first order", with the
/// completion condition stated plainly. Payouts are paid after
/// admin verification; no timing is promised.
///
/// Cap: a referrer earns for at most 10 invited friends (at
/// most Rs 1,000). The screen shows cap progress from
/// `getReferralInfo` (falling back to the `referralRewardCap`
/// flag and a rewarded-invite count). The cap binds the
/// referrer only; the invited friend always earns their own
/// Rs 100 for their first completed order.
///
/// When the `referralProgram` flag is off, the screen still
/// shows the code and past rewards, and says plainly that new
/// rewards are paused. Codes still attribute.
class ReferralScreen extends ConsumerStatefulWidget {
  static const String routeName = '/profile/referral';

  const ReferralScreen({super.key});

  @override
  ConsumerState<ReferralScreen> createState() => _ReferralScreenState();
}

class _ReferralScreenState extends ConsumerState<ReferralScreen> {
  ReferralInfo? _info;
  Object? _infoError;
  bool _loadingInfo = true;

  @override
  void initState() {
    super.initState();
    _loadInfo();
  }

  Future<void> _loadInfo() async {
    setState(() {
      _loadingInfo = true;
      _infoError = null;
    });
    try {
      final data = await ref.read(functionsServiceProvider).getReferralInfo();
      if (!mounted) return;
      var info = ReferralInfo.fromCallable(data);
      // Fall back to the code on the user doc when the callable
      // did not carry one.
      if (info.code.isEmpty) {
        final uid = ref.read(currentUidProvider);
        if (uid != null) {
          final user = await ref.read(firestoreServiceProvider).getUser(uid);
          if (!mounted) return;
          info = ReferralInfo(
            code: user?.referralCode ?? '',
            referredBy: info.referredBy ?? user?.referredBy,
            canAttribute: info.canAttribute,
            rewardsEarned: info.rewardsEarned,
            rewardCap: info.rewardCap,
          );
        }
      }
      setState(() {
        _info = info;
        _loadingInfo = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingInfo = false;
        _infoError = e;
      });
    }
  }

  Future<void> _share(BuildContext shareContext, ReferralInfo info) async {
    final text = 'Get Rs 100 on UPI when your friend completes '
        'their first order. Join Trega with my code ${info.code}: '
        '${info.shareLink}';
    try {
      // share_plus 10.x on iOS needs a non-zero share origin
      // rect; anchor it to the share button. `subject` stays
      // unset for the same reason as the listing share.
      final box = shareContext.findRenderObject() as RenderBox?;
      await Share.share(
        text,
        sharePositionOrigin:
            box == null ? null : box.localToGlobal(Offset.zero) & box.size,
      );
    } catch (e) {
      if (!shareContext.mounted) return;
      await showTregaToast(
        shareContext,
        'Share failed. Copy your code instead.',
        title: 'Share sheet unavailable',
        kind: TregaToastKind.error,
      );
    }
  }

  Future<void> _copy(String value, String doneMessage) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    await showTregaToast(
      context,
      doneMessage,
      title: 'Copied',
      kind: TregaToastKind.success,
    );
  }

  @override
  Widget build(BuildContext context) {
    final uid = ref.watch(currentUidProvider);
    final flags =
        ref.watch(featureFlagsProvider).valueOrNull ?? FeatureFlags.defaults;
    final service = ref.watch(firestoreServiceProvider);
    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('Refer and earn')),
      body: uid == null
          ? ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(
                  'Sign in to get your referral code.',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ],
            )
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
              children: [
                const OfflineSavedBanner(
                  message: 'You are offline, showing saved referral details',
                ),
                _HeroCard(
                  info: _info,
                  loading: _loadingInfo,
                  error: _infoError,
                  rewardsPaused: !flags.referralProgram,
                  onRetry: _loadInfo,
                  onShare: _share,
                  onCopyCode: (code) => _copy(code, 'Code $code copied.'),
                  onCopyLink: (link) => _copy(link, 'Invite link copied.'),
                ),
                const SizedBox(height: 16),
                _CapProgressCard(
                  info: _info,
                  capFallback: flags.referralRewardCap,
                  rewardsPaused: !flags.referralProgram,
                ),
                const SizedBox(height: 16),
                _HowItWorks(rewardsPaused: !flags.referralProgram),
                if (_info != null &&
                    _info!.referredBy == null &&
                    _info!.canAttribute != false) ...[
                  const SizedBox(height: 16),
                  _HaveACodeCard(
                    onApplied: _loadInfo,
                  ),
                ],
                const SizedBox(height: 20),
                Text(
                  'Your rewards',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 10),
                StreamBuilder<List<ReferralPayout>>(
                  stream: service.watchMyReferralPayouts(uid),
                  builder: (context, snap) {
                    if (snap.hasError && !snap.hasData) {
                      return errorStateFor(
                        snap.error!,
                        title: 'Could not load rewards',
                        onRetry: _loadInfo,
                      );
                    }
                    if (snap.connectionState == ConnectionState.waiting &&
                        !snap.hasData) {
                      return const Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Center(child: CircularProgressIndicator()),
                      );
                    }
                    final payouts = snap.data ?? const <ReferralPayout>[];
                    if (payouts.isEmpty) {
                      return _EmptyCard(
                        text: flags.referralProgram
                            ? 'No rewards yet. When a friend completes '
                                'their first order, your Rs 100 reward '
                                'shows up here.'
                            : 'No rewards yet.',
                      );
                    }
                    return Column(
                      children: [
                        for (final payout in payouts)
                          _PayoutCard(payout: payout),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 20),
                Text(
                  'Your invites',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 10),
                StreamBuilder<List<ReferralInvite>>(
                  stream: service.watchMyReferralInvites(uid),
                  builder: (context, snap) {
                    if (snap.hasError && !snap.hasData) {
                      return errorStateFor(
                        snap.error!,
                        title: 'Could not load invites',
                        onRetry: _loadInfo,
                      );
                    }
                    if (snap.connectionState == ConnectionState.waiting &&
                        !snap.hasData) {
                      return const Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Center(child: CircularProgressIndicator()),
                      );
                    }
                    final invites = snap.data ?? const <ReferralInvite>[];
                    if (invites.isEmpty) {
                      return const _EmptyCard(
                        text: 'No invites yet. Share your code and '
                            'friends who join with it show up here.',
                      );
                    }
                    return Column(
                      children: [
                        for (final invite in invites)
                          _InviteTile(invite: invite),
                      ],
                    );
                  },
                ),
              ],
            ),
    );
  }
}

class _HeroCard extends StatelessWidget {
  final ReferralInfo? info;
  final bool loading;
  final Object? error;
  final bool rewardsPaused;
  final VoidCallback onRetry;
  final Future<void> Function(BuildContext, ReferralInfo) onShare;
  final ValueChanged<String> onCopyCode;
  final ValueChanged<String> onCopyLink;

  const _HeroCard({
    required this.info,
    required this.loading,
    required this.error,
    required this.rewardsPaused,
    required this.onRetry,
    required this.onShare,
    required this.onCopyCode,
    required this.onCopyLink,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: AppGradients.headerEspresso,
        borderRadius: BorderRadius.circular(24),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            rewardsPaused
                ? 'Referral rewards are paused'
                : 'Get Rs 100 on UPI when your friend completes '
                    'their first order',
            style: textTheme.titleLarge?.copyWith(color: Colors.white),
          ),
          const SizedBox(height: 8),
          Text(
            rewardsPaused
                ? 'Your code still works and invites are still '
                    'tracked, but no new rewards are being created '
                    'right now. Rewards you already earned stay '
                    'listed below.'
                : 'You earn Rs 100 for each of up to 10 friends who '
                    'complete their first order. Your friend also '
                    'gets Rs 100 for their first order. The order '
                    'must be delivered, the 72 hour support '
                    'window must close with no open report, and '
                    'the order must be at least Rs 500.',
            style: textTheme.bodyMedium?.copyWith(
              color: AppColors.onEspressoSecondary,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 16),
          if (loading)
            const Row(
              children: [
                SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                ),
                SizedBox(width: 12),
                Text(
                  'Loading your code...',
                  style: TextStyle(color: Colors.white),
                ),
              ],
            )
          else if (error != null)
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Could not load your referral code. Check your '
                  'connection and try again.',
                  style: textTheme.bodyMedium?.copyWith(color: Colors.white),
                ),
                const SizedBox(height: 10),
                TregaButton(
                  label: 'Try again',
                  secondary: true,
                  expanded: false,
                  onPressed: onRetry,
                ),
              ],
            )
          else if (info == null || info!.code.isEmpty)
            Text(
              'Your referral code is being set up. Pull back later '
              'and it will appear here.',
              style: textTheme.bodyMedium?.copyWith(color: Colors.white),
            )
          else ...[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Your code',
                          style: textTheme.bodySmall?.copyWith(
                            color: AppColors.textSecondary,
                          ),
                        ),
                        Semantics(
                          label: 'Referral code ${info!.code}',
                          child: Text(
                            info!.code,
                            style: textTheme.titleLarge?.copyWith(
                              letterSpacing: 2,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  TextButton(
                    onPressed: () => onCopyCode(info!.code),
                    child: const Text('Copy'),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Builder(
              builder: (shareContext) => TregaButton(
                label: 'Share invite link',
                accent: true,
                icon: PhosphorIconsRegular.shareNetwork,
                onPressed: () => onShare(shareContext, info!),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: Text(
                    info!.shareLink,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: textTheme.bodySmall?.copyWith(
                      color: AppColors.onEspressoSecondary,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => onCopyLink(info!.shareLink),
                  child: const Text(
                    'Copy link',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _HowItWorks extends StatelessWidget {
  final bool rewardsPaused;

  const _HowItWorks({required this.rewardsPaused});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    const steps = <String>[
      'Share your code or invite link with a friend.',
      'Your friend signs up with your code and places their '
          'first order of Rs 500 or more.',
      'After the order is delivered and the 72 hour support '
          'window closes with no open report, both of you earn '
          'Rs 100. You can earn for up to 10 friends; your '
          'friend earns their Rs 100 either way.',
      'Add your UPI ID on the reward below. Rewards are paid '
          'after admin verification.',
    ];
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        // NOTE: not const, Border.all has no const constructor.
        borderRadius: BorderRadius.circular(24),
        color: AppColors.surface,
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.soft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('How it works', style: textTheme.titleMedium),
          const SizedBox(height: 10),
          for (var i = 0; i < steps.length; i++)
            Padding(
              padding: EdgeInsets.only(bottom: i == steps.length - 1 ? 0 : 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 28,
                    height: 28,
                    alignment: Alignment.center,
                    decoration: const BoxDecoration(
                      color: AppColors.primarySoft,
                      shape: BoxShape.circle,
                    ),
                    child: Text(
                      '${i + 1}',
                      style: const TextStyle(
                        color: AppColors.primaryDark,
                        fontWeight: FontWeight.w800,
                        fontSize: 13,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      steps[i],
                      style: textTheme.bodyMedium?.copyWith(height: 1.5),
                    ),
                  ),
                ],
              ),
            ),
          const SizedBox(height: 10),
          Text(
            rewardsPaused
                ? 'While rewards are paused, new invites do not '
                    'create rewards. Existing rewards below are '
                    'not affected.'
                : 'One reward per friend, up to 10 friends '
                    '(Rs 1,000 in total). Referring yourself, or '
                    'using the same UPI ID for two people, does '
                    'not earn a reward. The 10-friend limit is '
                    'yours only: a friend who joins with your '
                    'code still gets their own Rs 100 for their '
                    'first completed order.',
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.textSecondary,
              height: 1.5,
            ),
          ),
        ],
      ),
    );
  }
}


/// Cap progress: rewards earned out of the referrer cap,
/// invites still in progress, and slots left.
///
/// Earned comes from `getReferralInfo` when the server sent
/// it, else from counting rewarded invites. The cap comes
/// from the callable, else the `referralRewardCap` flag.
/// Slots left subtracts in-progress invites, because each one
/// that completes takes a slot; the text says so plainly.
class _CapProgressCard extends ConsumerWidget {
  final ReferralInfo? info;
  final int capFallback;
  final bool rewardsPaused;

  const _CapProgressCard({
    required this.info,
    required this.capFallback,
    required this.rewardsPaused,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final uid = ref.watch(currentUidProvider);
    final cap = info?.rewardCap ?? capFallback;
    return StreamBuilder<List<ReferralInvite>>(
      stream: uid == null
          ? Stream<List<ReferralInvite>>.empty()
          : ref.watch(firestoreServiceProvider).watchMyReferralInvites(uid),
      builder: (context, snap) {
        final invites = snap.data ?? const <ReferralInvite>[];
        final rewardedCount = invites
            .where((i) => i.status == ReferralInviteStatus.rewarded)
            .length;
        final pendingCount = invites
            .where((i) =>
                i.status == ReferralInviteStatus.attributed ||
                i.status == ReferralInviteStatus.ordered,)
            .length;
        final earned = info?.rewardsEarned ?? rewardedCount;
        final atCap = earned >= cap;
        final slotsLeft = (cap - earned - pendingCount).clamp(0, cap);
        final textTheme = Theme.of(context).textTheme;
        return Container(
          padding: const EdgeInsets.all(18),
          decoration: BoxDecoration(
            // NOTE: not const, Border.all has no const constructor.
            borderRadius: BorderRadius.circular(24),
            color: AppColors.surface,
            border: Border.all(color: AppColors.divider),
            boxShadow: AppShadows.soft,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Your referral progress', style: textTheme.titleMedium),
              const SizedBox(height: 10),
              Semantics(
                label: '$earned of $cap referral rewards earned',
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: LinearProgressIndicator(
                    value: cap == 0 ? 0 : (earned / cap).clamp(0.0, 1.0),
                    minHeight: 10,
                    backgroundColor: AppColors.primarySoft,
                    valueColor:
                        const AlwaysStoppedAnimation<Color>(AppColors.primary),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                '$earned of $cap referral rewards earned',
                style: textTheme.bodyLarge?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              if (atCap)
                Text(
                  'You have reached the $cap referral reward '
                  'limit. Friends who join with your code still '
                  'get Rs 100 for their first completed order.',
                  style: textTheme.bodyMedium?.copyWith(height: 1.5),
                )
              else
                Text(
                  [
                    if (pendingCount > 0)
                      '$pendingCount ${pendingCount == 1 ? 'invite' : 'invites'} in progress',
                    '$slotsLeft reward ${slotsLeft == 1 ? 'slot' : 'slots'} left',
                    if (pendingCount > 0)
                      'In-progress invites take a slot when they complete',
                  ].join('. '),
                  style: textTheme.bodyMedium?.copyWith(
                    color: AppColors.textSecondary,
                    height: 1.5,
                  ),
                ),
              if (rewardsPaused && !atCap) ...[
                const SizedBox(height: 6),
                Text(
                  'Rewards are paused right now, so new invites '
                  'do not create rewards until the program '
                  'resumes.',
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.textSecondary,
                    height: 1.5,
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// Code entry for accounts that never attributed (for example a
/// returning user inside the first-login window). The server
/// decides; its answer renders here either way.
class _HaveACodeCard extends ConsumerStatefulWidget {
  final VoidCallback onApplied;

  const _HaveACodeCard({required this.onApplied});

  @override
  ConsumerState<_HaveACodeCard> createState() => _HaveACodeCardState();
}

class _HaveACodeCardState extends ConsumerState<_HaveACodeCard> {
  final _codeController = TextEditingController();
  bool _applying = false;
  String? _message;
  bool _applied = false;

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _apply() async {
    if (_applying) return;
    final code = _codeController.text.trim();
    if (code.isEmpty) {
      setState(() {
        _applied = false;
        _message = 'Enter the referral code first.';
      });
      return;
    }
    if (isDeviceOffline) {
      setState(() {
        _applied = false;
        _message = 'You are offline. Connect to the internet and '
            'tap Apply again.';
      });
      return;
    }
    setState(() {
      _applying = true;
      _message = null;
    });
    final result = await attemptReferralAttribution(
      ref.read(functionsServiceProvider),
      code,
    );
    if (!mounted) return;
    setState(() {
      _applying = false;
      _applied = result.applied;
      _message = result.message;
    });
    if (result.applied) widget.onApplied();
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        // NOTE: not const, Border.all has no const constructor.
        borderRadius: BorderRadius.circular(24),
        color: AppColors.surface,
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.soft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Have a referral code?', style: textTheme.titleMedium),
          const SizedBox(height: 6),
          Text(
            'A code can be applied once, soon after signup. If '
            'your window has closed, the result below says so '
            'plainly.',
            style: textTheme.bodySmall?.copyWith(
              color: AppColors.textSecondary,
              height: 1.5,
            ),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: TextField(
                  controller: _codeController,
                  textCapitalization: TextCapitalization.characters,
                  decoration: const InputDecoration(
                    labelText: 'Referral code',
                    hintText: 'e.g. TREGA100',
                  ),
                ),
              ),
              const SizedBox(width: 10),
              ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 52),
                child: TregaButton(
                  label: _applying ? 'Applying...' : 'Apply',
                  expanded: false,
                  onPressed: _applying ? null : _apply,
                ),
              ),
            ],
          ),
          if (_message != null) ...[
            const SizedBox(height: 12),
            Text(
              _message!,
              style: textTheme.bodyMedium?.copyWith(
                color: _applied ? AppColors.success : AppColors.error,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _PayoutCard extends ConsumerStatefulWidget {
  final ReferralPayout payout;

  const _PayoutCard({required this.payout});

  @override
  ConsumerState<_PayoutCard> createState() => _PayoutCardState();
}

class _PayoutCardState extends ConsumerState<_PayoutCard> {
  final _upiController = TextEditingController();
  bool _saveForReuse = false;
  bool _submitting = false;
  String? _error;
  String? _upiError;

  @override
  void initState() {
    super.initState();
    _prefillSavedUpi();
  }

  @override
  void dispose() {
    _upiController.dispose();
    super.dispose();
  }

  /// Prefills a UPI ID the user saved earlier (seller payout
  /// doc), so collecting a reward is one tap. The consent
  /// checkbox still governs saving a new one.
  Future<void> _prefillSavedUpi() async {
    final uid = ref.read(currentUidProvider);
    if (uid == null) return;
    try {
      final saved =
          await ref.read(firestoreServiceProvider).getPayoutUpi(uid);
      if (!mounted || saved == null || saved.isEmpty) return;
      if (_upiController.text.isEmpty) {
        setState(() => _upiController.text = saved);
      }
    } catch (_) {
      // Prefill is a convenience; the field stays editable.
    }
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final upi = _upiController.text.trim();
    if (!isPlausibleUpiId(upi)) {
      setState(() {
        _upiError = 'Enter a valid UPI ID, like yourname@okbank.';
        _error = null;
      });
      return;
    }
    if (isDeviceOffline) {
      setState(() {
        _upiError = null;
        _error = 'You are offline. Connect to the internet and '
            'tap again. Your UPI ID stays in the field.';
      });
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
      _upiError = null;
    });
    try {
      await ref.read(functionsServiceProvider).submitPayoutUpi(
            payoutId: widget.payout.id,
            upiId: upi,
            saveForReuse: _saveForReuse,
          );
      if (!mounted) return;
      setState(() => _submitting = false);
      await showTregaToast(
        context,
        'UPI ID saved. Your reward is paid after admin verification.',
        title: 'Reward ready',
        kind: TregaToastKind.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = isNetworkError(e)
            ? 'You are offline. Connect to the internet and tap '
                'again. Your UPI ID stays in the field.'
            : functionsErrorMessage(
                e,
                fallback: 'Could not save your UPI ID. Try again.',
              );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final payout = widget.payout;
    final textTheme = Theme.of(context).textTheme;
    final (chipBg, chipFg) = switch (payout.status) {
      ReferralPayoutStatus.paid => (AppColors.success, AppColors.success),
      ReferralPayoutStatus.rejected => (AppColors.error, AppColors.error),
      ReferralPayoutStatus.ready => (AppColors.info, AppColors.info),
      _ => (AppColors.accent, AppColors.textPrimary),
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        // NOTE: not const, Border.all has no const constructor.
        borderRadius: BorderRadius.circular(24),
        color: AppColors.surface,
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.soft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                formatINR(payout.amount),
                style: textTheme.titleMedium?.copyWith(
                  color: AppColors.primary,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(width: 10),
              StatusChip(
                label: ReferralPayoutStatus.labelFor(payout.status),
                background: chipBg,
                foreground: chipFg,
              ),
              const Spacer(),
              if (payout.createdAt != null)
                Text(
                  timeAgo(payout.createdAt!),
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          ..._statusBody(context, payout),
        ],
      ),
    );
  }

  List<Widget> _statusBody(BuildContext context, ReferralPayout payout) {
    final textTheme = Theme.of(context).textTheme;
    switch (payout.status) {
      case ReferralPayoutStatus.paid:
        return [
          Text(
            payout.paidAt == null
                ? 'Paid to your UPI.'
                : 'Paid to your UPI on ${formatDayTime(payout.paidAt!)}.',
            style: textTheme.bodyMedium,
          ),
          if (payout.utr != null && payout.utr!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              'Bank reference (UTR): ${payout.utr}',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ];
      case ReferralPayoutStatus.rejected:
        return [
          Text(
            payout.rejectReason?.isNotEmpty == true
                ? 'Not approved: ${payout.rejectReason}'
                : 'This reward was not approved. Write to support '
                    'from Help and Support if you think this is wrong.',
            style: textTheme.bodyMedium?.copyWith(color: AppColors.error),
          ),
        ];
      case ReferralPayoutStatus.ready:
        return [
          Text(
            'Your UPI ID is with the team. This reward is paid '
            'after admin verification.',
            style: textTheme.bodyMedium,
          ),
          if (payout.upiId != null && payout.upiId!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              'Paying to ${payout.upiId}',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ];
      default:
        return [
          Text(
            'Add your UPI ID to receive your Rs 100.',
            style: textTheme.bodyMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _upiController,
            keyboardType: TextInputType.emailAddress,
            autocorrect: false,
            decoration: InputDecoration(
              labelText: 'UPI ID',
              hintText: 'yourname@okbank',
              errorText: _upiError,
            ),
            onChanged: (_) {
              if (_upiError != null) setState(() => _upiError = null);
            },
          ),
          Semantics(
            label: 'Save this UPI ID for future payouts',
            child: CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: _saveForReuse,
              onChanged: _submitting
                  ? null
                  : (v) => setState(() => _saveForReuse = v ?? false),
              title: const Text('Save this UPI ID for future payouts'),
              subtitle: const Text(
                'Stored privately on your account and reused for '
                'your payouts. Only you and the Trega payout team '
                'can see it. Untick to use it for this reward only.',
              ),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: textTheme.bodyMedium?.copyWith(color: AppColors.error),
            ),
          ],
          const SizedBox(height: 10),
          TregaButton(
            label: _submitting ? 'Saving...' : 'Save UPI ID',
            onPressed: _submitting ? null : _submit,
          ),
        ];
    }
  }
}

class _InviteTile extends StatelessWidget {
  final ReferralInvite invite;

  const _InviteTile({required this.invite});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final (chipBg, chipFg) = switch (invite.status) {
      ReferralInviteStatus.rewarded => (AppColors.success, AppColors.success),
      ReferralInviteStatus.blocked => (AppColors.error, AppColors.error),
      ReferralInviteStatus.ordered => (AppColors.info, AppColors.info),
      _ => (AppColors.accent, AppColors.textPrimary),
    };
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        // NOTE: not const, Border.all has no const constructor.
        borderRadius: BorderRadius.circular(24),
        color: AppColors.surface,
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.soft,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StatusChip(
                label: ReferralInviteStatus.labelFor(invite.status),
                background: chipBg,
                foreground: chipFg,
              ),
              const Spacer(),
              if (invite.createdAt != null)
                Text(
                  timeAgo(invite.createdAt!),
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.textSecondary,
                  ),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            invite.status == ReferralInviteStatus.blocked &&
                    invite.blockReason?.isNotEmpty == true
                ? 'Not eligible: ${invite.blockReason}'
                : ReferralInviteStatus.detailFor(invite.status),
            style: textTheme.bodyMedium?.copyWith(height: 1.45),
          ),
        ],
      ),
    );
  }
}

class _EmptyCard extends StatelessWidget {
  final String text;

  const _EmptyCard({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        // NOTE: not const, Border.all has no const constructor.
        borderRadius: BorderRadius.circular(24),
        color: AppColors.surface,
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.soft,
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: AppColors.textSecondary,
              height: 1.5,
            ),
      ),
    );
  }
}
