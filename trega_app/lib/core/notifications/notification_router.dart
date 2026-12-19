import 'package:flutter/material.dart';

import '../../features/bids/screens/bids_offers_screen.dart';
import '../../features/checkout/screens/checkout_screen.dart';
import '../../features/listing_detail/screens/listing_detail_screen.dart';
import '../../features/orders/screens/order_tracking_screen.dart';
import '../../features/orders/screens/orders_screen.dart';
import '../../features/profile/screens/kyc_screen.dart';
import '../../features/profile/screens/my_listings_screen.dart';
import '../../features/profile/screens/profile_screen.dart';
import '../../features/profile/screens/referral_screen.dart';
import '../../features/support/screens/support_thread_screen.dart';
import '../../features/search/screens/category_screen.dart';
import '../../features/search/screens/search_screen.dart';
import '../../features/wishlist/screens/wishlist_screen.dart';
import '../models/app_notification.dart';

/// Where a notification tap should land: a named route plus its arguments.
class NotificationTarget {
  final String routeName;
  final Object? arguments;

  const NotificationTarget(this.routeName, [this.arguments]);
}

/// A notification tap that arrives while the app is terminated. It can't be
/// routed until the navigator exists, so it is stashed here and consumed by
/// the splash screen once initial routing settles.
NotificationTarget? pendingNotificationTarget;

/// Resolves a notification (inbox doc or FCM data payload) to the screen it
/// is about. Returns null when there is no sensible destination, the tap
/// then just marks the notification read.
///
/// Mapping:
/// - bid_received  -> Offers Received tab (seller reviews the bid)
/// - outbid        -> listing detail (buyer raises their bid)
/// - bid_accepted  -> checkout (winner pays)
/// - bid_rejected  -> My Offers tab
/// - listing_flagged -> My Listings (the listing itself is down)
/// - kyc_verified / kyc_rejected -> KYC screen
/// - order         -> order tracking (or Orders when no order id)
/// - shipment_update / payment_received / fulfillment_update /
///   dispute_filed / dispute_resolved / settlement_paid /
///   parcel_info_needed -> order tracking
/// - acceptance_expired -> Bids & Offers
/// - campaign      -> the linked listing or category (admin broadcasts)
/// - price_drop    -> the dropped listing (or Wishlist)
/// - saved_search_match -> the matching listing (or Search)
/// - rating_received -> the order, else Profile (ratings live there)
/// - delivery_confirm_needed / delivery_confirmed /
///   support_window_ending / shipment_booked / picked_up /
///   out_for_delivery / parcel_info_received -> order tracking
/// - settlement_eligible -> the order, else Orders
/// - listing_review -> My Listings (review outcome)
/// - support_reply -> the ticket thread (ticketId in data)
/// - referral_reward_ready / referral_payout_paid /
///   referral_payout_rejected -> the referral screen (payoutId
///   in data; the screen lists every reward)
NotificationTarget? targetForNotification({
  required String type,
  required Map<String, dynamic> data,
}) {
  String? str(String key) {
    final v = data[key];
    return v is String && v.isNotEmpty ? v : null;
  }

  final listingId = str('listingId');
  final bidId = str('bidId');
  final orderId = str('orderId');
  final ticketId = str('ticketId');

  switch (type) {
    case 'bid_received':
      return const NotificationTarget(
        BidsOffersScreen.routeName,
        BidsOffersArgs(initialTab: 1),
      );
    case 'outbid':
      if (listingId != null) {
        return NotificationTarget(
          ListingDetailScreen.routeName,
          ListingDetailArgs(listingId: listingId),
        );
      }
      return const NotificationTarget(BidsOffersScreen.routeName);
    case 'bid_accepted':
      if (bidId != null) {
        return NotificationTarget(
          CheckoutScreen.routeName,
          CheckoutArgs(bidId: bidId),
        );
      }
      return const NotificationTarget(BidsOffersScreen.routeName);
    case 'bid_rejected':
      return const NotificationTarget(
        BidsOffersScreen.routeName,
        BidsOffersArgs(initialTab: 0),
      );
    case 'listing_flagged':
    case 'listing_review':
      return const NotificationTarget(MyListingsScreen.routeName);
    case 'price_drop':
      if (listingId != null) {
        return NotificationTarget(
          ListingDetailScreen.routeName,
          ListingDetailArgs(listingId: listingId),
        );
      }
      return const NotificationTarget(WishlistScreen.routeName);
    case 'saved_search_match':
      if (listingId != null) {
        return NotificationTarget(
          ListingDetailScreen.routeName,
          ListingDetailArgs(listingId: listingId),
        );
      }
      return const NotificationTarget(SearchScreen.routeName);
    case 'rating_received':
      if (orderId != null) {
        return NotificationTarget(OrderTrackingScreen.routeName, orderId);
      }
      // Ratings preview lives on Profile; the full list is one tap
      // further. A named route for the ratings screen would land
      // directly (coordinator: app.dart).
      return const NotificationTarget(ProfileScreen.routeName);
    case 'delivery_confirm_needed':
    case 'delivery_confirmed':
    case 'support_window_ending':
    case 'shipment_booked':
    case 'picked_up':
    case 'out_for_delivery':
    case 'parcel_info_received':
    case 'settlement_eligible':
      if (orderId != null) {
        return NotificationTarget(OrderTrackingScreen.routeName, orderId);
      }
      return const NotificationTarget(OrdersScreen.routeName);
    case 'kyc_verified':
    case 'kyc_rejected':
      return const NotificationTarget(KycScreen.routeName);
    case 'order':
    case 'order_update':
    case 'shipment_update':
    case 'payment_received':
    case 'fulfillment_update':
    case 'dispute_filed':
    case 'dispute_resolved':
    case 'settlement_paid':
    case 'parcel_info_needed':
      if (orderId != null) {
        return NotificationTarget(OrderTrackingScreen.routeName, orderId);
      }
      return const NotificationTarget(OrdersScreen.routeName);
    case 'acceptance_expired':
      return const NotificationTarget(BidsOffersScreen.routeName);
    case 'campaign':
      // Admin broadcast: opens the linked listing or category, if any.
      if (listingId != null) {
        return NotificationTarget(
          ListingDetailScreen.routeName,
          ListingDetailArgs(listingId: listingId),
        );
      }
      final categoryId = str('categoryId');
      if (categoryId != null) {
        return NotificationTarget(
          CategoryScreen.routeName,
          CategoryArgs(
            categoryId: categoryId,
            categoryName: str('categoryName') ?? 'Category',
          ),
        );
      }
      return null;
    case 'support_reply':
      if (ticketId != null) {
        return NotificationTarget(SupportThreadScreen.routeName, ticketId);
      }
      return const NotificationTarget(ProfileScreen.routeName);
    case 'referral_reward_ready':
    case 'referral_payout_paid':
    case 'referral_payout_rejected':
      return const NotificationTarget(ReferralScreen.routeName);
    case 'bid':
      return const NotificationTarget(BidsOffersScreen.routeName);
    case 'listing':
      return const NotificationTarget(MyListingsScreen.routeName);
    default:
      return null;
  }
}

/// Resolves an [AppNotification] to its tap target.
NotificationTarget? targetForAppNotification(AppNotification n) =>
    targetForNotification(type: n.type, data: n.data);

/// Pushes [target] onto the navigator.
void openNotificationTarget(BuildContext context, NotificationTarget target) {
  Navigator.of(context)
      .pushNamed(target.routeName, arguments: target.arguments);
}
