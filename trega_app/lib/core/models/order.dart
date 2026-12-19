import 'firestore_convert.dart';
import 'listing.dart';
import 'product.dart';
import 'user.dart';

/// Order lifecycle, matching the Cloud Functions data model.
///
/// Firestore `status` values: `placed` → `pickup_scheduled` → `picked_up` →
/// `in_transit` → `out_for_delivery` → `delivered`, plus `cancelled` and
/// `returned`. Payment state is tracked separately in `paymentStatus`
/// (`PENDING`|`SUCCESS`|`FAILED`|`USER_DROPPED`|`CANCELLED`). The order
/// is created when the seller accepts the offer, `PENDING` during the
/// 24 hour payment window, and cancelled if the window ends unpaid.
enum OrderStatus {
  paymentPending,
  confirmed,
  pickupScheduled,
  pickedUp,
  inTransit,
  outForDelivery,
  delivered,
  cancelled,
  refunded,
}

extension OrderStatusLabel on OrderStatus {
  String get label {
    switch (this) {
      case OrderStatus.paymentPending:
        return 'Payment pending';
      case OrderStatus.confirmed:
        return 'Confirmed';
      case OrderStatus.pickupScheduled:
        return 'Pickup scheduled';
      case OrderStatus.pickedUp:
        return 'Picked up';
      case OrderStatus.inTransit:
        return 'In transit';
      case OrderStatus.outForDelivery:
        return 'Out for delivery';
      case OrderStatus.delivered:
        return 'Delivered';
      case OrderStatus.cancelled:
        return 'Cancelled';
      case OrderStatus.refunded:
        return 'Refunded';
    }
  }

  bool get isTerminal {
    return this == OrderStatus.delivered ||
        this == OrderStatus.cancelled ||
        this == OrderStatus.refunded;
  }

  /// Maps a Firestore wire value to the closest in-memory status.
  static OrderStatus fromWire(String value) {
    switch (value) {
      case 'placed':
        return OrderStatus.confirmed;
      case 'pickup_scheduled':
        return OrderStatus.pickupScheduled;
      case 'picked_up':
        return OrderStatus.pickedUp;
      case 'in_transit':
        return OrderStatus.inTransit;
      case 'out_for_delivery':
        return OrderStatus.outForDelivery;
      case 'delivered':
        return OrderStatus.delivered;
      case 'cancelled':
        return OrderStatus.cancelled;
      case 'returned':
        return OrderStatus.refunded;
      default:
        return OrderStatus.paymentPending;
    }
  }

  static OrderStatus fromJson(String value) {
    return OrderStatus.values.firstWhere(
      (s) => s.name == value,
      orElse: () => OrderStatus.paymentPending,
    );
  }
}

/// One entry in an order's `statusHistory`: every status or payment
/// transition the backend appends, oldest first. [by] is one of
/// `system`, `buyer`, `seller`, `admin`, `courier`. Legacy orders
/// have no history; the tracking screen falls back to the flat
/// timestamp fields for those.
class OrderStatusEntry {
  final String status;
  final DateTime? at;
  final String by;
  final String? note;

  const OrderStatusEntry({
    required this.status,
    this.at,
    this.by = 'system',
    this.note,
  });

  factory OrderStatusEntry.fromMap(Map<String, dynamic> data) {
    return OrderStatusEntry(
      status: data['status']?.toString() ?? '',
      at: data['at'] == null ? null : firestoreDate(data['at']),
      by: data['by']?.toString() ?? 'system',
      note: data['note']?.toString(),
    );
  }

  Map<String, dynamic> toMap() {
    return {
      'status': status,
      'at': at?.toIso8601String(),
      'by': by,
      if (note != null) 'note': note,
    };
  }
}

class Order {
  final String id;
  final Listing listing;
  final AppUser buyer;
  final double amount;
  final OrderStatus status;
  final String? trackingId;
  final String? pickupAddress;
  final String? deliveryAddress;
  /// Purchase-time snapshot of the listing's title and first photo,
  /// written server-side by `createCashfreeOrder`. The card shows the
  /// live listing when it still exists and falls back to this snapshot
  /// when the listing was deleted, so an order never degrades to a
  /// bare listing id. Null on orders placed before the snapshot existed.
  final String? listingTitle;
  final String? listingPhotoUrl;
  /// Shiprocket shipment details, written server-side when a paid order
  /// gets a courier booking. Null until the shipment exists.
  final String? awbCode;
  final String? courierName;
  final String? shipmentStatus;
  final String? etd;
  /// Packed parcel size for courier shipping, sent by the seller after
  /// payment from the tracking screen prompt. Null until the seller
  /// answers; the shipment backend falls back to category defaults
  /// when the hold window runs out.
  final double? weightKg;
  final double? lengthCm;
  final double? breadthCm;
  final double? heightCm;
  /// Deadline for the seller's parcel answer, stamped server-side when
  /// the order starts waiting for it. Booking proceeds automatically
  /// after this time when the seller has not answered. Null on orders
  /// that never waited for parcel info.
  final DateTime? parcelDeadline;
  /// The accepted bid this order was placed from, when the order came
  /// from an accepted bid. Lets the Bids & Offers screen match a paid
  /// order back to its offer.
  final String? bidId;
  /// Cashfree payment state: `PENDING`, `SUCCESS`, `FAILED`,
  /// `USER_DROPPED`, `CANCELLED`. Only `SUCCESS` means the buyer paid.
  final String? paymentStatus;
  /// First delivery, stamped server-side when the order first reaches
  /// delivered (courier webhook or admin update). Starts the 72-hour
  /// support window. Null on orders delivered before delivery
  /// timestamps shipped.
  final DateTime? deliveredAt;

