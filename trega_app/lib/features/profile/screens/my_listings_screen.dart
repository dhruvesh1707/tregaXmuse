import 'package:flutter/material.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:geocoding/geocoding.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/marketplace/fee_config.dart';
import '../../../core/models/listing.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/widgets/glass_dialog.dart';
import '../../../core/widgets/glass_sheet.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/price_drop_pill.dart';
import '../../../core/widgets/trega_button.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/widgets/trega_app_bar.dart';
import '../../../core/utils/format.dart';
import '../../../core/utils/pincode_lookup.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/status_chip.dart';
import '../../../core/widgets/trega_toast.dart';
import '../../../core/widgets/trega_network_image.dart';
import '../../listing_detail/screens/listing_detail_screen.dart';
import '../../listing_detail/widgets/listing_distance.dart';
import '../../sell/screens/sell_flow_screen.dart';

/// "My Listings", everything the signed-in user is selling, across all
/// statuses (live → sold, plus draft/flagged edge cases).
///
/// Also the only place the seller can see their private pickup address
/// (stored under `listings/{id}/private/details`, never public).
class MyListingsScreen extends ConsumerStatefulWidget {
  static const String routeName = '/profile/listings';

  const MyListingsScreen({super.key});

  @override
  ConsumerState<MyListingsScreen> createState() =>
      _MyListingsScreenState();
}

class _MyListingsScreenState extends ConsumerState<MyListingsScreen> {
  /// Bumped on retry so the listings stream resubscribes.
  int _streamNonce = 0;

  ({Color bg, Color fg, String label}) _chipFor(ListingStatus status) {
    switch (status) {
      case ListingStatus.draft:
        return (
          bg: const Color(0xFFEEEEEE),
          fg: const Color(0xFF616161),
          label: 'Draft'
        );
      case ListingStatus.pending:
        return (
          bg: AppColors.accentSoft,
          fg: AppColors.textPrimary,
          label: 'In review'
        );
      case ListingStatus.live:
        return (
          bg: const Color(0xFFE8F5E9),
          fg: AppColors.success,
          label: 'Live'
        );
      case ListingStatus.sold:
        return (
          bg: AppColors.primarySoft,
          fg: AppColors.primaryDark,
          label: 'Sold'
        );
      case ListingStatus.archived:
        return (
          bg: AppColors.tileBackground,
          fg: AppColors.textSecondary,
          label: 'Archived'
        );
      case ListingStatus.rejected:
        return (
          bg: const Color(0xFFFDECEA),
          fg: AppColors.error,
          label: 'Rejected'
        );
    }
  }

