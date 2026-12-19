import 'package:firebase_analytics/firebase_analytics.dart';

/// Funnel analytics for Trega, backed by Firebase Analytics.
///
/// Events describe product actions only. Parameters never carry
/// personal data: no phone numbers, no addresses, no user ids, no
/// free text from users. Category ids, listing ids, order ids and
/// coarse buckets (price, duration, accuracy) are fine.
///
/// Every call is fire-and-forget and swallows its own errors:
/// analytics must never break a user flow.
abstract final class TregaAnalytics {
  static FirebaseAnalytics get _analytics => FirebaseAnalytics.instance;

  static void _log(String name, [Map<String, Object>? parameters]) {
    try {
      // Not awaited on purpose; failures are ignored below.
      _analytics
          .logEvent(name: name, parameters: parameters)
          .catchError((Object _) {});
    } catch (_) {
      // Firebase not ready yet (early startup). Skip quietly.
    }
  }

  /// Coarse price bucket so events never carry exact prices.
  static String priceBucket(double price) {
    if (price < 1000) return 'under_1000';
    if (price < 5000) return '1000_5000';
    if (price < 20000) return '5000_20000';
    if (price < 50000) return '20000_50000';
    return 'over_50000';
  }

  /// A listing finished publishing from the sell flow.
  static void listingCreated({
    required String categoryId,
    required double price,
    required bool hasVideo,
    required bool locationVerified,
  }) {
    _log('listing_created', {
      'category_id': categoryId,
      'price_bucket': priceBucket(price),
      'has_video': hasVideo ? 1 : 0,
      'location_verified': locationVerified ? 1 : 0,
    });
  }

  /// A product video finished uploading during publish.
  static void videoUploaded({
    required int durationSec,
    required int sizeBytes,
  }) {
    final sizeMb = sizeBytes / (1024 * 1024);
    _log('video_uploaded', {
      'duration_bucket': durationSec <= 15
          ? '0_15s'
          : durationSec <= 30
              ? '16_30s'
              : '31_45s',
      'size_bucket': sizeMb < 5
          ? 'under_5mb'
          : sizeMb < 15
              ? '5_15mb'
              : '15_25mb',
    });
  }

  /// The seller captured a pickup location (GPS or manual fallback).
  static void locationCaptured({
    required bool gpsVerified,
    double? accuracyM,
  }) {
    _log('location_captured', {
      'source': gpsVerified ? 'gps' : 'manual',
      if (accuracyM != null)
        'accuracy_bucket': accuracyM <= 10
            ? 'under_10m'
            : accuracyM <= 30
                ? '10_30m'
                : 'over_30m',
    });
  }

  /// A buyer placed an offer on a listing.
  static void offerMade({
    required String listingId,
    required double amount,
  }) {
    _log('offer_made', {
      'listing_id': listingId,
      'price_bucket': priceBucket(amount),
    });
  }

  /// A seller accepted an offer.
  static void offerAccepted({required String bidId}) {
    _log('offer_accepted', {'bid_id': bidId});
  }

  /// A payment verified as successful server-side.
  static void paymentSuccess({required String orderId}) {
    _log('payment_success', {'order_id': orderId});
  }

  /// A buyer filed a delivery report (dispute) on an order.
  static void disputeFiled({required String orderId}) {
    _log('dispute_filed', {'order_id': orderId});
  }
}