  /// When the courier first marked the parcel delivered. The buyer
  /// then confirms receipt; if they do not confirm within 48 hours,
  /// [deliveredAt] is set to this time plus 48 hours and the support
  /// window starts then. Null until the courier reports delivery.
  final DateTime? courierDeliveredAt;

  /// When the buyer confirmed receipt in the app. Null until then.
  final DateTime? buyerConfirmedAt;

  /// How delivery was proven: `buyer_confirmed` or
  /// `courier_timeout`. Null until the support window starts.
  final String? deliveryProof;

  /// Full transition timeline, appended server-side on every status
  /// or payment change. Empty on legacy orders.
  final List<OrderStatusEntry> statusHistory;
  /// Delivery-report state: `open`, `resolved`, or null when no report
  /// was ever filed. Written only by the dispute callables.
  final String? disputeStatus;
  /// Payout record: `pending`, `eligible`, `held`, `paid`, `cancelled`,
  /// or null on orders delivered before settlement tracking shipped.
  final String? settlementStatus;
  /// UPI payment reference recorded by the admin when the payout was
  /// marked sent.
  final String? settlementReference;
  /// `refunded` when a delivery report resolved in the buyer's favor.
  final String? refundStatus;
  /// What the seller receives for this order (price minus commission,
  /// GST, delivery share and TDS), computed server-side at checkout.
  /// Shown to the seller only, on the tracking screen.
  final double? sellerPayout;
  final DateTime createdAt;
  final DateTime updatedAt;

  const Order({
    required this.id,
    required this.listing,
    required this.buyer,
    required this.amount,
    this.status = OrderStatus.paymentPending,
    this.trackingId,
    this.pickupAddress,
    this.deliveryAddress,
    this.listingTitle,
    this.listingPhotoUrl,
    this.awbCode,
    this.courierName,
    this.shipmentStatus,
    this.etd,
    this.weightKg,
    this.lengthCm,
    this.breadthCm,
    this.heightCm,
    this.parcelDeadline,
    this.bidId,
    this.paymentStatus,
    this.deliveredAt,
    this.courierDeliveredAt,
    this.buyerConfirmedAt,
    this.deliveryProof,
    this.statusHistory = const [],
    this.disputeStatus,
    this.settlementStatus,
    this.settlementReference,
    this.refundStatus,
    this.sellerPayout,
    required this.createdAt,
    required this.updatedAt,
  });

