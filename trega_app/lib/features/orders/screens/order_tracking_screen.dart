import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart' hide Order;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';
import 'package:skeletonizer/skeletonizer.dart';
import 'package:timelines_plus/timelines_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/firebase/firebase_providers.dart';
import '../../../core/firebase/functions_service.dart';
import '../../../core/models/order.dart';
import '../../../core/models/parcel_size.dart';
import '../../../core/network/connectivity_service.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/widgets/error_state.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/trega_button.dart';
import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/order_thumbnail.dart';
import '../../../core/widgets/rating_stars.dart';
import '../../../core/widgets/status_chip.dart';
import '../../../core/widgets/trega_toast.dart';
import '../../checkout/screens/checkout_screen.dart';
import '../../home/providers/listing_providers.dart';
import '../../profile/screens/help_screen.dart';
import '../../support/screens/support_new_ticket_screen.dart';
import '../../../core/models/support_ticket.dart';
import 'dispute_screen.dart';

/// Espresso header zone: the solid espresso gradient behind a plain
/// [AppBar], so the automatic back button, title and actions keep
/// working exactly as before. Rounded bottom corners let the cream
/// body show through at the edges.
class _EspressoHeader extends StatelessWidget implements PreferredSizeWidget {
  final Widget title;
  final List<Widget>? actions;

  const _EspressoHeader({required this.title, this.actions});

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    return AppBar(
      title: title,
      actions: actions,
      centerTitle: true,
      backgroundColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
      foregroundColor: Colors.white,
      systemOverlayStyle: SystemUiOverlayStyle.light,
      titleTextStyle: Theme.of(context).textTheme.titleLarge?.copyWith(
            color: Colors.white,
          ),
      flexibleSpace: Container(
        decoration: BoxDecoration(
          gradient: AppGradients.headerEspresso,
          borderRadius: const BorderRadius.vertical(
            bottom: Radius.circular(24),
          ),
        ),
      ),
    );
  }
}

// ── Raw order fields ──────────────────────────────────────────────────────
//
// The Order model carries the core fields. The workflow fields below
// (statusHistory, paymentDeadline, courier delivery, fees, address)
// are read from the same Firestore document snapshot, so this screen
// shows the full order picture from one stream. Firestore persistence
// serves the cached document offline, and the offline banner says so.

DateTime? _rawDate(dynamic value) {
  if (value is Timestamp) return value.toDate();
  if (value is DateTime) return value;
  if (value is String) return DateTime.tryParse(value);
  if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
  return null;
}

class _HistoryEntry {
  final String status;
  final DateTime? at;
  final String by;
  final String? note;

  const _HistoryEntry({
    required this.status,
    required this.at,
    required this.by,
    required this.note,
  });
}

class _OrderExtras {
  final DateTime? paymentDeadline;
  final DateTime? acceptedAt;
  final DateTime? paidAt;
  final DateTime? courierDeliveredAt;
  final DateTime? buyerConfirmedAt;
  final String? deliveryProof;
  final DateTime? cancelledAt;
  final String? cancelReason;
  final double? buyerTotal;
  final Map<String, dynamic>? fees;
  final Map<String, dynamic>? deliveryAddress;
  final String? pickupScheduledDate;
  final List<_HistoryEntry> history;

  const _OrderExtras({
    required this.paymentDeadline,
    required this.acceptedAt,
    required this.paidAt,
    required this.courierDeliveredAt,
    required this.buyerConfirmedAt,
    required this.deliveryProof,
    required this.cancelledAt,
    required this.cancelReason,
    required this.buyerTotal,
    required this.fees,
    required this.deliveryAddress,
    required this.pickupScheduledDate,
    required this.history,
  });

  factory _OrderExtras.fromMap(Map<String, dynamic> data) {
    final rawHistory = data['statusHistory'];
    final history = <_HistoryEntry>[];
    if (rawHistory is List) {
      for (final item in rawHistory) {
        if (item is Map) {
          history.add(
            _HistoryEntry(
              status: item['status']?.toString() ?? '',
              at: _rawDate(item['at']),
              by: item['by']?.toString() ?? 'system',
              note: item['note']?.toString(),
            ),
          );
        }
      }
    }
    Map<String, dynamic>? asMap(dynamic value) {
      if (value is Map) {
        return value.map((k, v) => MapEntry(k.toString(), v));
      }
      return null;
    }

    return _OrderExtras(
      paymentDeadline: _rawDate(data['paymentDeadline']),
      acceptedAt: _rawDate(data['acceptedAt']),
      paidAt: _rawDate(data['paidAt']),
      courierDeliveredAt: _rawDate(data['courierDeliveredAt']),
      buyerConfirmedAt: _rawDate(data['buyerConfirmedAt']),
      deliveryProof: data['deliveryProof']?.toString(),
      cancelledAt: _rawDate(data['cancelledAt']),
      cancelReason: data['cancelReason']?.toString(),
      buyerTotal: (data['buyerTotal'] as num?)?.toDouble(),
      fees: asMap(data['fees']),
      deliveryAddress: asMap(data['deliveryAddress']),
      pickupScheduledDate: data['pickupScheduledDate']?.toString(),
      history: history,
    );
  }

  /// First history time for any of [statuses], optionally only from
  /// one actor. History is chronological, so the first match is the
  /// moment the step first happened.
  DateTime? historyTime(List<String> statuses, {String? by}) {
    for (final entry in history) {
      if (!statuses.contains(entry.status)) continue;
      if (by != null && entry.by != by) continue;
      if (entry.at != null) return entry.at;
    }
    return null;
  }

  bool hasHistory(String status) =>
      history.any((entry) => entry.status == status);
}

/// Short time-left text for a deadline: "5h 20m", "2d 3h", "45m".
String _timeLeftText(DateTime deadline, DateTime now) {
  final diff = deadline.difference(now);
  if (diff.isNegative) return 'ended';
  if (diff.inDays > 0) return '${diff.inDays}d ${diff.inHours % 24}h';
  if (diff.inHours > 0) return '${diff.inHours}h ${diff.inMinutes % 60}m';
  if (diff.inMinutes > 0) return '${diff.inMinutes}m';
  return 'under a minute';
}

/// Deadline with date, time, and time left, e.g.
/// "21 Dec, 3:30 PM (5h 20m left)".
String _deadlineText(DateTime deadline, DateTime now) {
  if (now.isAfter(deadline)) {
    return 'ended ${formatDayTime(deadline)}';
  }
  return '${formatDayTime(deadline)} (${_timeLeftText(deadline, now)} left)';
}

int _statusRank(OrderStatus status) {
  return switch (status) {
    OrderStatus.paymentPending => 0,
    OrderStatus.confirmed => 0,
    OrderStatus.pickupScheduled => 1,
    OrderStatus.pickedUp => 2,
    OrderStatus.inTransit => 3,
    OrderStatus.outForDelivery => 4,
    OrderStatus.delivered => 5,
    OrderStatus.cancelled => 99,
    OrderStatus.refunded => 99,
  };
}

/// Plain-language cancellation reason for both sides.
String _cancelReasonText(String? reason, {required bool isSeller}) {
  return switch (reason) {
    'payment_timeout' => isSeller
        ? 'The buyer did not pay within 24 hours, so this order was '
            'cancelled. Your listing is open for offers again.'
        : 'The 24 hour payment window ended without payment, so this '
            'order was cancelled. You can send a new offer on the listing.',
    'seller_cancelled' => isSeller
        ? 'You cancelled this accepted offer. Your listing is open for '
            'offers again.'
        : 'The seller cancelled this accepted offer. The listing is open '
            'for offers again.',
    _ => 'This order was cancelled.',
  };
}

