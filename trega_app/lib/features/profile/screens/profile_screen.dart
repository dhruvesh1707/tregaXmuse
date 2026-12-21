import 'package:flutter/material.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:skeletonizer/skeletonizer.dart';
import 'package:image_cropper/image_cropper.dart';
import 'package:image_picker/image_picker.dart';

import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/firestore_service.dart';
import '../../../core/models/kyc_verification.dart';
import '../../../core/models/user.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/widgets/glass_sheet.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/photo_viewer.dart';
import '../../../core/widgets/rating_stars.dart';
import '../../../core/widgets/trega_toast.dart';
import '../../../core/widgets/trega_network_image.dart';
import '../../auth/screens/phone_auth_screen.dart';
import '../../bids/screens/bids_offers_screen.dart';
import '../../orders/screens/orders_screen.dart';
import '../../wishlist/screens/wishlist_screen.dart';
import '../widgets/seller_onboarding_checklist.dart';
import 'help_screen.dart';
import 'referral_screen.dart';
import '../../support/screens/support_tickets_screen.dart';
import '../../../core/models/support_ticket.dart';
import 'legal/legal_page_screen.dart';
import 'kyc_screen.dart';
import 'my_listings_screen.dart';
import 'my_ratings_screen.dart';
import 'saved_searches_screen.dart';
import 'settings_screen.dart';

/// Account hub: profile, verification status, listings, orders, settings.
///
/// Streams `users/{uid}` and `kycVerifications/{uid}` from Firestore.
class ProfileScreen extends ConsumerStatefulWidget {
  static const String routeName = '/profile';

  const ProfileScreen({super.key});