  factory Order.fromJson(Map<String, dynamic> json) {
    return Order(
      id: json['id'] as String,
      listing: Listing.fromJson(json['listing'] as Map<String, dynamic>),
      buyer: AppUser.fromJson(json['buyer'] as Map<String, dynamic>),
      amount: (json['amount'] as num).toDouble(),
      status: OrderStatusLabel.fromJson(json['status'] as String? ?? ''),
      trackingId: json['tracking_id'] as String?,
      pickupAddress: json['pickup_address'] as String?,
      deliveryAddress: json['delivery_address'] as String?,
      courierDeliveredAt: json['courier_delivered_at'] == null
          ? null
          : DateTime.tryParse(json['courier_delivered_at'] as String),
      buyerConfirmedAt: json['buyer_confirmed_at'] == null
          ? null
          : DateTime.tryParse(json['buyer_confirmed_at'] as String),
      deliveryProof: json['delivery_proof'] as String?,
      statusHistory: (json['status_history'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(OrderStatusEntry.fromMap)
          .toList(),
      createdAt: DateTime.parse(json['created_at'] as String),
      updatedAt: DateTime.parse(json['updated_at'] as String),
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'listing': listing.toJson(),
      'buyer': buyer.toJson(),
      'amount': amount,
      'status': status.name,
      'tracking_id': trackingId,
      'pickup_address': pickupAddress,
      'delivery_address': deliveryAddress,
      'courier_delivered_at': courierDeliveredAt?.toIso8601String(),
      'buyer_confirmed_at': buyerConfirmedAt?.toIso8601String(),
      'delivery_proof': deliveryProof,
      'status_history': statusHistory.map((e) => e.toMap()).toList(),
      'created_at': createdAt.toIso8601String(),
      'updated_at': updatedAt.toIso8601String(),
    };
  }
}

/// Firestore deserialization for `orders/{orderId}` documents.
///
/// Canonical fields: `listingId`, `bidId?`, `buyerId`, `sellerId`, `amount`,
/// `currency`, `paymentStatus`, `status`, `cfOrderId?`, `trackingNote?`,
/// `listingTitle?`, `listingPhotoUrl?`, `awbCode?`, `courierName?`,
/// `shipmentStatus?`, `etd?`, `weightKg?`, `lengthCm?`, `breadthCm?`,
/// `heightCm?`, `parcelDeadline?`, `paidAt?`, `deliveredAt?`, `disputeStatus?`,
/// `settlementStatus?`, `settlementReference?`, `refundStatus?`,
/// `fees.sellerPayout?`, `createdAt`.
/// Orders are created server-side by the `createCashfreeOrder` callable,
/// clients never write order docs directly. The order doc carries no full
/// listing snapshot, so the nested [Listing] is a minimal placeholder (id
/// only); UI resolves the title/photo via the listing doc when needed,
/// falling back to the purchase-time `listingTitle`/`listingPhotoUrl`
/// snapshot when the listing is gone.
/// Parses the raw `statusHistory` array defensively: entries that
/// are not maps are skipped, and a missing or malformed value reads
/// as an empty history (legacy orders).
List<OrderStatusEntry> _statusHistoryFrom(dynamic value) {
  if (value is! List) return const [];
  final entries = <OrderStatusEntry>[];
  for (final item in value) {
    if (item is Map) {
      entries.add(
        OrderStatusEntry.fromMap(
          item.map((k, v) => MapEntry(k.toString(), v)),
        ),
      );
    }
  }
  return entries;
}

extension OrderFirestore on Order {
  static Order fromFirestore(Map<String, dynamic> data, String docId) {
    final listingId = data['listingId'] as String? ?? '';
    return Order(
      id: docId,
      listing: Listing(
        id: listingId,
        product: Product.empty,
        seller: AppUser(
          id: data['sellerId'] as String? ?? '',
          name: '',
          phone: '',
        ),
        price: (data['amount'] as num? ?? 0).toDouble(),
        createdAt: firestoreDate(data['createdAt']),
      ),
      buyer: AppUser(
        id: data['buyerId'] as String? ?? '',
        name: '',
        phone: '',
      ),
      amount: (data['amount'] as num? ?? 0).toDouble(),
      status: OrderStatusLabel.fromWire(data['status'] as String? ?? ''),
      trackingId: data['trackingNote'] as String?,
      listingTitle: data['listingTitle'] as String?,
      listingPhotoUrl: data['listingPhotoUrl'] as String?,
      awbCode: data['awbCode'] as String?,
      courierName: data['courierName'] as String?,
      shipmentStatus: data['shipmentStatus'] as String?,
      etd: data['etd'] as String?,
      weightKg: (data['weightKg'] as num?)?.toDouble(),
      lengthCm: (data['lengthCm'] as num?)?.toDouble(),
      breadthCm: (data['breadthCm'] as num?)?.toDouble(),
      heightCm: (data['heightCm'] as num?)?.toDouble(),
      parcelDeadline: data['parcelDeadline'] == null
          ? null
          : firestoreDate(data['parcelDeadline']),
      bidId: data['bidId'] as String?,
      paymentStatus: data['paymentStatus'] as String?,
      deliveredAt: data['deliveredAt'] == null
          ? null
          : firestoreDate(data['deliveredAt']),
      courierDeliveredAt: data['courierDeliveredAt'] == null
          ? null
          : firestoreDate(data['courierDeliveredAt']),
      buyerConfirmedAt: data['buyerConfirmedAt'] == null
          ? null
          : firestoreDate(data['buyerConfirmedAt']),
      deliveryProof: data['deliveryProof'] as String?,
      statusHistory: _statusHistoryFrom(data['statusHistory']),
      disputeStatus: data['disputeStatus'] as String?,
      settlementStatus: data['settlementStatus'] as String?,
      settlementReference: data['settlementReference'] as String?,
      refundStatus: data['refundStatus'] as String?,
      sellerPayout: data['fees'] is Map
          ? ((data['fees'] as Map)['sellerPayout'] as num?)?.toDouble()
          : null,
      createdAt: firestoreDate(data['createdAt']),
      updatedAt: firestoreDate(data['createdAt']),
    );
  }
}
