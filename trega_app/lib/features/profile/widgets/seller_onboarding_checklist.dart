import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/models/listing.dart';
import '../../../core/models/saved_address.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/theme/app_shadows.dart';
import '../../sell/screens/sell_flow_screen.dart';
import '../screens/help_screen.dart';
import '../screens/saved_addresses_screen.dart';

/// Seller onboarding checklist, shown on Profile after KYC
/// verification until every step is done or the seller dismisses it.
///
/// Completion comes from real state where it is cheap to know:
/// a saved pickup address, at least one listing. The offers step
/// completes when the seller opens the offers help once. Dismissal
/// and the offers step persist on-device in shared_preferences.
class SellerOnboardingChecklist extends ConsumerStatefulWidget {
  final String uid;

  const SellerOnboardingChecklist({super.key, required this.uid});

  @override
  ConsumerState<SellerOnboardingChecklist> createState() =>
      _SellerOnboardingChecklistState();
}

class _SellerOnboardingChecklistState
    extends ConsumerState<SellerOnboardingChecklist>
    with AutomaticKeepAliveClientMixin {
  static const _dismissedKey = 'trega_seller_checklist_dismissed_v1';
  static const _offersSeenKey = 'trega_seller_offers_help_seen_v1';

  bool _loaded = false;
  bool _dismissed = false;
  bool _offersSeen = false;

  // Streams are created once, never in build. A fresh stream
  // instance per rebuild resubscribes both builders, and a
  // remount after scrolling starts from empty snapshots, which
  // this card used to read as "no steps done" and flash the
  // full card for a frame before real data hid it again. That
  // one frame height change above the ratings section is the
  // Profile scroll flicker.
  late final Stream<List<SavedAddress>> _addressStream;
  late final Stream<List<Listing>> _listingStream;

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    final service = ref.read(firestoreServiceProvider);
    _addressStream = service.watchSavedAddresses(widget.uid);
    _listingStream = service.watchSellerListings(widget.uid);
    _loadPrefs();
  }

  Future<void> _loadPrefs() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      setState(() {
        _dismissed = prefs.getBool(_dismissedKey) ?? false;
        _offersSeen = prefs.getBool(_offersSeenKey) ?? false;
        _loaded = true;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loaded = true);
    }
  }

  Future<void> _dismiss() async {
    setState(() => _dismissed = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_dismissedKey, true);
    } catch (_) {
      // The card hides for this session regardless.
    }
  }

  Future<void> _openOffersHelp() async {
    setState(() => _offersSeen = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_offersSeenKey, true);
    } catch (_) {
      // The step still reads done for this session.
    }
    if (!mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const HelpScreen(focusOffers: true),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    if (!_loaded || _dismissed) return const SizedBox.shrink();
    return StreamBuilder<List<SavedAddress>>(
      stream: _addressStream,
      builder: (context, addressSnap) {
        return StreamBuilder<List<Listing>>(
          stream: _listingStream,
          builder: (context, listingSnap) {
            // The card renders only when real data says a step
            // remains. A waiting or errored snapshot renders
            // nothing, so a remount can never flash the card
            // over settled content below it.
            if (!addressSnap.hasData || !listingSnap.hasData) {
              return const SizedBox.shrink();
            }
            final hasAddress = addressSnap.data!.isNotEmpty;
            final hasListing = listingSnap.data!.isNotEmpty;
            final stepsDone =
                (hasAddress ? 1 : 0) + (hasListing ? 1 : 0) + (_offersSeen ? 1 : 0);
            if (stepsDone == 3) return const SizedBox.shrink();
            final textTheme = Theme.of(context).textTheme;
            return Container(
              margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                gradient: AppGradients.headerEspresso,
                borderRadius: BorderRadius.circular(24),
                boxShadow: AppShadows.soft,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'You are verified. Start selling',
                          style: textTheme.titleMedium?.copyWith(
                            color: Colors.white,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: 'Dismiss checklist',
                        icon: const Icon(
                          PhosphorIconsRegular.x,
                          color: AppColors.onEspressoSecondary,
                          size: 18,
                        ),
                        onPressed: _dismiss,
                      ),
                    ],
                  ),
                  Text(
                    '$stepsDone of 3 done',
                    style: textTheme.bodySmall?.copyWith(
                      color: AppColors.onEspressoSecondary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  _StepRow(
                    done: hasAddress,
                    title: 'Add your pickup location',
                    subtitle:
                        'Capture it with GPS so buyers see an honest distance.',
                    onTap: () => Navigator.of(context)
                        .pushNamed(SavedAddressesScreen.routeName),
                  ),
                  _StepRow(
                    done: hasListing,
                    title: 'List your first item with a video',
                    subtitle:
                        'A short video of the actual item builds buyer trust.',
                    onTap: () => Navigator.of(context)
                        .pushNamed(SellFlowScreen.routeName),
                  ),
                  _StepRow(
                    done: _offersSeen,
                    title: 'Understand offers',
                    subtitle:
                        'Buyers make offers, you accept or reject. No chat.',
                    onTap: _openOffersHelp,
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

class _StepRow extends StatelessWidget {
  final bool done;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  const _StepRow({
    required this.done,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return InkWell(
      borderRadius: BorderRadius.circular(16),
      onTap: done ? null : onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              done
                  ? PhosphorIconsRegular.checkCircle
                  : PhosphorIconsRegular.plusCircle,
              size: 22,
              color: done
                  ? AppColors.accent
                  : AppColors.onEspressoSecondary,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: textTheme.bodyMedium?.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      decoration:
                          done ? TextDecoration.lineThrough : null,
                    ),
                  ),
                  Text(
                    subtitle,
                    style: textTheme.bodySmall?.copyWith(
                      color: AppColors.onEspressoSecondary,
                    ),
                  ),
                ],
              ),
            ),
            if (!done)
              const Icon(
                PhosphorIconsRegular.caretRight,
                size: 16,
                color: AppColors.onEspressoSecondary,
              ),
          ],
        ),
      ),
    );
  }
}
