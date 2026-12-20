import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart' hide Order;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:trega/core/icons/phosphor_icons.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/widgets/trega_scaffold.dart';
import '../../../core/firebase/firebase_providers.dart';
import '../../../core/models/order.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/theme/app_gradients.dart';
import '../../../core/theme/app_shadows.dart';
import '../../../core/utils/format.dart';
import '../../../core/widgets/empty_state.dart';
import '../../../core/widgets/motion.dart';
import '../../../core/widgets/no_internet_state.dart';
import '../../../core/widgets/offline_saved_banner.dart';
import '../../../core/widgets/order_thumbnail.dart';
import '../../../core/widgets/status_chip.dart';
import '../../home/providers/listing_providers.dart';
import 'order_tracking_screen.dart';

/// Espresso header zone: the solid espresso gradient behind a plain
/// [AppBar], so the automatic back button and title keep working
/// exactly as before. Rounded bottom corners let the cream body show
/// through at the edges.
class _EspressoHeader extends StatelessWidget implements PreferredSizeWidget {
  final Widget title;

  const _EspressoHeader({required this.title});

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    return AppBar(
      title: title,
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

DateTime? _rawDate(dynamic value) {
  if (value is Timestamp) return value.toDate();
  if (value is DateTime) return value;
  if (value is String) return DateTime.tryParse(value);
  if (value is int) return DateTime.fromMillisecondsSinceEpoch(value);
  return null;
}

/// Short time-left text for a deadline: "5h", "45m", "2d".
String _timeLeftShort(DateTime deadline, DateTime now) {
  final diff = deadline.difference(now);
  if (diff.isNegative) return 'ended';
  if (diff.inDays > 0) return '${diff.inDays}d ${diff.inHours % 24}h';
  if (diff.inHours > 0) return '${diff.inHours}h ${diff.inMinutes % 60}m';
  if (diff.inMinutes > 0) return '${diff.inMinutes}m';
  return 'under a minute';
}

/// Next-action chip label for an order card: what happens next, with
/// a countdown where a deadline applies.
String _nextActionLabel(
  Order order,
  Map<String, dynamic> data,
  DateTime now,
) {
  if (order.status == OrderStatus.cancelled) return 'Cancelled';
  if (order.status == OrderStatus.refunded) return 'Returned';
  final paid = order.paymentStatus == 'SUCCESS';
  if (!paid) {
    final deadline = _rawDate(data['paymentDeadline']);
    if (order.paymentStatus == 'FAILED' ||
        order.paymentStatus == 'USER_DROPPED') {
      return deadline != null && now.isBefore(deadline)
          ? 'Pay in ${_timeLeftShort(deadline, now)}'
          : 'Payment failed';
    }
    return deadline != null
        ? 'Pay in ${_timeLeftShort(deadline, now)}'
        : 'Payment pending';
  }
  if (order.shipmentStatus == 'failed') return 'Shipment being arranged';
  if (order.shipmentStatus == 'awaiting_parcel') return 'Seller is packing';
  return switch (order.status) {
    OrderStatus.pickupScheduled => 'Pickup scheduled',
    OrderStatus.pickedUp => 'In transit',
    OrderStatus.inTransit => 'In transit',
    OrderStatus.outForDelivery => 'Out for delivery',
    OrderStatus.delivered => _deliveredLabel(order, data, now),
    _ => 'Order confirmed',
  };
}

String _deliveredLabel(
  Order order,
  Map<String, dynamic> data,
  DateTime now,
) {
  final courierDeliveredAt = _rawDate(data['courierDeliveredAt']);
  final buyerConfirmedAt = _rawDate(data['buyerConfirmedAt']);
  if (courierDeliveredAt != null &&
      order.deliveredAt == null &&
      buyerConfirmedAt == null) {
    return 'Confirm delivery';
  }
  final windowStart =
      order.deliveredAt ?? courierDeliveredAt?.add(const Duration(hours: 48));
  if (windowStart != null &&
      now.isBefore(windowStart.add(const Duration(hours: 72))) &&
      order.disputeStatus != 'open' &&
      order.disputeStatus != 'resolved') {
    return 'Delivered';
  }
  return 'Delivered';
}

/// Fuller next-action line under the order number, with the deadline
/// date and time where one applies. Null when the chip says it all.
String? _nextActionDetail(
  Order order,
  Map<String, dynamic> data,
  DateTime now,
) {
  if (order.status == OrderStatus.cancelled) {
    return switch (data['cancelReason']?.toString()) {
      'payment_timeout' => 'Payment window ended. Send a new offer to buy again.',
      'seller_cancelled' => 'The seller cancelled this accepted offer.',
      _ => 'This order was cancelled.',
    };
  }
  final paid = order.paymentStatus == 'SUCCESS';
  if (!paid) {
    final deadline = _rawDate(data['paymentDeadline']);
    if (deadline == null) return 'Pay within 24 hours of acceptance.';
    return now.isBefore(deadline)
        ? 'Pay by ${formatDayTime(deadline)}'
        : 'Payment window ended ${formatDayTime(deadline)}';
  }
  if (order.status == OrderStatus.delivered) {
    final courierDeliveredAt = _rawDate(data['courierDeliveredAt']);
    final buyerConfirmedAt = _rawDate(data['buyerConfirmedAt']);
    if (courierDeliveredAt != null &&
        order.deliveredAt == null &&
        buyerConfirmedAt == null) {
      final autoConfirmAt =
          courierDeliveredAt.add(const Duration(hours: 48));
      return 'Confirm receipt, or it confirms automatically ${formatDayTime(autoConfirmAt)}';
    }
    final windowStart =
        order.deliveredAt ?? courierDeliveredAt?.add(const Duration(hours: 48));
    if (windowStart != null) {
      final windowEnd = windowStart.add(const Duration(hours: 72));
      if (now.isBefore(windowEnd) &&
          order.disputeStatus != 'open' &&
          order.disputeStatus != 'resolved') {
        return 'Report a problem until ${formatDayTime(windowEnd)}';
      }
    }
  }
  if (order.shipmentStatus == 'failed') {
    return 'We are arranging your shipment.';
  }
  return null;
}

/// Buyer's order history, streamed from Firestore (`orders` where
/// `buyerId` == uid). Orders are created server-side by the
/// `createCashfreeOrder` callable, the app never writes order docs.
/// Cached orders render offline with the saved-orders banner.
class OrdersScreen extends ConsumerStatefulWidget {
  static const String routeName = '/orders';

  const OrdersScreen({super.key});

  @override
  ConsumerState<OrdersScreen> createState() => _OrdersScreenState();
}

class _OrdersScreenState extends ConsumerState<OrdersScreen> {
  /// Bumped on retry so the [StreamBuilder] below gets a new key and
  /// resubscribes to a fresh order stream.
  int _nonce = 0;
  Timer? _ticker;

  @override
  void initState() {
    super.initState();
    // Payment countdowns stay honest while the list is open.
    _ticker = Timer.periodic(const Duration(seconds: 60), (_) {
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
    final uid = ref.watch(currentUidProvider);

    if (uid == null) {
      return const TregaScaffold(
        body: SafeArea(
          child: EmptyState(
            icon: PhosphorIconsRegular.signIn,
            title: 'Sign in required',
            subtitle: 'Sign in to see your orders.',
          ),
        ),
      );
    }
    final stream = ref
        .watch(firestoreProvider)
        .collection('orders')
        .where('buyerId', isEqualTo: uid)
        .orderBy('createdAt', descending: true)
        .limit(50)
        .snapshots();
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      key: ValueKey(_nonce),
      stream: stream,
      builder: (context, snap) {
        if (snap.connectionState == ConnectionState.waiting &&
            !snap.hasData) {
          return TregaScaffold(
            appBar: const _EspressoHeader(title: Text('My Orders')),
            body: Column(
              children: [
                const OfflineSavedBanner(
                  message: 'You are offline, showing saved orders',
                ),
                Expanded(
                  child: ListView.separated(
                    padding: const EdgeInsets.all(16),
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: 4,
                    separatorBuilder: (_, __) => const SizedBox(height: 12),
                    itemBuilder: (context, i) => const RowSkeleton(),
                  ),
                ),
              ],
            ),
          );
        }
        if (snap.hasError) {
          return TregaScaffold(
            appBar: const _EspressoHeader(title: Text('My Orders')),
            body: errorStateFor(
              snap.error!,
              title: 'Couldn\'t load orders',
              onRetry: () => setState(() => _nonce++),
            ),
          );
        }
        final docs = snap.data?.docs ?? const [];
        return _OrdersList(docs: docs);
      },
    );
  }
}

class _OrdersList extends StatelessWidget {
  final List<QueryDocumentSnapshot<Map<String, dynamic>>> docs;

  const _OrdersList({required this.docs});

  @override
  Widget build(BuildContext context) {
    return TregaScaffold(
      appBar: const _EspressoHeader(title: Text('My Orders')),
      body: Column(
        children: [
          const OfflineSavedBanner(
            message: 'You are offline, showing saved orders',
          ),
          Expanded(
            child: docs.isEmpty
                ? EmptyState(
                    icon: PhosphorIconsRegular.package,
                    title: 'No orders yet',
                    subtitle:
                        'Orders appear here after a seller accepts your offer and you pay. Make an offer on a listing to get started.',
                    actionLabel: 'Browse listings',
                    onAction: () => Navigator.of(context)
                        .popUntil((route) => route.isFirst),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.all(16),
                    itemCount: docs.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 12),
                    itemBuilder: (context, i) {
                      final doc = docs[i];
                      final order =
                          OrderFirestore.fromFirestore(doc.data(), doc.id);
                      return Entrance(
                        key: ValueKey('order-${order.id}'),
                        index: i % 6,
                        child: _OrderCard(order: order, data: doc.data()),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// Order card: the listing's first photo as a small thumbnail plus its
/// name. Title/photo resolve from the live listing when it still exists,
/// fall back to the purchase-time snapshot on the order doc when the
/// listing was deleted, and show "Listing unavailable" when neither
/// exists, never a bare listing id. The chip names the next action,
/// with a countdown where a deadline applies.
class _OrderCard extends ConsumerWidget {
  final Order order;
  final Map<String, dynamic> data;

  const _OrderCard({required this.order, required this.data});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final listingId = order.listing.id;
    final listingAsync = ref.watch(listingDetailProvider(listingId));
    final live = listingAsync.valueOrNull;
    final livePhoto = live != null && live.product.imageUrls.isNotEmpty
        ? live.product.imageUrls.first
        : null;
    final title = live?.product.title ??
        order.listingTitle ??
        (listingAsync.isLoading ? null : 'Listing unavailable');
    final photoUrl = livePhoto ?? order.listingPhotoUrl;
    final now = DateTime.now();
    final nextLabel = _nextActionLabel(order, data, now);
    final nextDetail = _nextActionDetail(order, data, now);
    return Pressable(
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: AppColors.divider),
          boxShadow: AppShadows.card,
        ),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(24),
            onTap: () => Navigator.of(context).pushNamed(
              OrderTrackingScreen.routeName,
              arguments: order.id,
            ),
            child: Padding(
              padding: const EdgeInsets.all(20),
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
                            Row(
                              children: [
                                Expanded(
                                  child: title == null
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
                                              .titleSmall,
                                        ),
                                ),
                                StatusChip.order(
                                  nextLabel,
                                  isTerminal: order.status.isTerminal,
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Order ${order.id.toUpperCase()} · ${timeAgo(order.createdAt)}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                            if (nextDetail != null) ...[
                              const SizedBox(height: 2),
                              Text(
                                nextDetail,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: Theme.of(context)
                                    .textTheme
                                    .bodySmall
                                    ?.copyWith(
                                      color: AppColors.primary,
                                      fontWeight: FontWeight.w600,
                                    ),
                              ),
                            ],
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
                        style: Theme.of(context).textTheme.titleMedium?.copyWith(
                              color: AppColors.primary,
                              fontWeight: FontWeight.w800,
                            ),
                      ),
                      const Row(
                        children: [
                          Text(
                            'Track',
                            style: TextStyle(
                              color: AppColors.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          SizedBox(width: 4),
                          Icon(PhosphorIconsRegular.caretRight,
                              size: 18, color: AppColors.primary),
                        ],
                      ),
                    ],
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