  @override
  ConsumerState<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends ConsumerState<ProfileScreen> {
  /// Bumped on retry so the profile streams resubscribe.
  int _streamNonce = 0;

  // Profile streams are created once per uid and retry nonce,
  // never in build. watchUser and watchKyc return a fresh
  // snapshots stream per call; handing StreamBuilder a new
  // instance on every rebuild resubscribes the whole profile,
  // and the ratings preview below flashes its skeleton on each
  // cycle, which reads as flicker from the ratings section.
  Stream<AppUser?>? _userStream;
  Stream<KycVerification>? _kycStream;
  Stream<List<SupportTicket>>? _ticketsStream;
  String? _streamsUid;
  int _streamsNonce = -1;

  void _ensureStreams(String uid, FirestoreService service) {
    if (_streamsUid == uid && _streamsNonce == _streamNonce) return;
    _streamsUid = uid;
    _streamsNonce = _streamNonce;
    _userStream = service.watchUser(uid);
    _kycStream = service.watchKyc(uid);
    _ticketsStream = service.watchMySupportTickets(uid);
  }

  Stream<List<SupportTicket>> _ticketsStreamFor(
    String uid,
    FirestoreService service,
  ) {
    _ensureStreams(uid, service);
    return _ticketsStream!;
  }

  Stream<AppUser?> _userStreamFor(String uid, FirestoreService service) {
    _ensureStreams(uid, service);
    return _userStream!;
  }

  Stream<KycVerification> _kycStreamFor(
    String uid,
    FirestoreService service,
  ) {
    _ensureStreams(uid, service);
    return _kycStream!;
  }

  Future<void> _logout(BuildContext context, WidgetRef ref) async {
    await ref.read(authServiceProvider).signOut();
    if (context.mounted) {
      Navigator.of(context).pushNamedAndRemoveUntil(
        PhoneAuthScreen.routeName,
        (_) => false,
      );
    }
  }


  @override
  Widget build(BuildContext context) {
    final uid = ref.watch(currentUidProvider);
    final service = ref.watch(firestoreServiceProvider);

    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('Profile')),
      body: uid == null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      'You are not signed in.',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 16),
                    ElevatedButton(
                      onPressed: () => Navigator.of(context)
                          .pushNamed(PhoneAuthScreen.routeName),
                      child: const Text('Sign in'),
                    ),
                  ],
                ),
              ),
            )
          : StreamBuilder<AppUser?>(
              key: ValueKey('user-$_streamNonce'),
              stream: _userStreamFor(uid, service),
              builder: (context, userSnap) {
                if (userSnap.hasError && userSnap.data == null) {
                  return errorStateFor(
                    userSnap.error!,
                    title: 'Couldn\'t load your profile',
                    onRetry: () => setState(() => _streamNonce++),
                  );
                }
                final user = userSnap.data;
                // While the profile loads, shimmer the real header layout
                // instead of a spinner, data just fades in when ready.
                final profileLoading =
                    userSnap.connectionState ==
                            ConnectionState.waiting &&
                        user == null;
                return StreamBuilder<KycVerification>(
                  key: ValueKey('kyc-$_streamNonce'),
                  stream: _kycStreamFor(uid, service),
                  builder: (context, kycSnap) {
                    final kyc = kycSnap.data;
                    final verified =
                        kyc?.status == KycStatus.verified ||
                            (user?.isVerifiedSeller ?? false);
                    return ListView(
                      children: [
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: Skeletonizer(
                            enabled: profileLoading,
                            child: Container(
                              padding: const EdgeInsets.all(16),
                              decoration: BoxDecoration(
                                gradient: AppGradients.headerEspresso,
                                borderRadius: const BorderRadius.all(
                                    Radius.circular(24),),
                                boxShadow: AppShadows.soft,
                              ),
                              child: Row(
                                  children: [
                                    _AvatarEditor(
                                      uid: uid,
                                      avatarUrl: user?.avatarUrl,
                                    ),
                                    const SizedBox(width: 16),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Row(
                                            children: [
                                              Expanded(
                                                child: Text(
                                                  (user?.name.isNotEmpty ??
                                                          false)
                                                      ? user!.name
                                                      : 'Trega user',
                                                  maxLines: 2,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: Theme.of(context)
                                                      .textTheme
                                                      .titleLarge
                                                      ?.copyWith(
                                                          color:
                                                              Colors.white,),
                                                ),
                                              ),
                                              if (verified)
                                                const Icon(PhosphorIconsRegular.sealCheck,
                                                    size: 20,
                                                    color:
                                                        AppColors.accent,),
                                            ],
                                          ),
                                          Text(
                                            user?.phone ?? '',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: Theme.of(context)
                                                .textTheme
                                                .bodyMedium
                                                ?.copyWith(
                                                    color: AppColors
                                                        .onEspressoSecondary,),
                                          ),
                                          const SizedBox(height: 4),
                                          Row(
                                            children: [
                                              RatingStars(
                                                ratingAvg:
                                                    user?.ratingAvg ?? 0,
                                                ratingCount:
                                                    user?.ratingCount ?? 0,
                                                size: 14,
                                                showLabel: false,
                                              ),
                                              const SizedBox(width: 6),
                                              Flexible(
                                                child: Text(
                                                  (user?.ratingCount ??
                                                              0) ==
                                                          0
                                                      ? 'No ratings yet'
                                                      : '${user!.ratingAvg.toStringAsFixed(1)} '
                                                          '(${user.ratingCount} ratings)',
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: Theme.of(context)
                                                      .textTheme
                                                      .bodySmall
                                                      ?.copyWith(
                                                          color: AppColors
                                                              .onEspressoSecondary,),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                            ),
                          ),
                        ),
                        // Account security: read-only facts about
                        // this account. Phone sign-in is the login;
                        // KYC status gates selling only.
                        _AccountSecurityCard(
                          phone: user?.phone ?? '',
                          kycVerified: verified,
                          memberSince: user?.joinedAt,
                        ),
                        if (verified)
                          SellerOnboardingChecklist(uid: uid),
                        if (!verified)
                          _MenuTile(
                            index: 0,
                            icon: PhosphorIconsRegular.sealCheck,
                            title: 'Become a verified seller',
                            subtitle: 'Verify your Aadhaar with OTP',
                            onTap: () => Navigator.of(context)
                                .pushNamed(KycScreen.routeName),
                          ),
                        _MenuTile(
                            index: 1,
                          icon: PhosphorIconsRegular.package,
                          title: 'My Listings',
                          subtitle: 'Manage what you’re selling',
                          onTap: () => Navigator.of(context)
                              .pushNamed(
                                  MyListingsScreen.routeName,),
                        ),
                        _MenuTile(
                            index: 2,
                          icon: PhosphorIconsRegular.gavel,
                          title: 'Bids & Offers',
                          subtitle: 'Track negotiations',
                          onTap: () => Navigator.of(context)
                              .pushNamed(BidsOffersScreen.routeName),
                        ),
                        _MenuTile(
                            index: 3,
                          icon: PhosphorIconsRegular.package,
                          title: 'My Orders',
                          subtitle: 'Purchases & deliveries',
                          onTap: () => Navigator.of(context)
                              .pushNamed(OrdersScreen.routeName),
                        ),
                        _MenuTile(
                            index: 4,
                          icon: PhosphorIconsRegular.heart,
                          title: 'Wishlist',
                          subtitle: 'Saved items',
                          onTap: () => Navigator.of(context)
                              .pushNamed(WishlistScreen.routeName),
                        ),
                        _MenuTile(
                            index: 5,
                          icon: PhosphorIconsRegular.bell,
                          title: 'Saved searches',
                          subtitle: 'Alerts for new matching listings',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) =>
                                  const SavedSearchesScreen(),
                            ),
                          ),
                        ),
                        // Ratings received: preview of the latest
                        // three, full list on My ratings.
                        Padding(
                          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                          child: Row(
                            children: [
                              Text(
                                'My ratings',
                                style: Theme.of(context)
                                    .textTheme
                                    .titleMedium,
                              ),
                              const Spacer(),
                              TextButton(
                                onPressed: () =>
                                    Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => const MyRatingsScreen(),
                                  ),
                                ),
                                child: const Text('See all'),
                              ),
                            ],
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: ReceivedRatingsList(uid: uid, limit: 3),
                        ),
                        _MenuTile(
                            index: 6,
                          icon: PhosphorIconsRegular.gear,
                          title: 'Settings',
                          onTap: () => Navigator.of(context)
                              .pushNamed(
                                  SettingsScreen.routeName,),
                        ),
                        _MenuTile(
                            index: 7,
                          icon: PhosphorIconsRegular.question,
                          title: 'Help & Support',
                          onTap: () => Navigator.of(context)
                              .pushNamed(HelpScreen.routeName),
                        ),
                        // Support tickets, with the unread reply
                        // count. The stream is the same one the
                        // tickets list reads.
                        StreamBuilder<List<SupportTicket>>(
                          key: ValueKey('tickets-$_streamNonce'),
                          stream: _ticketsStreamFor(uid, service),
                          builder: (context, ticketSnap) {
                            final unread = (ticketSnap.data ??
                                    const <SupportTicket>[])
                                .where((t) => t.unreadForUser)
                                .length;
                            return _MenuTile(
                              index: 8,
                              icon: PhosphorIconsRegular.headset,
                              title: 'My support tickets',
                              subtitle: unread > 0
                                  ? '$unread unread ${unread == 1 ? 'reply' : 'replies'}'
                                  : 'Replies from the Trega team',
                              badgeCount: unread,
                              onTap: () => Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) =>
                                      const SupportTicketsScreen(),
                                ),
                              ),
                            );
                          },
                        ),
                        _MenuTile(
                          index: 9,
                          icon: PhosphorIconsRegular.wallet,
                          title: 'Refer and earn',
                          subtitle:
                              'Rs 100 on UPI for each friend, up to 10',
                          onTap: () => Navigator.of(context)
                              .pushNamed(ReferralScreen.routeName),
                        ),
                        _MenuTile(
                            index: 10,
                          icon: PhosphorIconsRegular.shieldCheck,
                          title: 'How Trega keeps you safe',
                          subtitle: 'KYC, protected payment, disputes',
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(
                              builder: (_) =>
                                  const HelpScreen(focusSafety: true),
                            ),
                          ),
                        ),
                        const Padding(
                          padding:
                              EdgeInsets.fromLTRB(16, 12, 16, 4),
                          child: Text(
                            'Legal',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: AppColors.textSecondary,
                            ),
                          ),
                        ),
                        _MenuTile(
                            index: 11,
                          icon: PhosphorIconsRegular.shieldCheck,
                          title: 'Privacy Policy',
                          onTap: () => Navigator.of(context).pushNamed(
                            LegalPageScreen.routeName,
                            arguments:
                                const LegalPageArgs('privacy'),
                          ),
                        ),
                        _MenuTile(
                            index: 12,
                          icon: PhosphorIconsRegular.handshake,
                          title: 'Terms of Service',
                          onTap: () => Navigator.of(context).pushNamed(
                            LegalPageScreen.routeName,
                            arguments:
                                const LegalPageArgs('terms'),
                          ),
                        ),
                        _MenuTile(
                            index: 13,
                          icon: PhosphorIconsRegular.wallet,
                          title: 'Refund & Cancellation',
                          onTap: () => Navigator.of(context).pushNamed(
                            LegalPageScreen.routeName,
                            arguments:
                                const LegalPageArgs('refund'),
                          ),
                        ),
                        _MenuTile(
                            index: 14,
                          icon: PhosphorIconsRegular.info,
                          title: 'About Trega',
                          onTap: () => Navigator.of(context).pushNamed(
                            LegalPageScreen.routeName,
                            arguments:
                                const LegalPageArgs('about'),
                          ),
                        ),
                        _MenuTile(
                            index: 15,
                          icon: PhosphorIconsRegular.envelope,
                          title: 'Contact Us',
                          onTap: () => Navigator.of(context).pushNamed(
                            LegalPageScreen.routeName,
                            arguments:
                                const LegalPageArgs('contact'),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: OutlinedButton.icon(
                            onPressed: () => _logout(context, ref),
                            icon: const Icon(PhosphorIconsRegular.signOut,
                                color: AppColors.error,),
                            label: const Text('Log out',
                                style:
                                    TextStyle(color: AppColors.error),),
                            style: OutlinedButton.styleFrom(
                              side:
                                  const BorderSide(color: AppColors.error),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),
                      ],
                    );
                  },
                );
              },
            ),
    );
  }
}

