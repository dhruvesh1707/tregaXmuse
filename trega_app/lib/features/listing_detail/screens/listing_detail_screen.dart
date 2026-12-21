import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart' hide Order;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:modal_bottom_sheet/modal_bottom_sheet.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:page_transition/page_transition.dart';
import 'package:share_plus/share_plus.dart';
import 'package:smooth_page_indicator/smooth_page_indicator.dart';

import '../../../core/widgets/app_tour.dart';
import '../../../core/widgets/trega_network_image.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/delivery/express_delivery.dart';
import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/models/bid.dart';
import '../../../core/models/listing.dart';
import '../../../core/models/order.dart';
import '../../../core/models/product.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/widgets/glass_sheet.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/condition_badge.dart';
import '../../../core/widgets/blocking_progress.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/express_widgets.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/price_drop_pill.dart';
import '../../../core/widgets/rating_stars.dart';
import '../../../core/widgets/safety_actions.dart';
import '../../../core/widgets/trega_button.dart';
import '../../../core/widgets/trega_toast.dart';
import '../widgets/gallery_viewer.dart';
import '../widgets/listing_distance.dart';
import '../widgets/listing_video_card.dart';
import '../../profile/screens/help_screen.dart';
import '../../bids/screens/bids_offers_screen.dart';
import '../../checkout/screens/checkout_screen.dart';
import '../../orders/screens/order_tracking_screen.dart';
import '../../home/providers/listing_providers.dart';


/// Full listing page: media gallery (photos + video), condition badge,
/// verified seller card, specs, and the single state-driven offer action.
///
/// The bottom bar shows exactly one action, driven by state:
/// - buyer, no offer yet -> "Make an Offer"
/// - buyer, offer open -> "Offer sent, awaiting the seller" (disabled)
/// - buyer, offer rejected -> "Offer again"
/// - buyer, offer accepted -> "Buy Now at ₹X" -> checkout with address
/// - seller -> "Manage Offers"
///
/// Streams the listing document from Firestore.
///
/// The listing video plays in a poster-first card in the sheet and
/// as the first gallery slide (see ListingVideoCard). Opening the
/// page records the listing in the on-device recently viewed list.
///
/// Route arguments for [ListingDetailScreen].
///
/// Screens that already hold the full [Listing] (feed, search, wishlist)
/// pass it as [initial] so the page paints on the first frame with zero
/// loading state; the live stream then refreshes it in the background.
class ListingDetailArgs {
  final String listingId;
  final Listing? initial;

  const ListingDetailArgs({required this.listingId, this.initial});
}

class ListingDetailScreen extends ConsumerStatefulWidget {
  static const String routeName = '/listing';

  final String? listingId;

  /// The listing object the caller already had, if any, used to paint the
  /// first frame instantly while the live document streams in.
  final Listing? initialListing;

  const ListingDetailScreen({super.key, this.listingId, this.initialListing});

  @override
  ConsumerState<ListingDetailScreen> createState() =>
      _ListingDetailScreenState();
}