/// Doorstep pickup + delivery tracking timeline for a single order.
///
/// Streams `orders/{orderId}` from Firestore. The cached document
/// renders offline (Firestore persistence), with the offline banner
/// naming it as saved data.
class OrderTrackingScreen extends ConsumerStatefulWidget {
  static const String routeName = '/orders/tracking';

  final String? orderId;

  const OrderTrackingScreen({super.key, this.orderId});

  @override
  ConsumerState<OrderTrackingScreen> createState() =>
      _OrderTrackingScreenState();
}

class _OrderTrackingScreenState extends ConsumerState<OrderTrackingScreen> {
  /// Bumped on retry so the [StreamBuilder] below gets a new key and
  /// resubscribes to a fresh order stream.
  int _nonce = 0;

  @override
  Widget build(BuildContext context) {
    final id = widget.orderId;
    if (id == null) {
      return TregaScaffold(
        appBar: const _EspressoHeader(title: Text('Track order')),
        body: TregaErrorState(
          title: 'Order not found',
          subtitle:
              'This order link is missing its order number. Go back and open the order from My Orders.',
          retryLabel: 'Go back',
          onRetry: () => Navigator.of(context).pop(),
        ),
      );
    }
    final stream = ref
        .watch(firestoreProvider)
        .collection('orders')
        .doc(id)
        .snapshots();
    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      key: ValueKey(_nonce),
      stream: stream,
      builder: (context, snap) {
        if (snap.hasError) {
          return TregaScaffold(
            appBar: const _EspressoHeader(title: Text('Track order')),
            body: errorStateFor(
              snap.error!,
              title: 'Couldn\'t load this order',
              onRetry: () => setState(() => _nonce++),
            ),
          );
        }
        if (snap.connectionState == ConnectionState.waiting &&
            !snap.hasData) {
          return const TregaScaffold(
            appBar: _EspressoHeader(title: Text('Track order')),
            body: _TrackingSkeleton(),
          );
        }
        final data = snap.data?.data();
        if (data == null) {
          return TregaScaffold(
            appBar: const _EspressoHeader(title: Text('Track order')),
            body: TregaErrorState(
              title: 'Order not found',
              subtitle:
                  'This order could not be found. It may have been removed. Go back and open it from My Orders.',
              retryLabel: 'Try again',
              onRetry: () => setState(() => _nonce++),
            ),
          );
        }
        final order = OrderFirestore.fromFirestore(data, id);
        final extras = _OrderExtras.fromMap(data);
        return _TrackingContent(order: order, extras: extras);
      },
    );
  }
}

/// Skeleton of the tracking layout while the order loads: header card,
/// banner, and timeline bones instead of a bare spinner.
class _TrackingSkeleton extends StatelessWidget {
  const _TrackingSkeleton();

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        const OfflineSavedBanner(
          message: 'You are offline, showing saved order details',
        ),
        Expanded(
          child: Skeletonizer(
            enabled: true,
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: const Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          SizedBox(width: 56, height: 56),
                          SizedBox(width: 12),
                          Expanded(child: Text('Order item title loading')),
                        ],
                      ),
                      SizedBox(height: 12),
                      Text('Order number and status loading here'),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(24),
                  ),
                  child: const Text('Next step for this order loading'),
                ),
                const SizedBox(height: 16),
                const Text('Timeline step one loading'),
                const SizedBox(height: 12),
                const Text('Timeline step two loading'),
                const SizedBox(height: 12),
                const Text('Timeline step three loading'),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

// ── Tracking content ──────────────────────────────────────────────────────

class _Step {
  final String label;
  final bool done;
  final bool current;
  final DateTime? time;
  final String? detail;

  const _Step({
    required this.label,
    required this.done,
    required this.current,
    this.time,
    this.detail,
  });
}

class _TrackingContent extends ConsumerStatefulWidget {
  final Order order;
  final _OrderExtras extras;

  const _TrackingContent({required this.order, required this.extras});

  @override
  ConsumerState<_TrackingContent> createState() =>
      _TrackingContentState();
}

class _TrackingContentState extends ConsumerState<_TrackingContent> {
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    // Countdowns (payment, parcel, support window) stay honest while
    // the screen is open, without waiting for a Firestore update.
    _ticker = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final order = widget.order;
    final extras = widget.extras;
    final now = DateTime.now();
    // Same title/photo resolution as the order list card: live listing
    // first, purchase-time snapshot when the listing is gone, and
    // "Listing unavailable" when neither exists, never a bare id.
    final listingAsync = ref.watch(listingDetailProvider(order.listing.id));
    final live = listingAsync.valueOrNull;
    final livePhoto = live != null && live.product.imageUrls.isNotEmpty
        ? live.product.imageUrls.first
        : null;
    final title = live?.product.title ??
        order.listingTitle ??
        (listingAsync.isLoading ? null : 'Listing unavailable');
    final photoUrl = livePhoto ?? order.listingPhotoUrl;
    final uid = ref.watch(currentUidProvider);
    final isBuyer = uid != null && uid == order.buyer.id;
    final isSeller = uid != null && uid == order.listing.seller.id;

    final paid = order.paymentStatus == 'SUCCESS';
    final rank = _statusRank(order.status);
    final terminal = order.status == OrderStatus.cancelled ||
        order.status == OrderStatus.refunded;
    final hasParcel = order.weightKg != null &&
        order.lengthCm != null &&
        order.breadthCm != null &&
        order.heightCm != null;
    final hasAwb = order.awbCode != null && order.awbCode!.isNotEmpty;
    final shipmentFailed = order.shipmentStatus == 'failed';
    final awaitingParcel = order.shipmentStatus == 'awaiting_parcel';
    final parcelDeadline = order.parcelDeadline;
    final parcelDeadlinePassed = awaitingParcel &&
        parcelDeadline != null &&
        now.isAfter(parcelDeadline);

    final deliveredAt = order.deliveredAt;
    final courierDeliveredAt = extras.courierDeliveredAt;
    final autoConfirmAt = courierDeliveredAt?.add(const Duration(hours: 48));
    // Support window start: buyer confirm time when set, else the
    // auto-confirm moment. Legacy orders carry only deliveredAt.
    final windowStart = deliveredAt ?? autoConfirmAt;
    final windowEnd = windowStart?.add(const Duration(hours: 72));
    final awaitingConfirm = isBuyer &&
        order.status == OrderStatus.delivered &&
        courierDeliveredAt != null &&
        deliveredAt == null &&
        extras.buyerConfirmedAt == null;
    // The buyer can report a problem as soon as the courier marks
    // delivered, even before confirming. The server enforces the
    // same deadline; this only decides whether the button shows.
    final canReport = isBuyer &&
        order.status == OrderStatus.delivered &&
        windowEnd != null &&
        now.isBefore(windowEnd) &&
        order.disputeStatus != 'open' &&
        order.disputeStatus != 'resolved';

