import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../auth/screens/phone_auth_screen.dart';
import '../../support/screens/support_new_ticket_screen.dart';
import '../../support/screens/support_tickets_screen.dart';

import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/trega_toast.dart';

/// Help centre: how Trega works, section by section, plus
/// in-app support tickets (email stays as a fallback).
///
/// Support inbox, matches the Contact page (contact@trega.in).
///
/// [focusSafety] opens with the safety explainer first (the
/// "How Trega keeps you safe" entry from listing pages and
/// Profile). [focusOffers] opens with the offers section first
/// (the seller checklist step). The named route builds the plain
/// screen; focused opens push this widget directly.
class HelpScreen extends ConsumerWidget {
  static const String routeName = '/profile/help';

  static const _supportEmail = 'contact@trega.in';

  final bool focusSafety;
  final bool focusOffers;

  const HelpScreen({
    super.key,
    this.focusSafety = false,
    this.focusOffers = false,
  });

  Future<void> _emailSupport(BuildContext context) async {
    final uri = Uri(
      scheme: 'mailto',
      path: _supportEmail,
      queryParameters: const {'subject': 'Trega support request'},
    );
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    } else if (context.mounted) {
      await showTregaToast(
        context,
        'Write to $_supportEmail, we reply within a day.',
        title: 'Contact support',
        kind: TregaToastKind.info,
      );
    }
  }

  /// Support tickets need an account (the thread is tied to
  /// the user). Signed-out taps explain and route to sign-in
  /// instead of failing silently.
  Future<void> _openSupport(BuildContext context, WidgetRef ref) async {
    if (ref.read(currentUidProvider) == null) {
      await showTregaToast(
        context,
        'Sign in first, then your support conversation stays '
        'with your account.',
        title: 'Sign in needed',
        kind: TregaToastKind.info,
      );
      if (!context.mounted) return;
      await Navigator.of(context).pushNamed(PhoneAuthScreen.routeName);
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SupportNewTicketScreen(),
      ),
    );
  }

  Future<void> _openTickets(BuildContext context, WidgetRef ref) async {
    if (ref.read(currentUidProvider) == null) {
      await showTregaToast(
        context,
        'Sign in first to see your support tickets.',
        title: 'Sign in needed',
        kind: TregaToastKind.info,
      );
      if (!context.mounted) return;
      await Navigator.of(context).pushNamed(PhoneAuthScreen.routeName);
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SupportTicketsScreen(),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final textTheme = Theme.of(context).textTheme;
    final sections = <Widget>[
      const _SectionLabel('How offers work'),
      const _FaqTile(
        index: 0,
        question: 'How do offers work?',
        answer:
            'There is no chat on Trega. On a listing, tap Make an Offer and enter your price. '
            'The seller can accept or reject it. If your offer is accepted, you get 24 hours to '
            'complete payment from the listing page. If it is rejected, you can offer again.',
      ),
      const _FaqTile(
        index: 1,
        question: 'Can I buy at the listed price directly?',
        answer:
            'Every sale starts with an offer, even at the asking price. Make an offer at the '
            'listed price and the seller accepts it, then you check out at that price. This keeps '
            'every deal recorded and protected.',
      ),
      const _FaqTile(
        index: 2,
        question: 'What happens after my offer is accepted?',
        answer:
            'The item is reserved for you. Open the listing and tap Buy Now at your accepted '
            'price, add your delivery address, and pay. If the payment window runs out, the '
            'reservation ends and the listing opens to other buyers again.',
      ),
      const _SectionLabel('Payments and safety'),
      const _FaqTile(
        index: 3,
        question: 'How do I pay?',
        answer:
            'Payment happens inside the app at checkout, through our payment partner. Never pay '
            'a seller directly by UPI, bank transfer or cash outside Trega. Payments made outside '
            'the app have no protection and no refund path.',
      ),
      const _FaqTile(
        index: 4,
        question: 'When does the seller get paid?',
        answer:
            'Your payment is released to the seller only after the delivery support window ends. '
            'That window runs for 72 hours after delivery. If you report a problem in that time, '
            'the payout stays frozen until our team resolves the report.',
      ),
      const _FaqTile(
        index: 5,
        question: 'Why is there no chat?',
        answer:
            'Chat is where most marketplace scams start: fake payment screenshots, links that '
            'steal money, pressure to pay outside the app. Offers keep the whole deal inside '
            'Trega, priced, recorded and protected.',
      ),
      const _SectionLabel('Shipping and delivery'),
      const _FaqTile(
        index: 6,
        question: 'How does delivery work?',
        answer:
            'After you pay, the seller packs the item and a courier booked through Trega collects '
            'it from the seller. You can follow every step, from pickup to delivery, on the order '
            'tracking screen.',
      ),
      const _FaqTile(
        index: 7,
        question: 'What is Trega Express?',
        answer:
            'In Express cities, orders where the buyer and seller are in the same city arrive the '
            'next day when placed before the daily cutoff. The listing page and checkout show '
            'Express only when your order qualifies.',
      ),
      const _FaqTile(
        index: 8,
        question: 'What should I do when my order arrives?',
        answer:
            'Check the item against the listing photos and video, and match the serial or IMEI '
            'shown on the listing where one is listed. Then confirm delivery on the tracking '
            'screen. If anything is wrong, report it from the same screen within 72 hours.',
      ),
      const _SectionLabel('Disputes and refunds'),
      const _FaqTile(
        index: 9,
        question: 'The item is not as described. What do I do?',
        answer:
            'Open the order tracking screen and report the problem within 72 hours of delivery. '
            'Describe what is wrong and add photos if you can. The seller payout stays frozen '
            'while our team reviews your report.',
      ),
      const _FaqTile(
        index: 10,
        question: 'How do refunds work?',
        answer:
            'If a report is decided in your favour, the refund goes back to your original payment '
            'method. If it is decided in the seller favour, the payout is released to the seller. '
            'Either way, both sides are notified of the decision.',
      ),
      const _FaqTile(
        index: 11,
        question: 'What if my order never arrives?',
        answer:
            'Track it from the order screen first. If tracking shows no movement or the courier '
            'marks it delivered and nothing arrived, report it from the tracking screen or write '
            'to support below. Do not confirm delivery for an item you have not received.',
      ),
      const _SectionLabel('Selling and KYC'),
      const _FaqTile(
        index: 12,
        question: 'Who needs KYC?',
        answer:
            'Every seller on Trega is KYC verified with Aadhaar OTP before selling. Buyers do not '
            'need KYC; phone sign-in is enough to make offers and buy.',
      ),
      const _FaqTile(
        index: 13,
        question: 'How does selling work?',
        answer:
            'Verify KYC, add your pickup location, then list your item with camera photos and a '
            'short video of the actual item. Some listings are checked by our team before they go '
            'live, for example when photos look copied or the price is far below similar items. '
            'My Listings shows the review status in plain words.',
      ),
      const _FaqTile(
        index: 14,
        question: 'Is my address visible to buyers?',
        answer:
            'Never. Your pickup address is visible only to you and the Trega team, and is used '
            'solely to collect sold items. Buyers see the city and an approximate distance.',
      ),
      const _FaqTile(
        index: 15,
        question: 'When do I get paid as a seller?',
        answer:
            'Your payout is released after the buyer delivery support window ends, 72 hours after '
            'delivery, as long as no report is open. It goes to your registered UPI. You get a '
            'notification when it becomes payable and when it is paid.',
      ),
      const _FaqTile(
        index: 16,
        question: 'Is my Aadhaar data safe?',
        answer:
            'Aadhaar OTP verification happens directly with our verification partner. Trega never '
            'stores your Aadhaar number. We keep only the verification result needed to mark you '
            'as a verified seller.',
      ),
      const _SectionLabel('Safety tips'),
      const _FaqTile(
        index: 17,
        question: 'How do I stay safe on Trega?',
        answer:
            'Pay only inside the app. Never share an OTP with anyone, including someone claiming '
            'to be from Trega. Check the item, its serial or IMEI, and the listing video when '
            'your order arrives, and report problems within 72 hours of delivery.',
      ),
      const _FaqTile(
        index: 18,
        question: 'A listing looks fake. What should I do?',
        answer:
            'Tap the flag on the listing page and report it. Our team reviews reported listings '
            'and removes ones that break the rules. Do not make an offer on a listing you do not '
            'trust.',
      ),
    ];

    return TregaScaffold(
      appBar: TregaAppBar(
        title: Text(
          focusSafety ? 'How Trega keeps you safe' : 'Help & Support',
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
        children: [
          // Header
          Container(
            margin: const EdgeInsets.only(bottom: 20),
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(24),
              gradient: AppGradients.headerEspresso,
              boxShadow: AppShadows.card,
            ),
            child: Row(
              children: [
                Container(
                  width: 52,
                  height: 52,
                  alignment: Alignment.center,
                  decoration: const BoxDecoration(
                    color: AppColors.accent,
                    shape: BoxShape.circle,
                  ),
                  child: const Icon(
                    PhosphorIconsRegular.headset,
                    color: AppColors.espresso,
                    size: 28,
                  ),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        focusSafety
                            ? 'Buying and selling, protected'
                            : 'How can we help?',
                        style: textTheme.titleMedium?.copyWith(
                          color: Colors.white,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        focusSafety
                            ? 'The checks that run on every Trega deal, in plain words.'
                            : 'Answers to the most common questions about buying and selling on Trega.',
                        style: textTheme.bodySmall?.copyWith(
                          height: 1.45,
                          color: AppColors.onEspressoSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (focusSafety) ...[
            const SafetyExplainerSection(),
            const SizedBox(height: 8),
          ],
          if (focusOffers) ...[
            const _SectionLabel('Start here: offers'),
            const _FaqTile(
              index: 0,
              question: 'How do offers work?',
              answer:
                  'There is no chat on Trega. Buyers make offers on your listing and you accept or '
                  'reject each one from Bids and Offers. Accepting reserves the item for that buyer, '
                  'who then has 24 hours to pay. You are notified at every step.',
            ),
          ],
          ...sections,
          const SizedBox(height: 8),
          // In-app support: the primary path. Replies land in
          // the ticket thread and notify the user.
          Container(
            decoration: BoxDecoration(
              // NOTE: not const, Border.all has no const constructor.
              borderRadius: BorderRadius.circular(24),
              color: AppColors.surface,
              border: Border.all(color: AppColors.divider),
              boxShadow: AppShadows.soft,
            ),
            child: ListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              leading: Container(
                width: 48,
                height: 48,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: AppColors.primary,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: const Icon(PhosphorIconsRegular.headset,
                    color: Colors.white, size: 24),
              ),
              title: Text(
                'Contact support',
                style: textTheme.titleSmall,
              ),
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  'Message the Trega team in the app. We reply '
                  'inside your ticket.',
                  style: textTheme.bodySmall,
                ),
              ),
              trailing: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: AppColors.primarySoft,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  'Message us',
                  style: textTheme.labelSmall?.copyWith(
                    color: AppColors.primaryDark,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              onTap: () => _openSupport(context, ref),
            ),
          ),
          const SizedBox(height: 10),
          Container(
            decoration: BoxDecoration(
              // NOTE: not const, Border.all has no const constructor.
              borderRadius: BorderRadius.circular(24),
              color: AppColors.surface,
              border: Border.all(color: AppColors.divider),
              boxShadow: AppShadows.soft,
            ),
            child: ListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              leading: Container(
                width: 48,
                height: 48,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: AppColors.primarySoft,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: const Icon(PhosphorIconsRegular.envelope,
                    color: AppColors.primary, size: 24),
              ),
              title: Text(
                'My support tickets',
                style: textTheme.titleSmall,
              ),
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  'See replies and continue a conversation.',
                  style: textTheme.bodySmall,
                ),
              ),
              trailing: const Icon(
                PhosphorIconsRegular.caretRight,
                color: AppColors.textSecondary,
              ),
              onTap: () => _openTickets(context, ref),
            ),
          ),
          const SizedBox(height: 10),
          // Email fallback card
          Container(
            decoration: BoxDecoration(
              // NOTE: not const, Border.all has no const constructor.
              borderRadius: BorderRadius.circular(24),
              color: AppColors.surface,
              border: Border.all(color: AppColors.divider),
              boxShadow: AppShadows.soft,
            ),
            child: ListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
              leading: Container(
                width: 48,
                height: 48,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: AppColors.primary,
                  borderRadius: BorderRadius.circular(16),
                ),
                child: const Icon(PhosphorIconsRegular.envelope,
                    color: Colors.white, size: 24),
              ),
              title: Text(
                'Still need help?',
                style: textTheme.titleSmall,
              ),
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  'Write to $HelpScreen._supportEmail, we reply within a day.',
                  style: textTheme.bodySmall,
                ),
              ),
              trailing: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                decoration: BoxDecoration(
                  color: AppColors.primarySoft,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  'Email us',
                  style: textTheme.labelSmall?.copyWith(
                    color: AppColors.primaryDark,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              onTap: () => _emailSupport(context),
            ),
          ),
        ],
      ),
    );
  }
}