/// Read-only account security facts: the sign-in phone, the KYC
/// state, and how long the account has existed. Nothing here is
/// editable; changing the phone means signing in again, and KYC
/// changes only through the verification flow.
class _AccountSecurityCard extends StatelessWidget {
  final String phone;
  final bool kycVerified;
  final DateTime? memberSince;

  const _AccountSecurityCard({
    required this.phone,
    required this.kycVerified,
    required this.memberSince,
  });

  String _monthYear(DateTime d) {
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${months[d.month - 1]} ${d.year}';
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;

    return Container(
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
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
          Text(
            'Account security',
            style: textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 4),
          _SecurityRow(
            icon: PhosphorIconsRegular.deviceMobile,
            label: 'Sign-in phone',
            value: phone.isEmpty ? 'Not on file' : phone,
          ),
          _SecurityRow(
            icon: PhosphorIconsRegular.sealCheck,
            label: 'Seller KYC',
            value: kycVerified ? 'Verified' : 'Not verified',
          ),
          if (memberSince != null)
            _SecurityRow(
              icon: PhosphorIconsRegular.user,
              label: 'Member since',
              value: _monthYear(memberSince!),
            ),
          Padding(
            // Indent to the label column (icon 18 + gap 10) so
            // the footnote aligns with the row labels above it
            // instead of starting at the card edge.
            padding: const EdgeInsets.only(left: 28, top: 2),
            child: Text(
              'Sign-in uses a one-time code sent to this phone. '
              'Never share that code with anyone.',
              style: textTheme.bodySmall,
            ),
          ),
          const SizedBox(height: 6),
        ],
      ),
    );
  }
}