    final steps = _buildSteps(
      order: order,
      extras: extras,
      now: now,
      isSeller: isSeller,
      paid: paid,
      rank: rank,
      terminal: terminal,
      hasParcel: hasParcel,
      hasAwb: hasAwb,
      shipmentFailed: shipmentFailed,
      deliveredAt: deliveredAt,
      courierDeliveredAt: courierDeliveredAt,
      autoConfirmAt: autoConfirmAt,
      windowStart: windowStart,
      windowEnd: windowEnd,
    );
    final banner = _nextAction(
      order: order,
      extras: extras,
      now: now,
      isBuyer: isBuyer,
      isSeller: isSeller,
      paid: paid,
      rank: rank,
      terminal: terminal,
      hasParcel: hasParcel,
      hasAwb: hasAwb,
      shipmentFailed: shipmentFailed,
      awaitingParcel: awaitingParcel,
      parcelDeadlinePassed: parcelDeadlinePassed,
      awaitingConfirm: awaitingConfirm,
      autoConfirmAt: autoConfirmAt,
      windowEnd: windowEnd,
    );

    return TregaScaffold(
      appBar: _EspressoHeader(
        title: const Text('Track order'),
        actions: [
          Builder(
            builder: (shareBtnContext) => IconButton(
              icon: const Icon(PhosphorIconsRegular.shareNetwork),
              tooltip: 'Share order',
              onPressed: () => _shareOrder(shareBtnContext, ref, order),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          const OfflineSavedBanner(
            message: 'You are offline, showing saved order details',
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Container(
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: AppColors.surface,
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(color: AppColors.divider),
                    boxShadow: AppShadows.card,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          OrderThumbnail(photoUrl: photoUrl),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                title == null
                                    ? const ShimmerBox(
                                        width: 140,
                                        height: 14,
                                        borderRadius: BorderRadius.all(
                                          Radius.circular(7),
                                        ),
                                      )
                                    : Text(
                                        title,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(context)
                                            .textTheme
                                            .titleMedium,
                                      ),
                                const SizedBox(height: 4),
                                Text(
                                  'Order ${order.id.toUpperCase()}${order.trackingId != null ? ' · ${order.trackingId}' : ''}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style:
                                      Theme.of(context).textTheme.bodySmall,
                                ),
                                if (order.courierName != null ||
                                    order.awbCode != null)
                                  Text(
                                    [
                                      order.courierName,
                                      order.awbCode != null
                                          ? 'AWB ${order.awbCode}'
                                          : null,
                                    ].whereType<String>().join(' · '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        Theme.of(context).textTheme.bodySmall,
                                  ),
                                if (order.etd != null &&
                                    order.etd!.isNotEmpty)
                                  Text(
                                    'Arriving by ${order.etd}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        Theme.of(context).textTheme.bodySmall,
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(
                            formatINR(order.amount),
                            style: Theme.of(context)
                                .textTheme
                                .titleLarge
                                ?.copyWith(color: AppColors.primary),
                          ),
                          StatusChip.order(
                            order.status == OrderStatus.confirmed &&
                                    order.paymentStatus == 'PENDING'
                                ? 'Payment pending'
                                : order.status.label,
                            isTerminal: order.status.isTerminal,
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                _NextActionBanner(banner: banner),
                const SizedBox(height: 16),
                if (awaitingConfirm) ...[
                  _ConfirmDeliveryCard(
                    order: order,
                    autoConfirmAt: autoConfirmAt,
                  ),
                  const SizedBox(height: 16),
                ],
                if (!terminal && order.deliveredAt != null) ...[
                  _RatingPromptCard(
                    order: order,
                    isSeller: isSeller,
                  ),
                  const SizedBox(height: 16),
                ],
                if (isSeller && paid && !hasParcel) ...[
                  _ParcelPromptCard(
                    order: order,
                    categoryId: live?.product.categoryId,
                    deadlinePassed: parcelDeadlinePassed,
                  ),
                  const SizedBox(height: 16),
                ],
                if (isSeller && hasParcel) ...[
                  _ParcelSummaryCard(
                    weightKg: order.weightKg!,
                    lengthCm: order.lengthCm!,
                    breadthCm: order.breadthCm!,
                    heightCm: order.heightCm!,
                  ),
                  const SizedBox(height: 16),
                ],
                if (terminal)
                  _TerminalStatusCard(
                    order: order,
                    extras: extras,
                    isSeller: isSeller,
                  )
                else ...[
                  Text(
                    'Timeline',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 12),
                  _TimelineView(steps: steps),
                ],
                const SizedBox(height: 16),
                _OrderDetailsCard(
                  order: order,
                  extras: extras,
                  isSeller: isSeller,
                  isBuyer: isBuyer,
                ),
                const SizedBox(height: 24),
                if (order.disputeStatus == 'open') ...[
                  const _InfoBanner(
                    text: 'A report for this order is under review. '
                        'We will update you here.',
                  ),
                  const SizedBox(height: 16),
                ],
                if (order.disputeStatus == 'resolved') ...[
                  _InfoBanner(
                    text: order.refundStatus == 'refunded'
                        ? 'This order was refunded after review.'
                        : 'The report for this order was resolved.',
                  ),
                  const SizedBox(height: 16),
                ],
                if (canReport) ...[
                  TregaButton(
                    label: 'Report a problem',
                    secondary: true,
                    expanded: false,
                    onPressed: () => Navigator.of(context).pushNamed(
                      DisputeScreen.routeName,
                      arguments: order.id,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'You can report a problem until '
                    '${_deadlineText(windowEnd!, now)}.',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: AppColors.textSecondary,
                        ),
                  ),
                  const SizedBox(height: 16),
                ],
                if (isSeller &&
                    order.sellerPayout != null &&
                    (order.status == OrderStatus.delivered ||
                        order.settlementStatus != null)) ...[
                  _SettlementCard(order: order),
                  const SizedBox(height: 16),
                ],
                Text(
                  'Support',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                const SizedBox(height: 12),
                // In-app ticket first: the team sees the order
                // with the message and replies in the thread.
                TregaButton(
                  label: 'Get help with this order',
                  expanded: false,
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => SupportNewTicketScreen(
                        initialCategory: SupportCategories.order,
                        orderId: order.id,
                        initialSubject:
                            'Help with order #${order.id.length > 6 ? order.id.substring(0, 6).toUpperCase() : order.id.toUpperCase()}',
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                TregaButton(
                  label: 'Help centre',
                  secondary: true,
                  expanded: false,
                  onPressed: () => Navigator.of(context)
                      .pushNamed(HelpScreen.routeName),
                ),
                const SizedBox(height: 4),
                TextButton(
                  onPressed: () =>
                      _emailOrderSupport(context, ref, order),
                  child: const Text('Or email us about this order'),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  List<_Step> _buildSteps({
    required Order order,
    required _OrderExtras extras,
    required DateTime now,
    required bool isSeller,
    required bool paid,
    required int rank,
    required bool terminal,
    required bool hasParcel,
    required bool hasAwb,
    required bool shipmentFailed,
    required DateTime? deliveredAt,
    required DateTime? courierDeliveredAt,
    required DateTime? autoConfirmAt,
    required DateTime? windowStart,
    required DateTime? windowEnd,
  }) {
    final delivered = order.status == OrderStatus.delivered;
    final supportDone =
        windowEnd != null && !now.isBefore(windowEnd);
    final settlementPaid = order.settlementStatus == 'paid';
    final doneFlags = <bool>[
      true,
      paid,
      hasParcel ||
          extras.hasHistory('parcel_info_received') ||
          hasAwb ||
          rank >= 1,
      hasAwb || rank >= 1 || extras.hasHistory('shipment_booked'),
      rank >= 2,
      rank >= 3,
      rank >= 4,
      delivered,
      supportDone,
      settlementPaid,
    ];
    var currentIndex = -1;
    if (!terminal) {
      currentIndex = doneFlags.indexWhere((done) => !done);
      if (currentIndex == -1) currentIndex = doneFlags.length - 1;
    }
    String? supportDetail;
    if (delivered && deliveredAt == null && autoConfirmAt != null) {
      supportDetail = now.isBefore(autoConfirmAt)
          ? 'Starts when the buyer confirms, or automatically ${_deadlineText(autoConfirmAt, now)}'
          : 'Starts when the buyer confirms, or automatically shortly';
    } else if (windowEnd != null && delivered) {
      supportDetail = supportDone
          ? 'Ended ${formatDayTime(windowEnd)}'
          : 'Ends ${_deadlineText(windowEnd, now)}';
    }
    final labels = <String>[
      'Offer accepted',
      'Payment',
      'Parcel details',
      'Shipment booked',
      'Picked up',
      isSeller ? 'In transit to the buyer' : 'In transit to your city',
      isSeller ? 'Out for delivery to the buyer' : 'Out for delivery',
      'Delivered',
      'Support window',
      'Settlement',
    ];
    final times = <DateTime?>[
      extras.historyTime(['placed', 'offer_accepted', 'accepted']) ??
          extras.acceptedAt ??
          order.createdAt,
      extras.historyTime(['payment_success']) ?? extras.paidAt,
      extras.historyTime(['parcel_info_received']),
      extras.historyTime(['shipment_booked', 'pickup_scheduled']),
      extras.historyTime(['picked_up']),
      extras.historyTime(['in_transit']),
      extras.historyTime(['out_for_delivery']),
      courierDeliveredAt ??
          extras.historyTime(['delivered'], by: 'courier') ??
          extras.historyTime(['delivered'], by: 'admin') ??
          deliveredAt,
      extras.buyerConfirmedAt ??
          extras.historyTime(['delivery_auto_confirmed']) ??
          extras.historyTime(['delivered'], by: 'buyer') ??
          windowStart,
      extras.historyTime(['settlement_paid', 'settlement_eligible']),
    ];
    final details = <String?>[
      null,
      paid
          ? null
          : (extras.paymentDeadline != null
              ? 'Pay by ${_deadlineText(extras.paymentDeadline!, now)}'
              : 'Waiting for payment'),
      null,
      shipmentFailed
          ? 'Booking failed. Support will retry the booking.'
          : (extras.pickupScheduledDate != null &&
                  extras.pickupScheduledDate!.isNotEmpty
              ? 'Pickup: ${extras.pickupScheduledDate}'
              : null),
      null,
      null,
      null,
      delivered && deliveredAt == null && autoConfirmAt != null
          ? 'Courier delivered. Waiting for buyer confirmation.'
          : null,
      supportDetail,
      switch (order.settlementStatus) {
        'paid' => 'Payout sent',
        'eligible' => 'Payout ready',
        'held' => 'On hold while a report is under review',
        'cancelled' => 'Cancelled',
        'pending' => 'Released after the support window',
        _ => null,
      },
    ];
    return [
      for (var i = 0; i < labels.length; i++)
        _Step(
          label: labels[i],
          done: doneFlags[i],
          current: i == currentIndex,
          time: doneFlags[i] || i == currentIndex ? times[i] : null,
          detail: details[i],
        ),
    ];
  }

  _BannerData _nextAction({
    required Order order,
    required _OrderExtras extras,
    required DateTime now,
    required bool isBuyer,
    required bool isSeller,
    required bool paid,
    required int rank,
    required bool terminal,
    required bool hasParcel,
    required bool hasAwb,
    required bool shipmentFailed,
    required bool awaitingParcel,
    required bool parcelDeadlinePassed,
    required bool awaitingConfirm,
    required DateTime? autoConfirmAt,
    required DateTime? windowEnd,
  }) {
    final paymentDeadline = extras.paymentDeadline;
    if (terminal) {
      if (order.status == OrderStatus.refunded) {
        return const _BannerData(
          title: 'Order returned',
          body:
              'This order was returned. A refund was issued to the original payment method.',
        );
      }
      return _BannerData(
        title: 'Order cancelled',
        body: _cancelReasonText(extras.cancelReason, isSeller: isSeller),
      );
    }
    if (!paid) {
      final failed = order.paymentStatus == 'FAILED' ||
          order.paymentStatus == 'USER_DROPPED';
      if (isBuyer) {
        return _BannerData(
          title: failed ? 'Payment did not go through' : 'Pay to complete your order',
          body: paymentDeadline != null
              ? 'Pay by ${_deadlineText(paymentDeadline, now)}. After that, the accepted offer expires and the order is cancelled.'
              : 'Pay within 24 hours of acceptance, or the offer expires.',
          actionLabel: order.bidId != null ? 'Pay now' : null,
          onAction: order.bidId == null
              ? null
              : () => Navigator.of(context).pushNamed(
                    CheckoutScreen.routeName,
                    arguments: CheckoutArgs(bidId: order.bidId!),
                  ),
        );
      }
      return _BannerData(
        title: 'Waiting for buyer payment',
        body: paymentDeadline != null
            ? 'The buyer has until ${_deadlineText(paymentDeadline, now)} to pay. Keep the item packed and ready.'
            : 'The buyer has 24 hours from acceptance to pay. Keep the item packed and ready.',
      );
    }
    if (shipmentFailed) {
      return isSeller
          ? const _BannerData(
              title: 'Shipment booking failed',
              body:
                  'Support will retry the booking. Keep the parcel packed and ready, and write to support below if it stays stuck.',
            )
          : const _BannerData(
              title: 'Shipment is being arranged',
              body:
                  'We are arranging your shipment and will update you here. No action is needed from you.',
            );
    }
    if (awaitingParcel || (isSeller && !hasParcel && !hasAwb && rank == 0)) {
      if (isSeller) {
        return _BannerData(
          title: 'Add parcel details',
          body: parcelDeadlinePassed
              ? 'The parcel deadline has passed. Booking proceeds with standard parcel sizes for your category. You can still add the exact size below.'
              : (order.parcelDeadline != null
                  ? 'Add the packed weight and box size by ${_deadlineText(order.parcelDeadline!, now)} so the courier can be booked.'
                  : 'Add the packed weight and box size below so the courier can be booked.'),
        );
      }
      return const _BannerData(
        title: 'Seller is packing your order',
        body:
            'Pickup will be scheduled once the seller adds the parcel details. We will update you here.',
      );
    }
    if (order.status == OrderStatus.delivered) {
      if (awaitingConfirm) {
        return _BannerData(
          title: 'Confirm your delivery',
          body: autoConfirmAt != null && now.isBefore(autoConfirmAt)
              ? 'The courier marked this delivered. Confirm below that you received it. If you do not confirm by ${_deadlineText(autoConfirmAt, now)}, delivery confirms automatically.'
              : 'The courier marked this delivered. Confirm below that you received it. Delivery also confirms automatically 48 hours after courier delivery.',
        );
      }
      if (isSeller && order.deliveredAt == null) {
        return _BannerData(
          title: 'Waiting for buyer confirmation',
          body: autoConfirmAt != null && now.isBefore(autoConfirmAt)
              ? 'The courier marked this delivered. The buyer has until ${_deadlineText(autoConfirmAt, now)} to confirm, then delivery confirms automatically.'
              : 'The courier marked this delivered. We are waiting for the buyer to confirm receipt. Delivery confirms automatically 48 hours after courier delivery.',
        );
      }
      if (windowEnd != null && now.isBefore(windowEnd)) {
        return _BannerData(
          title: 'Support window open',
          body: isBuyer
              ? 'You can report a problem until ${_deadlineText(windowEnd, now)}.'
              : 'The buyer can report a problem until ${_deadlineText(windowEnd, now)}. Your payout is released after that.',
        );
      }
      if (order.settlementStatus == 'paid') {
        return _BannerData(
          title: isSeller ? 'Payout sent' : 'Order complete',
          body: isSeller
              ? 'Your payout for this order was sent to your UPI.'
              : 'This order is complete. Thanks for buying on Trega.',
        );
      }
      return _BannerData(
        title: isSeller ? 'Payout ready' : 'Order complete',
        body: isSeller
            ? 'The support window has ended. Your payout is ready and the team will send it to your UPI.'
            : 'The support window for this order has ended. For anything else, write to support below.',
      );
    }
    return switch (order.status) {
      OrderStatus.pickupScheduled => _BannerData(
          title: isSeller ? 'Keep the parcel ready for pickup' : 'Pickup scheduled',
          body: extras.pickupScheduledDate != null &&
                  extras.pickupScheduledDate!.isNotEmpty
              ? 'Pickup date: ${extras.pickupScheduledDate}.'
              : 'The courier will pick up the parcel from the seller.',
        ),
      OrderStatus.pickedUp => const _BannerData(
          title: 'Parcel picked up',
          body: 'The courier picked up the parcel. Tracking updates will appear here.',
        ),
      OrderStatus.inTransit => _BannerData(
          title: 'In transit',
          body: order.etd != null && order.etd!.isNotEmpty
              ? 'Arriving by ${order.etd}.'
              : 'Your order is on its way.',
        ),
      OrderStatus.outForDelivery => _BannerData(
          title: 'Out for delivery',
          body: isBuyer
              ? 'Your order is out for delivery. Please keep your phone reachable.'
              : 'The order is out for delivery to the buyer.',
        ),
      _ => const _BannerData(
          title: 'Order confirmed',
          body: 'We will update you here as your order moves.',
        ),
    };
  }

  /// Emails support about this specific order, with the order details
  /// prefilled so the buyer does not have to type them. Same mailto +
  /// fallback pattern as the Help screen.
  Future<void> _emailOrderSupport(
      BuildContext context, WidgetRef ref, Order order) async {
    final title = ref
            .read(listingDetailProvider(order.listing.id))
            .valueOrNull
            ?.product
            .title ??
        order.listingTitle ??
        'Listing unavailable';
    final shortId = order.id.length > 6
        ? order.id.substring(0, 6).toUpperCase()
        : order.id;
    final uri = Uri(
      scheme: 'mailto',
      path: 'contact@trega.in',
      queryParameters: {
        'subject': 'Help with order #$shortId',
        'body': 'Hi Trega team,\n\nI need help with my order.\n\n'
            'Order ID: ${order.id}\n'
            'Item: $title\n'
            'Amount: ${formatINR(order.amount)}\n'
            'Status: ${order.status.label}\n\n'
            'What happened:\n',
      },
    );
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    } else if (context.mounted) {
      await showTregaToast(
        context,
        'Write to contact@trega.in with order #$shortId, we reply within a day.',
        title: 'Contact support',
        kind: TregaToastKind.info,
      );
    }
  }

  /// Shares this specific order as text with a link to it, so it can be
  /// sent to anyone (WhatsApp, SMS, …). Deep links resolve in-app later;
  /// text share works everywhere today.
  Future<void> _shareOrder(
      BuildContext shareBtnContext, WidgetRef ref, Order order) async {
    final title = ref
            .read(listingDetailProvider(order.listing.id))
            .valueOrNull
            ?.product
            .title ??
        'Trega order';
    final shortId = order.id.length > 6
        ? order.id.substring(0, 6).toUpperCase()
        : order.id;
    final text = '$title, ${formatINR(order.amount)} on Trega '
        '(order #$shortId, ${order.status.label}). '
        'Track it: https://trega.in/orders/${order.id}';
    try {
      // share_plus 10.x on iOS throws PlatformException
      // ("sharePositionOrigin: argument must be set") unless the sheet is
      // anchored to a non-zero rect inside the source view, anchor it to
      // the share button itself. `subject` stays unset for the same reason
      // as the listing share (setValue:forKey:@"subject" throws).
      final box = shareBtnContext.findRenderObject() as RenderBox?;
      await Share.share(
        text,
        sharePositionOrigin:
            box == null ? null : box.localToGlobal(Offset.zero) & box.size,
      );
    } catch (e) {
      debugPrint('Share order failed: $e');
      if (!shareBtnContext.mounted) return;
      await showTregaToast(
        shareBtnContext,
        'Share failed: $e',
        title: 'Share sheet unavailable',
        kind: TregaToastKind.error,
      );
    }
  }
}

class _BannerData {
  final String title;
  final String body;
  final String? actionLabel;
  final VoidCallback? onAction;

  const _BannerData({
    required this.title,
    required this.body,
    this.actionLabel,
    this.onAction,
  });
}

/// Next-action banner: names the exact next step for the viewer, with
/// its deadline and countdown when one applies.
class _NextActionBanner extends StatelessWidget {
  final _BannerData banner;

  const _NextActionBanner({required this.banner});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.primarySoft,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                PhosphorIconsRegular.info,
                size: 18,
                color: AppColors.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  banner.title,
                  style: textTheme.titleSmall?.copyWith(
                    color: AppColors.primaryDark,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            banner.body,
            style: textTheme.bodyMedium?.copyWith(
              color: AppColors.textPrimary,
            ),
          ),
          if (banner.actionLabel != null && banner.onAction != null) ...[
            const SizedBox(height: 12),
            TregaButton(
              label: banner.actionLabel!,
              expanded: false,
              onPressed: banner.onAction,
            ),
          ],
        ],
      ),
    );
  }
}

/// Buyer confirm-delivery card, shown after the courier marks the
/// order delivered and before the buyer confirms. Confirming starts
/// the 72 hour support window; without a confirm, delivery confirms
/// automatically 48 hours after courier delivery.
class _ConfirmDeliveryCard extends ConsumerStatefulWidget {
  final Order order;
  final DateTime? autoConfirmAt;

  const _ConfirmDeliveryCard({required this.order, this.autoConfirmAt});

  @override
  ConsumerState<_ConfirmDeliveryCard> createState() =>
      _ConfirmDeliveryCardState();
}

class _ConfirmDeliveryCardState extends ConsumerState<_ConfirmDeliveryCard> {
  bool _confirming = false;
  String? _error;

  Future<void> _confirm() async {
    if (_confirming) return;
    if (isDeviceOffline) {
      setState(() {
        _error =
            'You are offline. Connect to the internet and tap Confirm delivery again.';
      });
      return;
    }
    setState(() {
      _confirming = true;
      _error = null;
    });
    try {
      await ref
          .read(functionsServiceProvider)
          .confirmDelivery(orderId: widget.order.id);
      if (!mounted) return;
      setState(() => _confirming = false);
      await showTregaToast(
        context,
        'Delivery confirmed. Your 72 hour support window starts now.',
        title: 'Confirmed',
        kind: TregaToastKind.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _confirming = false;
        _error = isNetworkError(e)
            ? 'You are offline. Connect to the internet and tap Confirm delivery again.'
            : functionsErrorMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final autoConfirmAt = widget.autoConfirmAt;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Did you receive your order?', style: textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            autoConfirmAt != null
                ? 'The courier marked this delivered. Confirm receipt to start your 72 hour support window. If you do not confirm by ${formatDayTime(autoConfirmAt)}, delivery confirms automatically and the window starts then. You can report a problem either way.'
                : 'The courier marked this delivered. Confirm receipt to start your 72 hour support window. You can report a problem either way.',
            style: textTheme.bodyMedium?.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: textTheme.bodySmall?.copyWith(color: AppColors.error),
            ),
          ],
          const SizedBox(height: 16),
          TregaButton(
            label: _confirming ? 'Confirming…' : 'I received my order',
            onPressed: _confirming ? null : _confirm,
          ),
        ],
      ),
    );
  }
}


/// Rating prompt after delivery. One rating per side per order, the
/// server enforces it with the ratings doc id. The card checks for an
/// existing rating first and shows a thank-you state instead of the
/// form when this user already rated.
class _RatingPromptCard extends ConsumerStatefulWidget {
  final Order order;
  final bool isSeller;

  const _RatingPromptCard({required this.order, required this.isSeller});

  @override
  ConsumerState<_RatingPromptCard> createState() => _RatingPromptCardState();
}

class _RatingPromptCardState extends ConsumerState<_RatingPromptCard> {
  int _stars = 0;
  final _textController = TextEditingController();
  bool _submitting = false;
  bool _checkedExisting = false;
  int? _existingStars;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadExisting();
  }

  @override
  void dispose() {
    _textController.dispose();
    super.dispose();
  }

  Future<void> _loadExisting() async {
    final uid = ref.read(currentUidProvider);
    if (uid == null) {
      if (mounted) setState(() => _checkedExisting = true);
      return;
    }
    try {
      final snap = await FirebaseFirestore.instance
          .collection('ratings')
          .doc('${widget.order.id}_$uid')
          .get();
      if (!mounted) return;
      setState(() {
        _checkedExisting = true;
        _existingStars = (snap.data()?['stars'] as num?)?.toInt();
      });
    } catch (_) {
      // A failed lookup must not hide the form; the server still
      // enforces one rating per side on submit.
      if (mounted) setState(() => _checkedExisting = true);
    }
  }

  Future<void> _submit() async {
    if (_submitting) return;
    if (_stars == 0) {
      setState(() => _error = 'Pick a star rating first.');
      return;
    }
    if (isDeviceOffline) {
      setState(() {
        _error =
            'You are offline. Connect to the internet and tap Submit rating again.';
      });
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await ref.read(functionsServiceProvider).submitRating(
            orderId: widget.order.id,
            stars: _stars,
            text: _textController.text,
          );
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _existingStars = _stars;
      });
      await showTregaToast(
        context,
        'Thanks. Your rating helps other Trega users trade safely.',
        title: 'Rating saved',
        kind: TregaToastKind.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = isNetworkError(e)
            ? 'You are offline. Connect to the internet and tap Submit rating again.'
            : functionsErrorMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final rateeLabel = widget.isSeller ? 'the buyer' : 'the seller';
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Rate $rateeLabel', style: textTheme.titleMedium),
          const SizedBox(height: 4),
          if (!_checkedExisting)
            Text(
              'Loading...',
              style: textTheme.bodyMedium?.copyWith(
                color: AppColors.textSecondary,
              ),
            )
          else if (_existingStars != null) ...[
            Text(
              'You rated $rateeLabel $_existingStars of 5. Ratings cannot be changed.',
              style: textTheme.bodyMedium?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            RatingStars(ratingAvg: _existingStars!.toDouble(), size: 20),
          ] else ...[
            Text(
              'How was this order? Your rating is shown on their profile and helps keep Trega safe.',
              style: textTheme.bodyMedium?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            RatingStarPicker(
              value: _stars,
              onChanged: (v) => setState(() {
                _stars = v;
                _error = null;
              }),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _textController,
              maxLength: 300,
              maxLines: 2,
              decoration: const InputDecoration(
                hintText: 'Add a short note (optional)',
                border: OutlineInputBorder(),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: textTheme.bodySmall?.copyWith(color: AppColors.error),
              ),
            ],
            const SizedBox(height: 12),
            TregaButton(
              label: _submitting ? 'Saving...' : 'Submit rating',
              onPressed: _submitting ? null : _submit,
            ),
          ],
        ],
      ),
    );
  }
}

/// Shipment tracker: filled brand dots for completed steps, hollow
/// dots ahead, solid connectors behind and dashed ahead. Each step
/// shows its timestamp from statusHistory, with legacy fallbacks.
class _TimelineView extends StatelessWidget {
  final List<_Step> steps;

  const _TimelineView({required this.steps});

  @override
  Widget build(BuildContext context) {
    return Entrance(
      child: TimelineTheme(
        data: TimelineThemeData(
          color: AppColors.primary,
          indicatorTheme: const IndicatorThemeData(size: 26),
        ),
        child: Timeline.tileBuilder(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          builder: TimelineTileBuilder.connectedFromStyle(
            connectionDirection: ConnectionDirection.before,
            contentsAlign: ContentsAlign.basic,
            contentsBuilder: (context, index) {
              final step = steps[index];
              return Padding(
                padding: const EdgeInsets.only(
                  left: 12,
                  top: 2,
                  bottom: 28,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      step.label,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            fontWeight: step.current
                                ? FontWeight.w700
                                : FontWeight.w500,
                            color: step.done || step.current
                                ? AppColors.textPrimary
                                : AppColors.textSecondary,
                          ),
                    ),
                    if (step.current) ...[
                      const SizedBox(height: 4),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          color: AppColors.tileBackground,
                          border: Border.all(color: AppColors.divider),
                          boxShadow: AppShadows.soft,
                        ),
                        child: Text(
                          'Current step',
                          style:
                              Theme.of(context).textTheme.labelSmall?.copyWith(
                                    color: AppColors.primary,
                                    fontWeight: FontWeight.w700,
                                  ),
                        ),
                      ),
                    ],
                    if (step.time != null) ...[
                      const SizedBox(height: 4),
                      Text(
                        formatDayTime(step.time!),
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppColors.textSecondary,
                            ),
                      ),
                    ],
                    if (step.detail != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        step.detail!,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: AppColors.textSecondary,
                            ),
                      ),
                    ],
                  ],
                ),
              );
            },
            // The connector above step `index` is solid once the
            // step before it is done, dashed while still ahead.
            connectorStyleBuilder: (context, index) {
              final prevDone = index == 0 || steps[index - 1].done;
              return prevDone
                  ? ConnectorStyle.solidLine
                  : ConnectorStyle.dashedLine;
            },
            indicatorStyleBuilder: (context, index) {
              return steps[index].done
                  ? IndicatorStyle.dot
                  : IndicatorStyle.outlined;
            },
            itemCount: steps.length,
          ),
        ),
      ),
    );
  }
}