  Future<void> _confirmDelete(
      BuildContext context, WidgetRef ref, Listing listing,) async {
    final confirmed = await showGlassDialog<bool>(
      context: context,
      builder: (ctx) => GlassDialog(
        title: const Text('Delete listing?'),
        content: Text(
            '“${listing.product.title}” will be permanently removed. This can’t be undone.',),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Keep'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            style: TextButton.styleFrom(
                foregroundColor: AppColors.error,),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    try {
      await ref
          .read(functionsServiceProvider)
          .deleteOwnListing(listingId: listing.id);
      if (!context.mounted) return;
      await showTregaToast(
        context,
        '“${listing.product.title}” is gone for good.',
        title: 'Listing deleted',
        kind: TregaToastKind.info,
      );
    } catch (e) {
      if (!context.mounted) return;
      await showTregaToast(
        context,
        functionsErrorMessage(e,
            fallback:
                'Could not delete this listing right now. Try again.',),
        title: 'Something went wrong',
        kind: TregaToastKind.error,
      );
    }
  }

  void _showPickupAddress(
      BuildContext context, WidgetRef ref, String listingId,) {
    showGlassDialog(
      context: context,
      builder: (ctx) => GlassDialog(
        title: const Text('Pickup address'),
        content: StreamBuilder<Map<String, dynamic>?>(
          stream: ref
              .read(firestoreServiceProvider)
              .watchListingPrivateDetails(listingId),
          builder: (context, snap) {
            if (snap.connectionState == ConnectionState.waiting) {
              return const SizedBox(
                height: 64,
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final raw = snap.data?['pickupAddress'];
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _formatPickupAddress(raw),
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(PhosphorIconsRegular.lock,
                        size: 14,
                        color: AppColors.textSecondary,),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Only you and the Trega team can see this, buyers never see your address.',
                        style:
                            Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ],
            );
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final uid = ref.watch(currentUidProvider);
    final service = ref.watch(firestoreServiceProvider);

    return TregaScaffold(
      appBar: TregaAppBar(title: const Text('My Listings')),
      body: uid == null
          ? const EmptyState(
              icon: PhosphorIconsRegular.package,
              title: 'Not signed in',
              subtitle: 'Sign in to see the items you’re selling.',
            )
          : StreamBuilder<List<Listing>>(
              key: ValueKey(_streamNonce),
              stream: service.watchSellerListings(uid),
              builder: (context, snap) {
                if (snap.connectionState == ConnectionState.waiting) {
                  return ListView(
                    padding: const EdgeInsets.all(16),
                    children: const [
                      RowSkeleton(),
                      SizedBox(height: 12),
                      RowSkeleton(),
                      SizedBox(height: 12),
                      RowSkeleton(),
                    ],
                  );
                }
                if (snap.hasError) {
                  return errorStateFor(
                    snap.error!,
                    title: 'Couldn\'t load your listings',
                    onRetry: () => setState(() => _streamNonce++),
                  );
                }
                final listings = snap.data ?? [];
                if (listings.isEmpty) {
                  return EmptyState(
                    icon: PhosphorIconsRegular.package,
                    title: 'No listings yet',
                    subtitle:
                        'Sell your pre-owned gear in 30 seconds, photos, details, price, done.',
                    actionLabel: 'Sell an item',
                    onAction: () => Navigator.of(context)
                        .pushNamed(SellFlowScreen.routeName),
                  );
                }
                return ListView.separated(
                  padding: const EdgeInsets.all(16),
                  itemCount: listings.length,
                  separatorBuilder: (_, __) =>
                      const SizedBox(height: 12),
                  itemBuilder: (context, i) {
                    final listing = listings[i];
                    final chip = _chipFor(listing.status);
                    final photo =
                        listing.product.imageUrls.isNotEmpty
                            ? listing.product.imageUrls.first
                            : null;
                    // Sold and archived listings stay for order records,
                    // and an accepted offer reserves the listing for the
                    // buyer until they pay, so none of those can be
                    // deleted. The server enforces the same guards.
                    final canDelete =
                        listing.status != ListingStatus.sold &&
                            listing.status != ListingStatus.archived &&
                            listing.acceptedBidId == null;
                    return Entrance(
                      key: ValueKey('my-listing-${listing.id}'),
                      index: i % 8,
                      child: Slidable(
                      key: ValueKey(listing.id),
                      // Swipe right for the pickup address, left to delete.
                      startActionPane: ActionPane(
                        motion: const DrawerMotion(),
                        extentRatio: 0.3,
                        children: [
                          SlidableAction(
                            onPressed: (_) => _showPickupAddress(
                                context, ref, listing.id,),
                            backgroundColor: AppColors.primary,
                            foregroundColor: Colors.white,
                            icon: PhosphorIconsRegular.mapPin,
                            label: 'Address',
                            borderRadius:
                                BorderRadius.circular(24),
                          ),
                        ],
                      ),
                      endActionPane: ActionPane(
                        motion: const DrawerMotion(),
                        extentRatio: 0.3,
                        children: [
                          if (canDelete)
                            SlidableAction(
                              onPressed: (_) => _confirmDelete(
                                  context, ref, listing,),
                              backgroundColor: AppColors.error,
                              foregroundColor: Colors.white,
                              icon: PhosphorIconsRegular.trash,
                              label: 'Delete',
                              borderRadius:
                                  BorderRadius.circular(24),
                            ),
                        ],
                      ),
                      // Pressable is constraint-transparent and only
                      // listens for taps, so the Slidable swipe gestures
                      // and vertical scrolling are untouched.
                      child: Pressable(
                        child: Container(
                          decoration: BoxDecoration(
                            // NOTE: not const, Border.all has no const constructor.
                            borderRadius: BorderRadius.circular(24),
                            color: AppColors.surface,
                            border: Border.all(color: AppColors.divider),
                            boxShadow: AppShadows.soft,
                          ),
                          child: Material(
                            color: Colors.transparent,
                            child: InkWell(
                              borderRadius: BorderRadius.circular(24),
                              onTap: () => Navigator.of(context).pushNamed(
                                ListingDetailScreen.routeName,
                                arguments: ListingDetailArgs(
                                  listingId: listing.id,
                                  initial: listing,
                                ),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(12),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.start,
                                  children: [
                                    Row(
                            crossAxisAlignment:
                                CrossAxisAlignment.start,
                            children: [
                              ClipRRect(
                                borderRadius:
                                    BorderRadius.circular(16),
                                child: photo != null
                                    ? TregaNetworkImage(
                                        imageUrl: photo,
                                        width: 72,
                                        height: 72,
                                        fit: BoxFit.cover,
                                        errorWidget: (_, __, ___) =>
                                            _thumbFallback(),
                                      )
                                    : _thumbFallback(),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      listing.product.title,
                                      maxLines: 2,
                                      overflow:
                                          TextOverflow.ellipsis,
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleSmall,
                                    ),
                                    const SizedBox(height: 4),
                                    Row(
                                      children: [
                                        Text(
                                          formatINR(listing.price),
                                          style: Theme.of(context)
                                              .textTheme
                                              .titleMedium
                                              ?.copyWith(
                                                  color:
                                                      AppColors.primary,),
                                        ),
                                        if (hasPriceDrop(
                                          price: listing.price,
                                          previousPrice:
                                              listing.previousPrice,
                                        )) ...[
                                          const SizedBox(width: 6),
                                          Flexible(
                                            child: Text(
                                              formatINR(
                                                  listing.previousPrice!,),
                                              maxLines: 1,
                                              overflow:
                                                  TextOverflow.ellipsis,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .bodySmall
                                                  ?.copyWith(
                                                    decoration:
                                                        TextDecoration
                                                            .lineThrough,
                                                    color: AppColors
                                                        .textSecondary,
                                                  ),
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                    const SizedBox(height: 4),
                                    Text(
                                      '${listing.viewsCount} views • ${timeAgo(listing.createdAt)}',
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall,
                                    ),
                                  ],
                                ),
                              ),
                              StatusChip(
                                label: chip.label,
                                background: chip.bg,
                                foreground: chip.fg,
                              ),
                              if (canDelete)
                                IconButton(
                                  onPressed: () => _confirmDelete(
                                      context, ref, listing,),
                                  tooltip: 'Delete listing',
                                  constraints: const BoxConstraints(
                                      minWidth: 44, minHeight: 44),
                                  icon: const Icon(
                                    PhosphorIconsRegular.trash,
                                    color: AppColors.error,
                                  ),
                                ),
                            ],
                                    ),
                                    _ListingCardFooter(listing: listing),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                        ),
                      ),
                    );
                  },
                );
              },
            ),
    );
  }

  Widget _thumbFallback() {
    return Container(
      width: 72,
      height: 72,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        // Matches the real photo's ClipRRect(16) corner radius.
        borderRadius: BorderRadius.circular(16),
        color: AppColors.tileBackground,
      ),
      child:
          const Icon(PhosphorIconsRegular.image, color: AppColors.primary),
    );
  }

  /// Formats the stored pickup address. New listings store a structured
  /// map (`line1`, `line2`, `city`, `state`, `pincode`); older ones may
  /// still hold a plain string.
  String _formatPickupAddress(Object? raw) {
    if (raw is Map) {
      final line1 = (raw['line1'] ?? '').toString().trim();
      final line2 = (raw['line2'] ?? '').toString().trim();
      final city = (raw['city'] ?? '').toString().trim();
      final state = (raw['state'] ?? '').toString().trim();
      final pin = (raw['pincode'] ?? '').toString().trim();
      final lines = <String>[
        if (line1.isNotEmpty) line1,
        if (line2.isNotEmpty) line2,
        [
          if (city.isNotEmpty) city,
          if (state.isNotEmpty) state,
        ].join(', ') +
            (pin.isNotEmpty ? ', $pin' : ''),
      ].where((l) => l.trim().isNotEmpty && l.trim() != ',').toList();
      if (lines.isNotEmpty) return lines.join('\n');
    } else if (raw is String && raw.trim().isNotEmpty) {
      return raw.trim();
    }
    return 'No pickup address saved for this listing.';
  }
}

/// Card footer: review status in plain words plus the seller edit
/// actions (price, pickup). Price edits go through the
/// `editListingPrice` callable, which stamps the previous price and
/// notifies buyers who saved the listing; pickup edits go through
/// `updateListingPickup`. Booked orders keep their own snapshot
/// and are never touched by a pickup edit.
class _ListingCardFooter extends ConsumerWidget {
  final Listing listing;

  const _ListingCardFooter({required this.listing});

  bool get _editable =>
      listing.status == ListingStatus.live ||
      listing.status == ListingStatus.pending;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (listing.status == ListingStatus.pending ||
            listing.status == ListingStatus.rejected)
          _ReviewStatusNote(listing: listing),
        if (_editable) ...[
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _CardActionButton(
                  label: 'Edit price',
                  icon: PhosphorIconsRegular.wallet,
                  onTap: () => showGlassSheet<void>(
                    context: context,
                    builder: (_) => _EditPriceSheet(listing: listing),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _CardActionButton(
                  label: 'Edit pickup',
                  icon: PhosphorIconsRegular.mapPin,
                  onTap: () => showGlassSheet<void>(
                    context: context,
                    builder: (_) => _EditPickupSheet(listing: listing),
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Small pill action inside a listing card. Row-centered label
/// with a 44pt minimum height, never Center/Align.
class _CardActionButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final VoidCallback onTap;

  const _CardActionButton({
    required this.label,
    required this.icon,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    const radius = BorderRadius.all(Radius.circular(999));
    return Pressable(
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Material(
          color: AppColors.tileBackground,
          borderRadius: radius,
          child: InkWell(
            borderRadius: radius,
            onTap: onTap,
            child: Padding(
              padding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 16, color: AppColors.primary),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: AppColors.primaryDark,
                        fontWeight: FontWeight.w700,
                        fontSize: 13,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Plain-words review status for pending and rejected listings.
///
/// Reads `reviewFlags` and `rejectionReason` straight from the
/// listing document: both are server-written fields, and reading
/// the raw doc keeps this note correct even before the app model
/// carries them. Flag codes never reach the seller as-is.
class _ReviewStatusNote extends ConsumerWidget {
  final Listing listing;

  const _ReviewStatusNote({required this.listing});

  static String _friendlyFlag(String flag) {
    switch (flag) {
      case 'duplicate_photo':
        return 'Your photos look similar to another listing. Our '
            'team is checking them.';
      case 'duplicate_serial':
        return 'The serial number matches another listing. Our '
            'team is checking it.';
      case 'new_seller_high_value':
        return 'This is a high value listing from a new seller, so '
            'our team is checking it first.';
      case 'price_below_market':
        return 'The price is much lower than similar listings, so '
            'our team is checking it first.';
      case 'missing_video':
        return 'A video of the item is missing. Listings need a '
            'short video of the actual item.';
      case 'location_unverified':
        return 'The pickup location was typed in instead of '
            'captured with GPS.';
      default:
        return 'Our team is reviewing this listing.';
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final db = ref.watch(firestoreProvider);
    return StreamBuilder<Map<String, dynamic>?>(
      stream: db
          .collection('listings')
          .doc(listing.id)
          .snapshots()
          .map((doc) => doc.data()),
      builder: (context, snap) {
        final data = snap.data;
        final textTheme = Theme.of(context).textTheme;
        String message;
        if (listing.status == ListingStatus.rejected) {
          final reason = (data?['rejectionReason'] as String?)?.trim();
          message = (reason != null && reason.isNotEmpty)
              ? reason
              : 'This listing was not approved. Fix the issue and '
                  'list it again, or contact support.';
        } else {
          final flags = (data?['reviewFlags'] as List?)
                  ?.whereType<String>()
                  .toList() ??
              const <String>[];
          message = flags.isEmpty
              ? 'In review. Our team is checking this listing before '
                  'it goes live.'
              : 'In review. ${flags.map(_friendlyFlag).join(' ')}';
        }
        return Container(
          margin: const EdgeInsets.only(top: 10),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: listing.status == ListingStatus.rejected
                ? const Color(0xFFFDECEA)
                : AppColors.accentSoft,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                listing.status == ListingStatus.rejected
                    ? PhosphorIconsRegular.xCircle
                    : PhosphorIconsRegular.warningCircle,
                size: 16,
                color: listing.status == ListingStatus.rejected
                    ? AppColors.error
                    : AppColors.primaryDark,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  style: textTheme.bodySmall?.copyWith(
                    color: listing.status == ListingStatus.rejected
                        ? AppColors.error
                        : AppColors.primaryDark,
                    height: 1.4,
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

/// Price edit sheet. Validates against the live minimum listing
/// price (the seller payout must stay positive), renders every
/// failure in the sheet, and saves through `editListingPrice`.
/// A drop notifies buyers who saved the listing, server-side.
class _EditPriceSheet extends ConsumerStatefulWidget {
  final Listing listing;

  const _EditPriceSheet({required this.listing});

  @override
  ConsumerState<_EditPriceSheet> createState() => _EditPriceSheetState();
}

class _EditPriceSheetState extends ConsumerState<_EditPriceSheet> {
  late final TextEditingController _controller;
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(
      text: widget.listing.price.toStringAsFixed(0),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving) return;
    final feeCfg =
        ref.read(feeConfigProvider).valueOrNull ?? FeeConfig.defaults;
    final minPrice = feeCfg.minListPrice;
    final value = double.tryParse(_controller.text.trim());
    String? error;
    if (value == null || value <= 0) {
      error = 'Enter a valid price.';
    } else if (value < minPrice) {
      error = 'Minimum listing price is ${formatINR(minPrice)}. '
          'The shared delivery fee needs covering.';
    } else if (value == widget.listing.price) {
      error = 'Enter a different price to save a change.';
    }
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    if (isDeviceOffline) {
      setState(
        () => _error = 'You are offline. Reconnect and try again.',
      );
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await ref.read(functionsServiceProvider).editListingPrice(
            listingId: widget.listing.id,
            price: value!,
          );
      if (!mounted) return;
      Navigator.of(context).pop();
      await showTregaToast(
        context,
        value < widget.listing.price
            ? 'Buyers who saved this listing will see the drop.'
            : 'Your listing now shows the new price.',
        title: 'Price updated',
        kind: TregaToastKind.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = functionsErrorMessage(
          e,
          fallback: 'Could not update the price. Try again.',
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Edit price', style: textTheme.titleLarge),
          const SizedBox(height: 4),
          Text(
            'Current price ${formatINR(widget.listing.price)}. '
            'Dropping the price alerts buyers who saved this listing.',
            style: textTheme.bodySmall,
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _controller,
            keyboardType: TextInputType.number,
            autofocus: true,
            decoration: InputDecoration(
              labelText: 'New price',
              prefixText: '₹ ',
              errorText: _error,
            ),
          ),
          const SizedBox(height: 16),
          TregaButton(
            label: _saving ? 'Saving...' : 'Save price',
            onPressed: _saving ? null : _save,
          ),
        ],
      ),
    );
  }
}

/// Pickup edit sheet: address fields plus an optional precise GPS
/// capture, saved through `updateListingPickup`.
///
/// Simpler than the sell flow capture on purpose: one best-fix
/// capture with the accuracy shown, reverse geocode only fills
/// empty fields, and a GPS pincode that disagrees with the typed
/// one is offered, never silently applied. Saving without GPS
/// keeps the address manual and the listing location unverified.
class _EditPickupSheet extends ConsumerStatefulWidget {
  final Listing listing;

  const _EditPickupSheet({required this.listing});

  @override
  ConsumerState<_EditPickupSheet> createState() => _EditPickupSheetState();
}

class _EditPickupSheetState extends ConsumerState<_EditPickupSheet> {
  final _line1 = TextEditingController();
  final _line2 = TextEditingController();
  final _city = TextEditingController();
  final _state = TextEditingController();
  final _pincode = TextEditingController();

  bool _prefilled = false;
  bool _saving = false;
  bool _locating = false;
  String? _error;
  LocationFixResult? _fix;
  String? _gpsPin;
  String? _gpsCity;
  String _lastFetchedPin = '';

  @override
  void dispose() {
    _line1.dispose();
    _line2.dispose();
    _city.dispose();
    _state.dispose();
    _pincode.dispose();
    super.dispose();
  }

  void _prefill(Map<String, dynamic>? details) {
    if (_prefilled) return;
    _prefilled = true;
    final raw = details?['pickupAddress'];
    if (raw is Map) {
      _line1.text = (raw['line1'] ?? '').toString();
      _line2.text = (raw['line2'] ?? '').toString();
      _city.text = (raw['city'] ?? '').toString();
      _state.text = (raw['state'] ?? '').toString();
      _pincode.text = (raw['pincode'] ?? '').toString();
    }
    if (_city.text.isEmpty) _city.text = widget.listing.city;
  }

  Future<void> _onPinChanged(String value) async {
    final pin = value.trim();
    if (pin == _lastFetchedPin ||
        !RegExp(r'^[1-9][0-9]{5}$').hasMatch(pin)) {
      return;
    }
    final result = await lookupCityState(pin);
    if (!mounted || result == null) return;
    _lastFetchedPin = pin;
    setState(() {
      if (_city.text.trim().isEmpty) _city.text = result.city;
      if (_state.text.trim().isEmpty) _state.text = result.state;
    });
  }

  Future<void> _useCurrentLocation() async {
    if (_locating) return;
    setState(() {
      _locating = true;
      _error = null;
    });
    final result = await captureBestFix();
    if (!mounted) return;
    if (!result.ok) {
      setState(() {
        _locating = false;
        _error = result.error;
      });
      return;
    }
    // Reverse geocode fills empty fields only. A disagreeing GPS
    // pincode is surfaced as a choice below, never overwritten.
    String? gpsPin;
    String? gpsCity;
    try {
      final places =
          await placemarkFromCoordinates(result.lat!, result.lng!);
      if (places.isNotEmpty) {
        final place = places.first;
        gpsPin = place.postalCode?.trim();
        gpsCity = (place.locality?.trim().isNotEmpty ?? false)
            ? place.locality!.trim()
            : place.subAdministrativeArea?.trim();
        if (_city.text.trim().isEmpty && (gpsCity?.isNotEmpty ?? false)) {
          _city.text = gpsCity!;
        }
        final state = place.administrativeArea?.trim();
        if (_state.text.trim().isEmpty && (state?.isNotEmpty ?? false)) {
          _state.text = state!;
        }
        if (_pincode.text.trim().isEmpty &&
            (gpsPin?.isNotEmpty ?? false)) {
          _pincode.text = gpsPin!;
        }
      }
    } catch (_) {
      // Geocoding is a convenience; the fix itself still counts.
    }
    if (!mounted) return;
    setState(() {
      _locating = false;
      _fix = result;
      _gpsPin = gpsPin;
      _gpsCity = gpsCity;
    });
  }

  String? _validate() {
    if (_line1.text.trim().length < 4) {
      return 'Enter your house or flat and street.';
    }
    if (_city.text.trim().isEmpty) return 'Enter your city.';
    if (_state.text.trim().isEmpty) return 'Enter your state.';
    if (!RegExp(r'^[1-9][0-9]{5}$').hasMatch(_pincode.text.trim())) {
      return 'Enter a valid 6-digit PIN code.';
    }
    return null;
  }

  Future<void> _save() async {
    if (_saving) return;
    final error = _validate();
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    if (isDeviceOffline) {
      setState(
        () => _error = 'You are offline. Reconnect and try again.',
      );
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final fix = _fix;
      await ref.read(functionsServiceProvider).updateListingPickup(
            listingId: widget.listing.id,
            pickupAddress: {
              'line1': _line1.text.trim(),
              if (_line2.text.trim().isNotEmpty)
                'line2': _line2.text.trim(),
              'city': _city.text.trim(),
              'state': _state.text.trim(),
              'pincode': _pincode.text.trim(),
            },
            pickupLat: fix?.lat,
            pickupLng: fix?.lng,
            pickupAccuracyM: fix?.accuracyM,
            locationSource: fix != null && fix.ok ? 'gps' : 'manual',
          );
      if (!mounted) return;
      Navigator.of(context).pop();
      await showTregaToast(
        context,
        'New pickup details apply to future orders. Booked orders '
        'keep the address they were placed with.',
        title: 'Pickup updated',
        kind: TregaToastKind.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = functionsErrorMessage(
          e,
          fallback: 'Could not update the pickup. Try again.',
        );
      });
    }
  }

  Widget _field(
    TextEditingController controller,
    String label,
    TextInputType keyboardType, {
    ValueChanged<String>? onChanged,
  }) {
    return TextField(
      controller: controller,
      keyboardType: keyboardType,
      onChanged: onChanged,
      decoration: InputDecoration(labelText: label),
    );
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final fix = _fix;
    final pinConflict = fix != null &&
        fix.ok &&
        (_gpsPin?.isNotEmpty ?? false) &&
        _gpsPin != _pincode.text.trim();
    return StreamBuilder<Map<String, dynamic>?>(
      stream: ref
          .read(firestoreServiceProvider)
          .watchListingPrivateDetails(widget.listing.id),
      builder: (context, snap) {
        _prefill(snap.data);
        return SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Edit pickup', style: textTheme.titleLarge),
              const SizedBox(height: 4),
              Text(
                'Only you and the Trega team see this address. '
                'Buyers see the city and an approximate distance.',
                style: textTheme.bodySmall,
              ),
              const SizedBox(height: 16),
              _field(_line1, 'Flat / House no, Street',
                  TextInputType.streetAddress),
              const SizedBox(height: 12),
              _field(_line2, 'Landmark (optional)',
                  TextInputType.streetAddress),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: _field(_city, 'City', TextInputType.text),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: _field(_state, 'State', TextInputType.text),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _field(
                _pincode,
                'PIN code',
                TextInputType.number,
                onChanged: _onPinChanged,
              ),
              const SizedBox(height: 16),
              TregaButton(
                label: _locating
                    ? 'Getting your location...'
                    : 'Use current location',
                icon: PhosphorIconsRegular.mapPin,
                secondary: true,
                onPressed: _locating ? null : _useCurrentLocation,
              ),
              if (fix != null && fix.ok) ...[
                const SizedBox(height: 8),
                Text(
                  'Location captured, accurate to about '
                  '${fix.accuracyM!.round()} m.',
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.success,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
              if (pinConflict) ...[
                const SizedBox(height: 8),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.accentSoft,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'GPS suggests PIN $_gpsPin'
                        '${(_gpsCity?.isNotEmpty ?? false) ? ' ($_gpsCity)' : ''}. '
                        'Your typed PIN ${_pincode.text.trim()} stays '
                        'unless you switch.',
                        style: textTheme.bodySmall?.copyWith(
                          color: AppColors.primaryDark,
                        ),
                      ),
                      const SizedBox(height: 8),
                      TregaButton(
                        label: 'Use GPS PIN',
                        secondary: true,
                        expanded: false,
                        onPressed: () =>
                            setState(() => _pincode.text = _gpsPin!),
                      ),
                    ],
                  ),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: AppColors.error.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Text(
                    _error!,
                    style: textTheme.bodySmall?.copyWith(
                      color: AppColors.error,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 16),
              TregaButton(
                label: _saving ? 'Saving...' : 'Save pickup',
                onPressed: _saving ? null : _save,
              ),
            ],
          ),
        );
      },
    );
  }
}