/// The trust explainer: the four protections behind every deal,
/// in plain language. Reused by the focused help open from
/// listing pages and Profile.
class SafetyExplainerSection extends StatelessWidget {
  const SafetyExplainerSection({super.key});

  /// Support tickets need an account (the thread is tied to
  /// the user). Signed-out taps explain and route to sign-in
  /// instead of failing silently.
  Future<void> _openSupport(BuildContext context, WidgetRef ref) async {
    if (ref.read(currentUidProvider) == null) {
      await showTregaToast(
        context,
        'Sign in first, then your support conversation stays '
        'with your account.',
        title: 'Sign in needed',
        kind: TregaToastKind.info,
      );
      if (!context.mounted) return;
      await Navigator.of(context).pushNamed(PhoneAuthScreen.routeName);
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SupportNewTicketScreen(),
      ),
    );
  }

  Future<void> _openTickets(BuildContext context, WidgetRef ref) async {
    if (ref.read(currentUidProvider) == null) {
      await showTregaToast(
        context,
        'Sign in first to see your support tickets.',
        title: 'Sign in needed',
        kind: TregaToastKind.info,
      );
      if (!context.mounted) return;
      await Navigator.of(context).pushNamed(PhoneAuthScreen.routeName);
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SupportTicketsScreen(),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final textTheme = Theme.of(context).textTheme;
    const points = <(IconData, String, String)>[
      (
        PhosphorIconsRegular.sealCheck,
        'Every seller is KYC verified',
        'Sellers verify their identity with Aadhaar OTP before they can list anything. '
            'Buyers do not need KYC.',
      ),
      (
        PhosphorIconsRegular.wallet,
        'Payment is released after delivery',
        'Your payment is released to the seller only after the delivery support window ends, '
            '72 hours after delivery. Report a problem in that time and the payout stays frozen '
            'until our team decides.',
      ),
      (
        PhosphorIconsRegular.handshake,
        'No chat, offers only',
        'Deals happen through offers inside the app, priced and recorded. Nobody can push you '
            'to pay outside Trega, which is where most marketplace scams happen.',
      ),
      (
        PhosphorIconsRegular.shieldCheck,
        'A clear dispute path',
        'If the item is not as described, report it from the order tracking screen within '
            '72 hours of delivery. If the report is decided in your favour, you are refunded to '
            'your original payment method.',
      ),
      (
        PhosphorIconsRegular.warningCircle,
        'Never pay outside the app',
        'If anyone asks you to pay by UPI, bank transfer or cash outside Trega, do not. That '
            'payment has no protection. Pay only at Trega checkout, and never share an OTP.',
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < points.length; i++)
          Entrance(
            index: i,
            child: Container(
              margin: const EdgeInsets.only(bottom: 10),
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                // NOTE: not const, Border.all has no const constructor.
                borderRadius: BorderRadius.circular(24),
                color: AppColors.surface,
                border: Border.all(color: AppColors.divider),
                boxShadow: AppShadows.soft,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 44,
                    height: 44,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: AppColors.primarySoft,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Icon(points[i].$1, color: AppColors.primary),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(points[i].$2, style: textTheme.titleSmall),
                        const SizedBox(height: 4),
                        Text(
                          points[i].$3,
                          style: textTheme.bodyMedium?.copyWith(
                            color: AppColors.textSecondary,
                            height: 1.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String label;

  const _SectionLabel(this.label);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 8, 4, 10),
      child: Text(
        label.toUpperCase(),
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              letterSpacing: 1.2,
              fontWeight: FontWeight.w700,
              color: AppColors.primary,
            ),
      ),
    );
  }
}

class _FaqTile extends StatelessWidget {
  final String question;
  final String answer;

  final int index;

  const _FaqTile(
      {required this.question, required this.answer, this.index = 0});

  /// Support tickets need an account (the thread is tied to
  /// the user). Signed-out taps explain and route to sign-in
  /// instead of failing silently.
  Future<void> _openSupport(BuildContext context, WidgetRef ref) async {
    if (ref.read(currentUidProvider) == null) {
      await showTregaToast(
        context,
        'Sign in first, then your support conversation stays '
        'with your account.',
        title: 'Sign in needed',
        kind: TregaToastKind.info,
      );
      if (!context.mounted) return;
      await Navigator.of(context).pushNamed(PhoneAuthScreen.routeName);
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SupportNewTicketScreen(),
      ),
    );
  }

  Future<void> _openTickets(BuildContext context, WidgetRef ref) async {
    if (ref.read(currentUidProvider) == null) {
      await showTregaToast(
        context,
        'Sign in first to see your support tickets.',
        title: 'Sign in needed',
        kind: TregaToastKind.info,
      );
      if (!context.mounted) return;
      await Navigator.of(context).pushNamed(PhoneAuthScreen.routeName);
      return;
    }
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const SupportTicketsScreen(),
      ),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final textTheme = Theme.of(context).textTheme;
    return Entrance(
      index: index,
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        decoration: BoxDecoration(
          // NOTE: not const, Border.all has no const constructor.
          borderRadius: BorderRadius.circular(24),
          color: AppColors.surface,
          border: Border.all(color: AppColors.divider),
          boxShadow: AppShadows.soft,
        ),
        // ExpansionTile draws hairline dividers above/below its children,
        // hide them so they don't double up with the container border.
        child: Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            tilePadding:
                const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            childrenPadding:
                const EdgeInsets.fromLTRB(16, 0, 16, 16),
            iconColor: AppColors.primary,
            collapsedIconColor: AppColors.textSecondary,
            title: Text(question, style: textTheme.titleSmall),
            children: [
              Text(
                answer,
                style: textTheme.bodyMedium?.copyWith(
                  color: AppColors.textSecondary,
                  height: 1.55,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