/// Explicit status card for terminal orders (cancelled, returned),
/// with the plain-language reason for the viewer.
class _TerminalStatusCard extends StatelessWidget {
  final Order order;
  final _OrderExtras extras;
  final bool isSeller;

  const _TerminalStatusCard({
    required this.order,
    required this.extras,
    required this.isSeller,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final message = switch (order.status) {
      OrderStatus.cancelled =>
        _cancelReasonText(extras.cancelReason, isSeller: isSeller),
      OrderStatus.refunded =>
        'This order was returned. A refund was issued to the original '
            'payment method.',
      _ => 'This order is no longer in transit.',
    };
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(order.status.label, style: textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            message,
            style: textTheme.bodyMedium?.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
          if (extras.cancelledAt != null) ...[
            const SizedBox(height: 4),
            Text(
              'Cancelled on ${formatDayTime(extras.cancelledAt!)}',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Plain notice banner, used for the delivery-report states.
class _InfoBanner extends StatelessWidget {
  final String text;

  const _InfoBanner({required this.text});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.tileBackground,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.divider),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.bodyMedium,
      ),
    );
  }
}

/// Order detail completeness: agreed price, fee breakdown, buyer
/// total or seller payout, delivery address summary, and the AWB
/// with a copy action. Fees come from the server-computed `fees`
/// map on the order doc; before checkout fills it in, the card says
/// fees are shown at checkout instead of inventing numbers.
class _OrderDetailsCard extends StatelessWidget {
  final Order order;
  final _OrderExtras extras;
  final bool isSeller;
  final bool isBuyer;

  const _OrderDetailsCard({
    required this.order,
    required this.extras,
    required this.isSeller,
    required this.isBuyer,
  });

  double? _fee(String key) => (extras.fees?[key] as num?)?.toDouble();

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final fees = extras.fees;
    final buyerTotal = extras.buyerTotal ?? _fee('buyerTotal');
    final paid = order.paymentStatus == 'SUCCESS';
    final address = extras.deliveryAddress;
    final addressLines = <String>[];
    if (address != null) {
      if (isBuyer) {
        final name = address['name']?.toString() ?? '';
        final line1 = address['line1']?.toString() ?? '';
        final line2 = address['line2']?.toString() ?? '';
        final city = address['city']?.toString() ?? '';
        final state = address['state']?.toString() ?? '';
        final pincode = address['pincode']?.toString() ?? '';
        final phone = address['phone']?.toString() ?? '';
        if (name.isNotEmpty) addressLines.add(name);
        if (line1.isNotEmpty) addressLines.add(line1);
        if (line2.isNotEmpty) addressLines.add(line2);
        addressLines.add('$city, $state $pincode');
        if (phone.isNotEmpty) addressLines.add('Phone $phone');
      } else {
        final city = address['city']?.toString() ?? '';
        final state = address['state']?.toString() ?? '';
        final pincode = address['pincode']?.toString() ?? '';
        addressLines.add('Deliver to $city, $state $pincode');
      }
    }
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Order details', style: textTheme.titleMedium),
          const SizedBox(height: 12),
          _DetailRow(
            label: 'Agreed price',
            value: formatINR(order.amount),
          ),
          if (fees != null && !isSeller) ...[
            if (_fee('buyerFee') != null)
              _DetailRow(
                label: 'Buyer fee',
                value: formatINRPaise(_fee('buyerFee')!),
              ),
            if (_fee('buyerFeeGst') != null)
              _DetailRow(
                label: 'GST on buyer fee',
                value: formatINRPaise(_fee('buyerFeeGst')!),
              ),
            if (_fee('deliveryBuyerShare') != null)
              _DetailRow(
                label: 'Delivery share',
                value: formatINRPaise(_fee('deliveryBuyerShare')!),
              ),
            if (buyerTotal != null)
              _DetailRow(
                label: paid ? 'Total paid' : 'Total to pay',
                value: formatINRPaise(buyerTotal),
                bold: true,
              ),
          ],
          if (fees != null && isSeller) ...[
            if (_fee('sellerCommission') != null)
              _DetailRow(
                label: 'Commission',
                value: formatINRPaise(_fee('sellerCommission')!),
              ),
            if (_fee('sellerCommissionGst') != null)
              _DetailRow(
                label: 'GST on commission',
                value: formatINRPaise(_fee('sellerCommissionGst')!),
              ),
            if (_fee('deliverySellerShare') != null)
              _DetailRow(
                label: 'Delivery share',
                value: formatINRPaise(_fee('deliverySellerShare')!),
              ),
            if (_fee('tds') != null)
              _DetailRow(
                label: 'TDS (1%)',
                value: formatINRPaise(_fee('tds')!),
              ),
            if (order.sellerPayout != null)
              _DetailRow(
                label: 'Your payout',
                value: formatINRPaise(order.sellerPayout!),
                bold: true,
              ),
          ],
          if (fees == null) ...[
            const SizedBox(height: 4),
            Text(
              'Fees are shown at checkout before payment. The agreed price above is the amount the seller accepted.',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ],
          if (addressLines.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text('Delivery address', style: textTheme.titleSmall),
            const SizedBox(height: 4),
            for (final line in addressLines)
              Text(
                line,
                style: textTheme.bodyMedium?.copyWith(
                  color: AppColors.textSecondary,
                ),
              ),
          ],
          if (order.awbCode != null && order.awbCode!.isNotEmpty) ...[
            const SizedBox(height: 16),
            Text('Courier tracking', style: textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              [
                order.courierName,
                'AWB ${order.awbCode}',
              ].whereType<String>().join(' · '),
              style: textTheme.bodyMedium,
            ),
            const SizedBox(height: 4),
            Text(
              'Copy the AWB and paste it on the courier tracking page to see courier scans.',
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            TregaButton(
              label: 'Copy AWB',
              secondary: true,
              expanded: false,
              onPressed: () async {
                await Clipboard.setData(
                  ClipboardData(text: order.awbCode!),
                );
                if (!context.mounted) return;
                await showTregaToast(
                  context,
                  'AWB ${order.awbCode} copied.',
                  title: 'Copied',
                  kind: TregaToastKind.success,
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

class _DetailRow extends StatelessWidget {
  final String label;
  final String value;
  final bool bold;

  const _DetailRow({
    required this.label,
    required this.value,
    this.bold = false,
  });

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme.bodyMedium?.copyWith(
          fontWeight: bold ? FontWeight.w700 : FontWeight.w500,
          color: bold ? AppColors.primary : AppColors.textPrimary,
        );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Expanded(child: Text(label, style: style)),
          Text(value, style: style),
        ],
      ),
    );
  }
}

/// Seller-only payout summary: the amount the seller receives for this
/// order and where it stands in the settlement workflow.
class _SettlementCard extends StatelessWidget {
  final Order order;

  const _SettlementCard({required this.order});

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final label = switch (order.settlementStatus) {
      'eligible' => 'Ready, your payout is on its way.',
      'held' => 'On hold while a report is under review.',
      'paid' => order.settlementReference != null
          ? 'Paid · Ref ${order.settlementReference}.'
          : 'Paid.',
      'cancelled' => 'Cancelled, the order was refunded.',
      null => 'The Trega team will confirm this payout.',
      _ => 'On hold until the 72 hour support window ends.',
    };
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Your payout', style: textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            '${formatINR(order.sellerPayout!)} · $label',
            style: textTheme.bodyMedium,
          ),
        ],
      ),
    );
  }
}
/// Seller-only prompt for the packed parcel size, shown on the tracking
/// view once the order is paid and no parcel size is on the order yet.
///
/// The fields prefill from the listing category's defaults and the
/// seller adjusts them to the packed box. Submitting calls the
/// `submitParcelInfo` callable; the card then shows the saved summary.
/// While the order waits (`awaiting_parcel`) the deadline note says
/// booking proceeds automatically when the hold window runs out.
class _ParcelPromptCard extends ConsumerStatefulWidget {
  final Order order;
  final String? categoryId;
  final bool deadlinePassed;