class _ListingDetailScreenState extends ConsumerState<ListingDetailScreen>
    with WidgetsBindingObserver {
  int _page = 0;

  /// Instagram-style view counting: a view is recorded only after the
  /// detail screen has been continuously visible for [_viewDwell]
  /// (IG's ~3s video-view threshold), never on plain screen open.
  /// The timer is cancelled if the app is backgrounded first, and the
  /// server ignores seller self-views plus a 1h per-viewer cooldown.
  static const _viewDwell = Duration(seconds: 3);
  Timer? _viewDwellTimer;
  bool _viewRecorded = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final id = widget.listingId;
    if (id != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _startViewDwellTimer(id);
      });
      // On-device viewing history for the Home rail. Fire and
      // forget: a failed prefs write must never block the page.
      unawaited(RecentlyViewedStore.record(id));
    }
  }

  void _startViewDwellTimer(String listingId) {
    _viewDwellTimer?.cancel();
    _viewDwellTimer = Timer(_viewDwell, () {
      if (!mounted || _viewRecorded) return;
      _viewRecorded = true;
      // Fire-and-forget: the live listing stream refreshes the count.
      ref
          .read(functionsServiceProvider)
          .recordListingView(listingId: listingId)
          .catchError((_) {});
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      // Backgrounded before the dwell elapsed: not a real view.
      _viewDwellTimer?.cancel();
    } else if (state == AppLifecycleState.resumed &&
        mounted &&
        !_viewRecorded) {
      final id = widget.listingId;
      if (id != null) _startViewDwellTimer(id);
    }
  }

  @override
  void dispose() {
    _viewDwellTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Opens the offer sheet, then places the offer server-side.
  ///
  /// Buyers need no Aadhaar KYC (sellers-only since 2026-11-04); the
  /// server enforces the remaining guards (live listing, not the
  /// seller, one open offer per buyer per listing).
  Future<void> _makeOffer(BuildContext context, Listing listing) async {
    if (!context.mounted) return;
    final amount = await showGlassSheet<double>(
      context: context,
      builder: (_) => SingleChildScrollView(
        child: _OfferSheet(price: listing.price),
      ),
    );
    if (amount == null || amount <= 0) return;
    if (!context.mounted) return;
    // Instant feedback: the sheet is gone and the server round-trip can
    // take seconds on a cold start, show progress NOW, not after.
    final dismissProgress =
        showBlockingProgress(context, 'Sending your offer…');
    try {
      await ref.read(functionsServiceProvider).placeBid(
            listingId: listing.id,
            amount: amount,
          );
      dismissProgress();
      if (!context.mounted) return;
      await showTregaToast(
        context,
        'The seller has been notified and can accept or reject.',
        title: 'Offer sent',
        kind: TregaToastKind.success,
      );
    } catch (e) {
      dismissProgress();
      if (!context.mounted) return;
      await showTregaToast(
        context,
        functionsErrorMessage(e,
            fallback: 'Could not send the offer. Try again.',),
        title: 'Offer failed',
        kind: TregaToastKind.error,
      );
    }
  }

  /// Reports the listing to the Trega team (reactive moderation).
  ///
  /// Fixed reasons, one report per user per listing (enforced by the
  /// `{listingId}_{uid}` doc ID in `reportListing`).
  Future<void> _reportListing(BuildContext context, Listing listing) async {
    final uid = ref.read(currentUidProvider);
    if (uid == null) {
      await showTregaToast(
        context,
        'Sign in to report a listing.',
        kind: TregaToastKind.info,
      );
      return;
    }
    if (listing.seller.id == uid) {
      await showTregaToast(
        context,
        "You can't report your own listing.",
        kind: TregaToastKind.info,
      );
      return;
    }
    final reason = await showCupertinoModalBottomSheet<String>(
      context: context,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => const _ReportSheet(),
    );
    if (reason == null || !mounted) return;
    final dismissProgress =
        showBlockingProgress(context, 'Submitting your report…');
    try {
      await ref.read(firestoreServiceProvider).reportListing(
            listingId: listing.id,
            reporterId: uid,
            reason: reason,
          );
      dismissProgress();
      if (!context.mounted) return;
      await showTregaToast(
        context,
        'Our team will review this listing within 24 hours.',
        title: 'Report submitted',
        kind: TregaToastKind.success,
      );
    } catch (_) {
      dismissProgress();
      if (!context.mounted) return;
      await showTregaToast(
        context,
        "Couldn't submit the report. Try again.",
        title: 'Something went wrong',
        kind: TregaToastKind.error,
      );
    }
  }

  Future<void> _toggleLike(Listing listing) async {
    final uid = ref.read(currentUidProvider);
    if (uid == null) return;
    await ref
        .read(firestoreServiceProvider)
        .toggleLike(listing.id, uid, listing.isLiked);
  }

  @override
  Widget build(BuildContext context) {
    final listingId = widget.listingId;
    if (listingId == null) {
      return TregaScaffold(
        appBar: TregaAppBar(),
        body: EmptyState(
          icon: PhosphorIconsRegular.package,
          title: 'Listing not found',
          subtitle: 'This link does not point to a listing anymore.',
          actionLabel: 'Go back',
          onAction: () => Navigator.of(context).maybePop(),
        ),
      );
    }
    final listingAsync = ref.watch(listingDetailProvider(listingId));
    final initial = widget.initialListing;
    return listingAsync.when(
      data: (listing) => listing == null
          ? (initial == null
              ? TregaScaffold(
                  appBar: TregaAppBar(),
                  body: EmptyState(
                    icon: PhosphorIconsRegular.package,
                    title: 'Listing not found',
                    subtitle:
                        'It may have been removed by the seller or the Trega team.',
                    actionLabel: 'Go back',
                    onAction: () => Navigator.of(context).maybePop(),
                  ),
                )
              : _buildContent(context, initial))
          : _buildContent(context, listing),
      // Paint the known listing instantly; the stream fills in behind it.
      // With nothing known yet (deep link, cold open), show the page
      // skeleton in the espresso and cream layout, never a bare
      // spinner on a blank screen.
      loading: () => initial != null
          ? _buildContent(context, initial)
          : const _ListingDetailSkeleton(),
      error: (e, __) {
        if (initial != null) return _buildContent(context, initial);
        // Archived listings (sold 48h+ ago) deny single-doc reads to
        // anyone but the seller, the buyer and admins. That denial is
        // "no longer available", not a load error, so no retry button.
        if (e is FirebaseException && e.code == 'permission-denied') {
          return TregaScaffold(
            appBar: TregaAppBar(),
            body: EmptyState(
              icon: PhosphorIconsRegular.package,
              title: 'This listing is no longer available',
              subtitle:
                  'It was sold or removed. Browse the feed for similar gear.',
              actionLabel: 'Go back',
              onAction: () => Navigator.of(context).maybePop(),
            ),
          );
        }
        return TregaScaffold(
          appBar: TregaAppBar(),
          body: SafeArea(
            child: errorStateFor(
              e,
              title: 'Couldn\'t load this listing',
              onRetry: () =>
                  ref.invalidate(listingDetailProvider(listingId)),
            ),
          ),
        );
      },
    );
  }

  Widget _buildContent(BuildContext context, Listing listing) {
    final product = listing.product;
    final seller = listing.seller;
    final expressConfig = ref.watch(expressConfigProvider).valueOrNull ??
        ExpressDeliveryConfig.defaults;
    final expressEligible = expressConfig.isCityEligible(listing.city);

    // Blocked seller (Guideline 1.2): feeds already hide this
    // listing, so reaching the page means a deep link or a block
    // made moments ago. Show the blocked state with an unblock
    // action instead of the listing and its offer bar. The
    // seller's own view is never blocked.
    final viewerUid = ref.watch(currentUidProvider);
    final blockedUids =
        ref.watch(blockedUidsProvider).valueOrNull ?? const <String>{};
    if (viewerUid != null &&
        viewerUid != seller.id &&
        blockedUids.contains(seller.id)) {
      return TregaScaffold(
        appBar: TregaAppBar(),
        body: EmptyState(
          icon: PhosphorIconsRegular.prohibit,
          title: 'You blocked this seller',
          subtitle:
              'Their listings are hidden from you, and offers '
              'between you are stopped. Unblock to see this '
              'listing again.',
          actionLabel: 'Unblock seller',
          onAction: () => confirmAndUnblockUser(
            context,
            ref,
            targetUid: seller.id,
          ),
        ),
      );
    }

    return TregaScaffold(
      // Light backdrop, not espresso: the white sheet's rounded top
      // corners and the overscroll reveal show the backdrop, and a dark
      // backdrop reads as black corners and a black gap when the sheet
      // is pulled down. The hero zone paints its own espresso gradient,
      // and the pinned toolbar keeps its own espresso background, so
      // nothing dark is lost.
      backgroundColor: AppColors.surface,
      body: CustomScrollView(
        slivers: [
          SliverAppBar(
            leading: _HeroActionChip(
              child: IconButton(
                icon: const Icon(Icons.arrow_back_ios_new),
                tooltip: 'Back',
                onPressed: () => Navigator.of(context).maybePop(),
              ),
            ),
            expandedHeight: 320,
            pinned: true,
            backgroundColor: AppColors.espresso,
            foregroundColor: Colors.white,
            systemOverlayStyle: SystemUiOverlayStyle.light,
            flexibleSpace: FlexibleSpaceBar(
              background: Stack(
                fit: StackFit.expand,
                children: [
                  // Espresso hero zone behind the photos.
                  Container(
                    decoration: BoxDecoration(
                      gradient: AppGradients.headerEspresso,
                    ),
                  ),
                  PageView.builder(
                    itemCount: product.imageUrls.length,
                    onPageChanged: (i) => setState(() => _page = i),
                    itemBuilder: (context, i) {
                      final image = TregaNetworkImage(
                        imageUrl: product.imageUrls[i],
                        fit: BoxFit.cover,
                        placeholder: (context, url) => Container(
                          color: AppColors.tileBackground,
                        ),
                        errorWidget: (context, url, error) => Container(
                          color: AppColors.tileBackground,
                          child: const Icon(PhosphorIconsRegular.prohibit),
                        ),
                      );
                      // Tap zooms into the full-screen viewer. The Hero
                      // flight target for the feed card's photo stays on
                      // the first page, untouched.
                      final page = i == 0
                          ? Hero(
                              tag: 'listing-photo-${listing.id}',
                              child: image,
                            )
                          : image;
                      return Semantics(
                        button: true,
                        label: 'Photo ${i + 1} of '
                            '${product.imageUrls.length}, '
                            '${product.title}. Tap to view full screen',
                        child: GestureDetector(
                          onTap: () => _openGallery(
                            context,
                            product.imageUrls,
                            _hasVideo(listing) ? i + 1 : i,
                            listing: listing,
                          ),
                          child: page,
                        ),
                      );
                    },
                  ),
                  if (product.videoUrl != null &&
                      product.videoUrl!.isNotEmpty)
                    // W3: the badge opens the gallery on its video
                    // slide. Photo paging above is untouched.
                    Positioned(
                      bottom: 16,
                      right: 16,
                      child: Semantics(
                        button: true,
                        label: 'Watch the item video',
                        child: GestureDetector(
                          onTap: () => _openGallery(
                            context,
                            product.imageUrls,
                            0,
                            listing: listing,
                          ),
                          child: Container(
                            // 44dp target (was 40 with 10 padding).
                            width: 44,
                            height: 44,
                            alignment: Alignment.center,
                            decoration: const BoxDecoration(
                              color: AppColors.surface,
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              PhosphorIconsRegular.play,
                              size: 20,
                              color: AppColors.primary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (product.imageUrls.length > 1)
                    Positioned(
                      bottom: 16,
                      left: 0,
                      right: 0,
                      // Row, not Center: Center expands to the Stack's full
                      // height here and would float the dots mid-photo.
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          ExcludeSemantics(
                            child: AnimatedSmoothIndicator(
                            activeIndex: _page,
                            count: product.imageUrls.length,
                            effect: ExpandingDotsEffect(
                              dotWidth: 8,
                              dotHeight: 8,
                              spacing: 5,
                              expansionFactor: 2.2,
                              activeDotColor: AppColors.accent,
                              dotColor: AppColors.onEspressoSecondary,
                            ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            actions: [
              // Espresso backing chips: bare white line icons
              // vanish on busy or light photos. Every hero
              // action sits on a 44dp dark circle so it reads
              // on any listing photo.
              _HeroActionChip(
                child: LikeButton(
                  isLiked: listing.isLiked,
                  unlikedColor: Colors.white,
                  onTap: () => _toggleLike(listing),
                ),
              ),
              Builder(
                builder: (shareBtnContext) => _HeroActionChip(
                  child: IconButton(
                    icon: const Icon(PhosphorIconsRegular.shareNetwork),
                    tooltip: 'Share listing',
                    onPressed: () =>
                        _shareListing(shareBtnContext, listing),
                  ),
                ),
              ),
              _HeroActionChip(
                child: IconButton(
                  icon: const Icon(PhosphorIconsRegular.flag),
                  tooltip: 'Report listing',
                  onPressed: () => _reportListing(context, listing),
                ),
              ),
              const SizedBox(width: 8),
            ],
          ),
          SliverToBoxAdapter(
            child: Entrance(
              // Plays once on first paint; stream rebuilds keep the state
              // so it never replays when listing data refreshes.
              // White content sheet over the espresso hero zone.
              child: Container(
              decoration: const BoxDecoration(
                color: AppColors.surface,
                borderRadius: BorderRadius.vertical(
                  top: Radius.circular(28),
                ),
              ),
              padding: const EdgeInsets.fromLTRB(20, 24, 20, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Offline: the listing on screen is the saved copy.
                  const OfflineSavedBanner(
                    message:
                        'You are offline, showing the saved listing',
                  ),
                  Row(
                    children: [
                      ConditionBadge(condition: product.condition),
                      const SizedBox(width: 8),
                      if (seller.isVerifiedSeller)
                        const _VerifiedPill(),
                      const Spacer(),
                      Text(
                        '${listing.viewsCount} views',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Text(
                    product.title,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    formatINR(listing.price),
                    style: Theme.of(context)
                        .textTheme
                        .displaySmall
                        ?.copyWith(color: AppColors.primary),
                  ),
                  if (hasPriceDrop(
                    price: listing.price,
                    previousPrice: listing.previousPrice,
                  )) ...[
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        PriceDropPill(
                          price: listing.price,
                          previousPrice: listing.previousPrice!,
                          showWasPrice: true,
                        ),
                      ],
                    ),
                  ],
                  if (listing.negotiable)
                    Text(
                      'Negotiable, make an offer below',
                      style: Theme.of(context)
                          .textTheme
                          .bodySmall
                          ?.copyWith(color: AppColors.success),
                    ),
                  if (expressEligible) ...[
                    const SizedBox(height: 12),
                    ExpressBanner(
                      city: listing.city,
                      config: expressConfig,
                    ),
                  ],
                  const SizedBox(height: 16),
                  _SellerInfo(sellerId: seller.id),
                  if (_hasVideo(listing)) ...[
                    const SizedBox(height: 20),
                    ListingVideoCard(
                      videoUrl: product.videoUrl!,
                      posterUrl: product.videoPosterUrl,
                      fallbackImageUrl: product.imageUrls.isEmpty
                          ? null
                          : product.imageUrls.first,
                      durationSec: product.videoDurationSec,
                    ),
                  ],
                  if (listing.serialMasked != null &&
                      listing.serialMasked!.trim().isNotEmpty) ...[
                    const SizedBox(height: 16),
                    _SerialLine(listing: listing),
                  ],
                  const SizedBox(height: 12),
                  ListingDistanceLine(listing: listing),
                  const SizedBox(height: 8),
                  // Trust entry point next to the seller and payment
                  // context, where buyers actually look for it.
                  TextButton.icon(
                    onPressed: () => Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) =>
                            const HelpScreen(focusSafety: true),
                      ),
                    ),
                    icon: const Icon(
                      PhosphorIconsRegular.shieldCheck,
                      size: 18,
                    ),
                    label: const Text('How Trega keeps you safe'),
                  ),
                  const SizedBox(height: 8),
                  Text('About this item',
                      style: Theme.of(context).textTheme.titleMedium,),
                  const SizedBox(height: 8),
                  Text(product.description,
                      style: Theme.of(context).textTheme.bodyMedium,),
                  if (product.specs.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text('Specifications',
                        style: Theme.of(context).textTheme.titleMedium,),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 16, vertical: 8,),
                      // NOTE: not const, Border.all has no const constructor.
                      decoration: BoxDecoration(
                        color: AppColors.surface,
                        borderRadius:
                            BorderRadius.all(Radius.circular(24)),
                        border: Border.all(color: AppColors.divider),
                      ),
                      child: Column(
                        children: [
                          ...product.specs.entries.map(
                      (e) => Padding(
                        padding:
                            const EdgeInsets.symmetric(vertical: 6),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            // Both sides are flex shares of the
                            // card width, so the label always
                            // keeps a sane minimum width and
                            // wraps by word. The old layout gave
                            // the value unbounded intrinsic
                            // width first: a long value starved
                            // the label to one letter per line
                            // and overflowed the card edge.
                            Expanded(
                              flex: 4,
                              child: Text(e.key,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodyMedium
                                      ?.copyWith(
                                          color:
                                              AppColors.textSecondary,),),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              flex: 6,
                              child: Text(e.value,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  textAlign: TextAlign.end,
                                  style: Theme.of(context)
                                      .textTheme
                                      .bodyMedium
                                      ?.copyWith(
                                          fontWeight: FontWeight.w600,),),
                            ),
                          ],
                        ),
                      ),
                    ),
                        ],
                      ),
                    ),
                  ],
                  const SizedBox(height: 100),
                ],
              ),
              ),
            ),
          ),
        ],
      ),
      bottomSheet: _buildBottomBar(context, listing),
    );
  }

  bool _hasVideo(Listing listing) =>
      listing.product.videoUrl != null &&
      listing.product.videoUrl!.isNotEmpty;

  /// Opens the full-screen media viewer. [index] is in gallery page
  /// space: with a video, page 0 is the video slide and photos
  /// shift by one.
  void _openGallery(
    BuildContext context,
    List<String> urls,
    int index, {
    Listing? listing,
  }) {
    TregaHaptics.tap();
    Navigator.of(context).push(
      PageTransition(
        type: PageTransitionType.fade,
        duration: const Duration(milliseconds: 250),
        reverseDuration: const Duration(milliseconds: 200),
        child: GalleryViewer(
          imageUrls: urls,
          initialIndex: index,
          videoUrl: listing?.product.videoUrl,
          videoPosterUrl: listing?.product.videoPosterUrl,
          videoDurationSec: listing?.product.videoDurationSec,
        ),
      ),
    );
  }

  /// Single state-driven action bar for the offer flow.
  ///
  /// One button, one meaning, the state comes from the caller's own offers
  /// on this listing plus the listing's reservation flag.
  Widget _buildBottomBar(BuildContext context, Listing listing) {
    final uid = ref.watch(currentUidProvider);
    final isSeller = uid != null && uid == listing.seller.id;

    Widget bar(Widget child) {
      // Flat white action bar with a rounded top edge, one hero button.
      return Container(
        decoration: const BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          border: Border(
            top: BorderSide(color: AppColors.divider),
          ),
        ),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
        child: SafeArea(top: false, child: child),
      );
    }

    // Sold listings: the buyer and the seller get a Track order entry
    // to the paid order; everyone else gets the disabled button.
    if (listing.status != ListingStatus.live) {
      return bar(
        _SoldAction(listing: listing, uid: uid, isSeller: isSeller),
      );
    }

    // Seller: jump to the offers received on this listing.
    if (isSeller) {
      return bar(
        TregaButton(
          label: 'Manage Offers',
          onPressed: () => Navigator.of(context).pushNamed(
            BidsOffersScreen.routeName,
            arguments: const BidsOffersArgs(initialTab: 1),
          ),
        ),
      );
    }

    // Buyer: react to their own offer state on this listing.
    return StreamBuilder<List<Bid>>(
      stream: uid == null
          ? null
          : ref
              .read(firestoreServiceProvider)
              .watchMyBidsForListing(uid, listing.id),
      builder: (context, snap) {
        final bids = snap.data ?? [];
        Bid? open;
        Bid? accepted;
        for (final b in bids) {
          if (b.status == BidStatus.accepted) accepted ??= b;
          if (b.status == BidStatus.open) open ??= b;
        }

        // Winner: the only buyer who gets a Buy Now button, at the
        // accepted price, goes to checkout to enter the delivery address.
        if (accepted != null) {
          final amount = accepted.amount;
          return bar(
            TregaButton(
              label: 'Buy Now at ${formatINR(amount)}',
              onPressed: () => Navigator.of(context).pushNamed(
                CheckoutScreen.routeName,
                arguments: CheckoutArgs(bidId: accepted!.id),
              ),
            ),
          );
        }

        // Someone else's offer was accepted: sale in progress.
        if (listing.acceptedBidId != null) {
          return bar(
            const TregaButton(
              label: 'Offer accepted: sale in progress',
              onPressed: null,
            ),
          );
        }

        // Own offer still open: wait for the seller.
        if (open != null) {
          return bar(
            TregaButton(
              label: 'Offer of ${formatINR(open.amount)} sent, '
                  'awaiting the seller',
              secondary: true,
              onPressed: null,
            ),
          );
        }

        // No offer (or last one was rejected): the single buyer action.
        // Keyed so the first-run tour can point at the real button.
        final rejected = bids.any((b) => b.status == BidStatus.rejected);
        return bar(
          KeyedSubtree(
            key: TourKeys.offerButton,
            child: TregaButton(
              label: rejected ? 'Offer again' : 'Make an Offer',
              onPressed: () => _makeOffer(context, listing),
            ),
          ),
        );
      },
    );
  }

  /// Shares the listing marketplace-style: title, price, condition and a
  /// link that opens the listing, in the app when Trega is installed
  /// (Android App Links for listings.trega.in, trega:// deep link),
  /// otherwise the public web listing page on listings.trega.in.
  Future<void> _shareListing(
      BuildContext shareBtnContext, Listing listing) async {
    final expressConfig = ref.read(expressConfigProvider).valueOrNull ??
        ExpressDeliveryConfig.defaults;
    final express = expressConfig.isCityEligible(listing.city);
    final city = listing.city.trim();
    final link = 'https://listings.trega.in/l/${listing.id}';
    final text = StringBuffer()
      ..writeln(
        '${listing.product.title}, ${formatINR(listing.price)} on Trega',
      )
      ..writeln('Condition: ${listing.product.condition.label}'
          '${city.isNotEmpty ? ' · $city' : ''}'
          '${express ? ' · Trega Express (next-day delivery)' : ''}')
      ..write('View it here: $link');
    try {
      // share_plus 10.x on iOS throws PlatformException
      // ("sharePositionOrigin: argument must be set") unless the sheet is
      // anchored to a non-zero rect inside the source view, anchor it to
      // the share button itself.
      // NOTE: never pass `subject` either, share_plus 10.1.4's iOS code
      // does setValue:forKey:@"subject" on UIActivityViewController, which
      // throws and kills the share sheet. The title is already the first
      // line of the shared text, so nothing is lost.
      final box = shareBtnContext.findRenderObject() as RenderBox?;
      await Share.share(
        text.toString(),
        sharePositionOrigin:
            box == null ? null : box.localToGlobal(Offset.zero) & box.size,
      );
    } catch (e) {
      // Last-resort fallback, the sheet still failed: surface what iOS
      // said, and copy the link so the user can paste it into any chat
      // instead of hitting a dead end.
      debugPrint('Share failed: $e');
      if (!mounted) return;
      await showTregaToast(
        context,
        'Share failed: $e',
        title: 'Share sheet unavailable',
        kind: TregaToastKind.error,
      );
      // Fallback: the listing link is still useful on its own, copy it
      // so the user can paste it into any chat instead of hitting a dead
      // end.
      await Clipboard.setData(ClipboardData(text: link));
    }
  }
}

class _VerifiedPill extends StatelessWidget {
  const _VerifiedPill();

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: const BoxDecoration(
        color: AppColors.primarySoft,
        borderRadius: BorderRadius.all(Radius.circular(999)),
      ),
      child: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            PhosphorIconsRegular.sealCheck,
            size: 14,
            color: AppColors.primaryDark,
          ),
          SizedBox(width: 4),
          Text(
            'Verified seller',
            style: TextStyle(
              color: AppColors.primaryDark,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

/// Streams the seller's public profile (`users/{uid}`) for the card.
class _SellerInfo extends ConsumerWidget {
  final String sellerId;

  const _SellerInfo({required this.sellerId});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sellerAsync =
        ref.watch(firestoreServiceProvider).watchUser(sellerId);
    return StreamBuilder(
      stream: sellerAsync,
      builder: (context, snap) {
        final seller = snap.data;
        final name =
            (seller?.name.isNotEmpty ?? false) ? seller!.name : 'Seller';
        final verified = seller?.isVerifiedSeller ?? false;
        final kycVerified = seller?.isKycVerified ?? false;
        final memberSince = seller?.joinedAt;
        return Container(
          padding: const EdgeInsets.all(16),
          // NOTE: not const, Border.all has no const constructor.
          decoration: BoxDecoration(
            color: AppColors.surface,
            borderRadius: BorderRadius.all(Radius.circular(24)),
            border: Border.all(color: AppColors.divider),
          ),
          child: Row(
              children: [
                // The seller's profile photo when set, previously this
                // always showed the placeholder icon even though
                // `avatarUrl` was already on the profile. Cached: the
                // old NetworkImage saved nothing on the phone, so
                // every open re-downloaded the photo. Decoded at
                // 200px, plenty for a 48px circle. No disk-cache cap
                // on purpose: the disk file is shared with the
                // full-screen photo view by URL, and capping it would
                // soften that view.
                if (seller?.avatarUrl?.isNotEmpty ?? false)
                  TregaNetworkImage(
                    imageUrl: seller!.avatarUrl!,
                    memCacheWidth: 200,
                    memCacheHeight: 200,
                    imageBuilder: (context, imageProvider) =>
                        CircleAvatar(
                      radius: 24,
                      backgroundColor: AppColors.primarySoft,
                      backgroundImage: imageProvider,
                    ),
                    placeholder: (context, url) => const CircleAvatar(
                      radius: 24,
                      backgroundColor: AppColors.primarySoft,
                      child: Icon(PhosphorIconsRegular.user,
                          color: AppColors.primary),
                    ),
                    errorWidget: (context, url, error) =>
                        const CircleAvatar(
                      radius: 24,
                      backgroundColor: AppColors.primarySoft,
                      child: Icon(PhosphorIconsRegular.user,
                          color: AppColors.primary),
                    ),
                  )
                else
                  const CircleAvatar(
                    radius: 24,
                    backgroundColor: AppColors.primarySoft,
                    child: Icon(PhosphorIconsRegular.user,
                        color: AppColors.primary),
                  ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          if (verified) ...[
                            const SizedBox(width: 4),
                            const Icon(PhosphorIconsRegular.sealCheck,
                                size: 16, color: AppColors.primary,),
                          ],
                        ],
                      ),
                      RatingStars(
                        ratingAvg: seller?.ratingAvg ?? 0,
                        ratingCount: seller?.ratingCount ?? 0,
                        size: 14,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        _sellerTrustLine(
                          completedSales: seller?.completedSales ?? 0,
                          memberSince: memberSince,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      if (kycVerified) ...[
                        const SizedBox(height: 6),
                        const Row(
                          children: [_VerifiedPill()],
                        ),
                      ],
                    ],
                  ),
                ),
                // NOTE: no chat affordance, negotiation happens via bids/offers.
                // Safety menu (Guideline 1.2): report or block this
                // seller. Hidden on the seller's own listing and
                // when signed out.
                _SellerSafetyMenu(sellerId: sellerId, sellerName: name),
              ],
            ),
        );
      },
    );
  }

  /// "12 completed sales · Member since Nov 2026", dropping parts
  /// that have no data yet instead of printing zeroes.
  String _sellerTrustLine({
    required int completedSales,
    required DateTime? memberSince,
  }) {
    final parts = <String>[
      if (completedSales > 0)
        '$completedSales completed ${completedSales == 1 ? 'sale' : 'sales'}',
      if (memberSince != null)
        'Member since ${_monthYear(memberSince)}',
    ];
    if (parts.isEmpty) return 'New seller on Trega';
    return parts.join(' · ');
  }

  String _monthYear(DateTime d) {
    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    return '${months[d.month - 1]} ${d.year}';
  }
}

/// Overflow menu on the seller card: report the seller, or block
/// and unblock them. Blocking pops back to the feed, where the
/// seller's listings are now hidden.
class _SellerSafetyMenu extends ConsumerWidget {
  final String sellerId;
  final String sellerName;

  const _SellerSafetyMenu({
    required this.sellerId,
    required this.sellerName,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final uid = ref.watch(currentUidProvider);
    if (uid == null || uid == sellerId) return const SizedBox.shrink();
    final blockedUids =
        ref.watch(blockedUidsProvider).valueOrNull ?? const <String>{};
    final isBlocked = blockedUids.contains(sellerId);
    return PopupMenuButton<String>(
      icon: const Icon(
        PhosphorIconsRegular.dotsThree,
        color: AppColors.textSecondary,
      ),
      tooltip: 'Seller options',
      onSelected: (value) async {
        if (value == 'report') {
          await reportUserFlow(
            context,
            ref,
            targetUid: sellerId,
            targetName: sellerName,
          );
        } else if (value == 'block') {
          final blocked = await confirmAndBlockUser(
            context,
            ref,
            targetUid: sellerId,
            targetName: sellerName,
          );
          if (blocked && context.mounted) {
            Navigator.of(context).maybePop();
          }
        } else if (value == 'unblock') {
          await confirmAndUnblockUser(
            context,
            ref,
            targetUid: sellerId,
            targetName: sellerName,
          );
        }
      },
      itemBuilder: (context) => [
        const PopupMenuItem<String>(
          value: 'report',
          child: Row(
            children: [
              Icon(PhosphorIconsRegular.flag, size: 18),
              SizedBox(width: 10),
              Text('Report seller'),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: isBlocked ? 'unblock' : 'block',
          child: Row(
            children: [
              const Icon(PhosphorIconsRegular.prohibit, size: 18),
              const SizedBox(width: 10),
              Text(isBlocked ? 'Unblock seller' : 'Block seller'),
            ],
          ),
        ),
      ],
    );
  }
}

/// Masked serial line: "IMEI ....1234" for phones, "Serial ....1234"
/// otherwise. The full serial never reaches buyers. The note claims
/// only that the format was checked at listing time, never that the
/// device itself is genuine.
class _SerialLine extends StatelessWidget {
  final Listing listing;

  const _SerialLine({required this.listing});

  @override
  Widget build(BuildContext context) {
    final isPhone = listing.product.categoryId == 'mobiles';
    final label = isPhone ? 'IMEI' : 'Serial';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: AppColors.tileBackground,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(
            PhosphorIconsRegular.fingerprint,
            size: 18,
            color: AppColors.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$label ${listing.serialMasked!.trim()}',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                ),
                const SizedBox(height: 2),
                Text(
                  'Format checked by Trega. Match it against the '
                  'device when your order arrives. This does not '
                  'confirm the device is genuine.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Page skeleton for a cold listing open (deep link, no cached
/// listing object): espresso hero block plus cream sheet lines, in
/// the real layout, so the page never flashes a blank spinner.
class _ListingDetailSkeleton extends StatelessWidget {
  const _ListingDetailSkeleton();

  @override
  Widget build(BuildContext context) {
    return TregaScaffold(
      appBar: TregaAppBar(),
      backgroundColor: AppColors.surface,
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            height: 280,
            decoration: BoxDecoration(
              gradient: AppGradients.headerEspresso,
            ),
            child: const Padding(
              padding: EdgeInsets.all(20),
              child: ShimmerBox(
                height: 240,
                borderRadius: BorderRadius.all(Radius.circular(24)),
              ),
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 24, 20, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ShimmerBox(width: 120, height: 22),
                SizedBox(height: 14),
                ShimmerBox(width: double.infinity, height: 26),
                SizedBox(height: 8),
                ShimmerBox(width: 180, height: 26),
                SizedBox(height: 18),
                ShimmerBox(width: 150, height: 34),
                SizedBox(height: 22),
                ShimmerBox(width: double.infinity, height: 84),
                SizedBox(height: 18),
                ShimmerBox(width: double.infinity, height: 14),
                SizedBox(height: 8),
                ShimmerBox(width: double.infinity, height: 14),
                SizedBox(height: 8),
                ShimmerBox(width: 220, height: 14),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Amount-entry bottom sheet for bids/offers. Returns the entered amount.
class _OfferSheet extends StatefulWidget {
  final double price;

  const _OfferSheet({required this.price});

  @override
  State<_OfferSheet> createState() => _OfferSheetState();
}

class _OfferSheetState extends State<_OfferSheet> {
  final _amountController = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _amountController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Content for showGlassSheet, the sheet provides the drag pill,
    // outer padding and keyboard inset handling.
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Make an offer',
            style: Theme.of(context).textTheme.titleLarge,),
        const SizedBox(height: 4),
        Text(
          'Asking price: ${formatINR(widget.price)}. The seller can '
          'accept or reject, no chat needed.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _amountController,
          keyboardType: TextInputType.number,
          autofocus: true,
          decoration: InputDecoration(
            labelText: 'Your offer',
            prefixText: '₹ ',
            hintText: '${(widget.price * 0.9).round()}',
            errorText: _error,
          ),
        ),
        const SizedBox(height: 16),
        TregaButton(
          label: 'Send offer',
          onPressed: () {
            final amount =
                double.tryParse(_amountController.text.trim());
            if (amount == null || amount <= 0) {
              setState(() => _error = 'Enter a valid amount.');
              return;
            }
            Navigator.of(context).pop(amount);
          },
        ),
      ],
    );
  }
}

/// Dark backing chip behind a hero overlay icon, so white line
/// icons stay readable on any photo, light or busy. The chip
/// is the 44dp tap target frame; the button inside keeps its
/// own semantics and tooltip.
class _HeroActionChip extends StatelessWidget {
  final Widget child;

  const _HeroActionChip({required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 44,
      height: 44,
      margin: const EdgeInsets.symmetric(horizontal: 3),
      decoration: BoxDecoration(
        color: AppColors.espresso.withValues(alpha: 0.55),
        shape: BoxShape.circle,
      ),
      child: IconTheme(
        data: const IconThemeData(color: Colors.white, size: 22),
        child: child,
      ),
    );
  }
}

/// Bottom sheet for reporting a listing: fixed reasons, no free text.
class _ReportSheet extends StatelessWidget {
  const _ReportSheet();

  static const _reasons = [
    ('Spam or misleading', PhosphorIconsRegular.flag),
    ('Fraud or scam', PhosphorIconsRegular.warning),
    ('Inappropriate content', PhosphorIconsRegular.prohibit),
    ('Wrong category', PhosphorIconsRegular.squaresFour),
  ];

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    // The Cupertino modal sheet provides no Material ancestor,
    // and ListTile throws without one. In release that throw
    // renders as the grey error box that filled this sheet.
    // The Material wrapper restores the ink surface the reason
    // rows need, so the options render as tappable rows.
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
            Text('Report listing', style: textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(
              "What's wrong with this listing? Our team will review it.",
              style: textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            for (final (label, icon) in _reasons)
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

/// Action for a non-live listing: the buyer or seller of a sold item
/// gets a Track order button to the paid order, everyone else (and
/// signed-out viewers) gets the disabled sold button. The order lookup
/// reuses the same single-field streams as the Bids & Offers paid-card
/// join, so no new query or index is needed.
class _SoldAction extends ConsumerWidget {
  final Listing listing;
  final String? uid;
  final bool isSeller;

  const _SoldAction({
    required this.listing,
    required this.uid,
    required this.isSeller,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    const soldButton =
        TregaButton(label: 'This item is sold', onPressed: null);
    final viewer = uid;
    if (viewer == null) return soldButton;
    final stream = isSeller
        ? ref.watch(firestoreServiceProvider).watchSellerOrders(viewer)
        : ref.watch(firestoreServiceProvider).watchMyOrders(viewer);
    return StreamBuilder<List<Order>>(
      stream: stream,
      builder: (context, snap) {
        Order? paid;
        for (final o in snap.data ?? const <Order>[]) {
          if (o.listing.id == listing.id && o.paymentStatus == 'SUCCESS') {
            paid = o;
            break;
          }
        }
        if (paid == null) return soldButton;
        final orderId = paid.id;
        return TregaButton(
          label: 'Track order',
          onPressed: () => Navigator.of(context).pushNamed(
            OrderTrackingScreen.routeName,
            arguments: orderId,
          ),
        );
      },
    );
  }
}