/// One account-security fact row: icon, label, value.
///
/// Both text columns are tight flex shares (label 4, value 7),
/// so the value box always ends exactly at the card's right
/// padding edge and every value shares one right edge. The
/// previous layout paired a loose Flexible label with a tight
/// Expanded value at equal flex: RenderFlex hands each flex
/// child an equal share, the loose label underfills its share
/// by a label-length-dependent amount, and that slack lands
/// after the value box, shifting each value left by a
/// different amount (longest label, value furthest right;
/// shortest label, value floating mid-card). Tight shares on
/// both sides remove the slack entirely.
class _SecurityRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;

  const _SecurityRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(icon, size: 18, color: AppColors.primary),
          const SizedBox(width: 10),
          Expanded(
            flex: 4,
            child: Text(
              label,
              // Wrap to two lines at large text scales instead
              // of truncating the label away while the value
              // keeps its full width.
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: textTheme.bodyMedium,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 7,
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.end,
              // One shared value style: same size and height as
              // the label, semibold, tabular figures, so all
              // three values sit on one baseline.
              style: textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _MenuTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback? onTap;
  final int index;

  /// Unread count badge on the trailing edge (support replies).
  /// Zero hides it. The count is spoken, not colour-only.
  final int badgeCount;

  const _MenuTile({
    required this.icon,
    required this.title,
    this.subtitle,
    this.onTap,
    this.index = 0,
    this.badgeCount = 0,
  });

  @override
  Widget build(BuildContext context) {
    final tile = Container(
        margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
        decoration: BoxDecoration(
          // NOTE: not const, Border.all has no const constructor.
          borderRadius: BorderRadius.circular(24),
          color: AppColors.surface,
          border: Border.all(color: AppColors.divider),
          boxShadow: AppShadows.soft,
        ),
        child: ListTile(
          leading: Container(
            width: 40,
            height: 40,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: AppColors.tileBackground,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Icon(icon, color: AppColors.primary),
          ),
          title: Text(title),
          subtitle: subtitle == null ? null : Text(subtitle!),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (badgeCount > 0) ...[
                Semantics(
                  label: '$badgeCount unread',
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: AppColors.primary,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      badgeCount > 99 ? '99+' : '$badgeCount',
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              const Icon(PhosphorIconsRegular.caretRight,
                  color: AppColors.textSecondary),
            ],
          ),
          onTap: onTap,
        ),
      );
    return Entrance(
      // Stable key per tile: the entrance plays once, scroll
      // rebuilds render settled instead of ghosting mid-scroll.
      key: ValueKey('profile-menu-$title'),
      index: index,
      // Press feedback only when tappable, never a tap target of its own.
      child: onTap == null ? tile : Pressable(child: tile),
    );
  }
}


/// Profile photo editor: tap the camera badge to take a photo or choose
/// one from the gallery (the ONLY place gallery upload is allowed, the
/// sell flow stays camera-only), crop it square, upload to Firebase
/// Storage, and save the URL on the user doc. Cloud-stored, so the photo
/// survives reinstalls.
class _AvatarEditor extends ConsumerStatefulWidget {
  final String uid;
  final String? avatarUrl;

  const _AvatarEditor({required this.uid, this.avatarUrl});

  @override
  ConsumerState<_AvatarEditor> createState() => _AvatarEditorState();
}

class _AvatarEditorState extends ConsumerState<_AvatarEditor> {
  bool _uploading = false;

  Future<void> _changeAvatar() async {
    // Profile picture is the one place gallery upload is allowed.
    // Material sheet (not the Cupertino one): the Cupertino sheet resolves
    // its background from CupertinoTheme, which paints grey inside our
    // MaterialApp and left users staring at a blank grey panel.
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
    if (source == null || !mounted) return;
    // 512px is plenty: the avatar shows as a 48px circle, and the
    // square crop below bounds it further. Smaller file, faster load.
    final image = await ImagePicker().pickImage(
      source: source,
      maxWidth: 512,
      maxHeight: 512,
      imageQuality: 85,
    );
    if (image == null || !mounted) return;
    // Square crop so the round avatar never shows a stretched photo.
    final cropped = await ImageCropper().cropImage(
      sourcePath: image.path,
      aspectRatio: const CropAspectRatio(ratioX: 1, ratioY: 1),
      uiSettings: [
        AndroidUiSettings(
          toolbarTitle: 'Crop profile photo',
          toolbarColor: AppColors.primary,
          toolbarWidgetColor: Colors.white,
          lockAspectRatio: true,
        ),
        IOSUiSettings(
          title: 'Crop profile photo',
          aspectRatioLockEnabled: true,
        ),
      ],
    );
    if (cropped == null || !mounted) return;
    setState(() => _uploading = true);
    try {
      final url = await ref
          .read(storageServiceProvider)
          .uploadAvatar(widget.uid, XFile(cropped.path));
      await ref
          .read(firestoreServiceProvider)
          .updateProfile(widget.uid, avatarUrl: url);
      if (!mounted) return;
      await showTregaToast(
        context,
        'Your new photo is live on your profile.',
        title: 'Photo updated',
        kind: TregaToastKind.success,
      );
    } catch (_) {
      if (!mounted) return;
      await showTregaToast(
        context,
        'Could not update your photo. Please try again.',
        title: 'Something went wrong',
        kind: TregaToastKind.error,
      );
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasAvatar = widget.avatarUrl?.isNotEmpty ?? false;
    const fallbackIcon = Icon(
      PhosphorIconsRegular.user,
      size: 36,
      color: AppColors.primary,
    );
    // A dead avatar URL (deleted object, revoked token, blocked read)
    // must fall back to the default icon, CircleAvatar's backgroundImage
    // has no error slot and renders a broken tile instead.
    return Stack(
      children: [
        GestureDetector(
          // WhatsApp-style: tap the photo to see it full-screen.
          onTap: hasAvatar
              ? () => showFullScreenPhoto(context, widget.avatarUrl!)
              : null,
          child: SizedBox(
            width: 64,
            height: 64,
          child: ClipOval(
            child: hasAvatar
                ? TregaNetworkImage(
                    imageUrl: widget.avatarUrl!,
                    width: 64,
                    height: 64,
                    fit: BoxFit.cover,
                    placeholder: (_, __) => Container(
                      color: AppColors.primarySoft,
                      alignment: Alignment.center,
                      child: fallbackIcon,
                    ),
                    errorWidget: (_, __, ___) => Container(
                      color: AppColors.primarySoft,
                      alignment: Alignment.center,
                      child: fallbackIcon,
                    ),
                  )
                : Container(
                    color: AppColors.primarySoft,
                    alignment: Alignment.center,
                    child: fallbackIcon,
                  ),
            ),
          ),
        ),
        if (_uploading)
          const Positioned.fill(
            child: Center(
              child: SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          )
        else
          Positioned(
            bottom: 0,
            right: 0,
            child: GestureDetector(
              onTap: _changeAvatar,
              child: Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: AppColors.primary,
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 2),
                ),
                child: const Icon(
                  PhosphorIconsRegular.camera,
                  size: 14,
                  color: Colors.white,
                ),
              ),
            ),
          ),
      ],
    );
  }
}