  const _ParcelPromptCard({
    required this.order,
    this.categoryId,
    this.deadlinePassed = false,
  });

  @override
  ConsumerState<_ParcelPromptCard> createState() => _ParcelPromptCardState();
}

class _ParcelPromptCardState extends ConsumerState<_ParcelPromptCard> {
  final _weightController = TextEditingController();
  final _lengthController = TextEditingController();
  final _breadthController = TextEditingController();
  final _heightController = TextEditingController();
  bool _weightTouched = false;
  bool _lengthTouched = false;
  bool _breadthTouched = false;
  bool _heightTouched = false;
  bool _submitting = false;
  bool _saved = false;
  String? _error;
  ParcelSize? _submitted;

  @override
  void initState() {
    super.initState();
    _prefill();
  }

  @override
  void didUpdateWidget(_ParcelPromptCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The listing loads after the order, so the category can arrive
    // late. Untouched fields take the new category's defaults, fields
    // the seller already edited keep the seller's values.
    if (widget.categoryId != oldWidget.categoryId) _prefill();
  }

  @override
  void dispose() {
    _weightController.dispose();
    _lengthController.dispose();
    _breadthController.dispose();
    _heightController.dispose();
    super.dispose();
  }

  /// Fills untouched fields with the category's defaults, `others`
  /// when the category is unknown.
  void _prefill() {
    final defaults = ParcelDefaults.forCategory(widget.categoryId);
    if (!_weightTouched) {
      _weightController.text = ParcelDefaults.formatNumber(defaults.weightKg);
    }
    if (!_lengthTouched) {
      _lengthController.text = ParcelDefaults.formatNumber(defaults.lengthCm);
    }
    if (!_breadthTouched) {
      _breadthController.text =
          ParcelDefaults.formatNumber(defaults.breadthCm);
    }
    if (!_heightTouched) {
      _heightController.text = ParcelDefaults.formatNumber(defaults.heightCm);
    }
  }

  /// Parcel validation error to show, or null when the parcel is valid.
  /// Caps match the backend (`shiprocket.ts`, `freightFor`).
  String? _parcelError() {
    final weight = double.tryParse(_weightController.text.trim());
    final length = double.tryParse(_lengthController.text.trim());
    final breadth = double.tryParse(_breadthController.text.trim());
    final height = double.tryParse(_heightController.text.trim());
    if (weight == null || length == null || breadth == null || height == null) {
      return 'Enter the packed weight and box size for courier shipping.';
    }
    if (weight < ParcelDefaults.minWeightKg ||
        weight > ParcelDefaults.maxWeightKg) {
      return 'Packed weight must be between 0.1 and 50 kg.';
    }
    for (final side in [length, breadth, height]) {
      if (side < ParcelDefaults.minDimensionCm ||
          side > ParcelDefaults.maxDimensionCm) {
        return 'Each box side must be between 1 and 200 cm.';
      }
    }
    return null;
  }

  Future<void> _submit() async {
    if (_submitting) return;
    if (isDeviceOffline) {
      setState(() {
        _error =
            'You are offline. Connect to the internet and tap Save parcel size again.';
      });
      return;
    }
    final error = _parcelError();
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    final parcel = ParcelSize(
      weightKg: double.parse(_weightController.text.trim()),
      lengthCm: double.parse(_lengthController.text.trim()),
      breadthCm: double.parse(_breadthController.text.trim()),
      heightCm: double.parse(_heightController.text.trim()),
    );
    try {
      await ref.read(functionsServiceProvider).submitParcelInfo(
            orderId: widget.order.id,
            weightKg: parcel.weightKg,
            lengthCm: parcel.lengthCm,
            breadthCm: parcel.breadthCm,
            heightCm: parcel.heightCm,
          );
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _saved = true;
        _submitted = parcel;
      });
      await showTregaToast(
        context,
        'Parcel size saved. Courier booking will proceed.',
        title: 'Saved',
        kind: TregaToastKind.success,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = isNetworkError(e)
            ? 'You are offline. Connect to the internet and tap Save parcel size again.'
            : functionsErrorMessage(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final submitted = _submitted;
    if (_saved && submitted != null) {
      return _ParcelSummaryCard(
        weightKg: submitted.weightKg,
        lengthCm: submitted.lengthCm,
        breadthCm: submitted.breadthCm,
        heightCm: submitted.heightCm,
      );
    }
    final textTheme = Theme.of(context).textTheme;
    final order = widget.order;
    final deadline = order.parcelDeadline;
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Parcel size', style: textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            'Pack the item and enter the packed weight and box size so the courier can be booked.',
            style: textTheme.bodyMedium?.copyWith(
              color: AppColors.textSecondary,
            ),
          ),
          if (order.shipmentStatus == 'awaiting_parcel') ...[
            const SizedBox(height: 8),
            Text(
              widget.deadlinePassed
                  ? 'The parcel deadline has passed. Booking proceeds with standard parcel sizes for your category. You can still add the exact size now.'
                  : (deadline == null
                      ? 'Booking proceeds automatically after 12 hours if you do not answer.'
                      : 'If you do not answer by ${formatDayTime(deadline)}, booking proceeds automatically with standard parcel sizes.'),
              style: textTheme.bodySmall?.copyWith(
                color: AppColors.textSecondary,
              ),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _weightController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(
                      RegExp(r'[0-9.]'),
                    ),
                  ],
                  decoration: const InputDecoration(
                    labelText: 'Weight (kg)',
                    hintText: '0.5',
                  ),
                  onChanged: (_) => _weightTouched = true,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _lengthController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(
                      RegExp(r'[0-9.]'),
                    ),
                  ],
                  decoration: const InputDecoration(
                    labelText: 'Length (cm)',
                    hintText: '20',
                  ),
                  onChanged: (_) => _lengthTouched = true,
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _breadthController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(
                      RegExp(r'[0-9.]'),
                    ),
                  ],
                  decoration: const InputDecoration(
                    labelText: 'Breadth (cm)',
                    hintText: '12',
                  ),
                  onChanged: (_) => _breadthTouched = true,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _heightController,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(
                      RegExp(r'[0-9.]'),
                    ),
                  ],
                  decoration: const InputDecoration(
                    labelText: 'Height (cm)',
                    hintText: '8',
                  ),
                  onChanged: (_) => _heightTouched = true,
                ),
              ),
            ],
          ),
          if (_error != null) ...[
            const SizedBox(height: 8),
            Text(
              _error!,
              style: textTheme.bodySmall?.copyWith(color: AppColors.error),
            ),
          ],
          const SizedBox(height: 16),
          TregaButton(
            label: _submitting ? 'Saving…' : 'Save parcel size',
            onPressed: _submitting ? null : _submit,
          ),
        ],
      ),
    );
  }
}

/// Saved parcel summary, shown to the seller once the size is on the
/// order, in place of the prompt form.
class _ParcelSummaryCard extends StatelessWidget {
  final double weightKg;
  final double lengthCm;
  final double breadthCm;
  final double heightCm;

  const _ParcelSummaryCard({
    required this.weightKg,
    required this.lengthCm,
    required this.breadthCm,
    required this.heightCm,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final w = ParcelDefaults.formatNumber(weightKg);
    final l = ParcelDefaults.formatNumber(lengthCm);
    final b = ParcelDefaults.formatNumber(breadthCm);
    final h = ParcelDefaults.formatNumber(heightCm);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: AppColors.divider),
        boxShadow: AppShadows.card,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Parcel size', style: textTheme.titleMedium),
          const SizedBox(height: 4),
          Text(
            '$w kg, $l x $b x $h cm',
            style: textTheme.bodyMedium,
          ),
        ],
      ),
    );
  }
}
