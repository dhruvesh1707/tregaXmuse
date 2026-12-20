import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:trega/core/icons/phosphor_icons.dart';

import '../../../core/models/listing.dart';
import '../../../core/theme/app_colors.dart';
import '../../../core/widgets/trega_button.dart';

/// Result of a best-fix location capture: either coordinates with
/// their accuracy, or a plain-language [error] the UI renders.
/// Exactly one of the two shapes is populated.
class LocationFixResult {
  final double? lat;
  final double? lng;

  /// Accuracy radius in meters, as reported by the platform.
  final double? accuracyM;

  /// Rendered to the user when the capture failed.
  final String? error;

  /// True when the failure is a denied permission the user can fix
  /// in system settings.
  final bool permissionDenied;

  /// True when device location services are switched off.
  final bool servicesOff;

  const LocationFixResult._({
    this.lat,
    this.lng,
    this.accuracyM,
    this.error,
    this.permissionDenied = false,
    this.servicesOff = false,
  });

  const LocationFixResult.success({
    required double lat,
    required double lng,
    required double accuracyM,
  }) : this._(lat: lat, lng: lng, accuracyM: accuracyM);

  const LocationFixResult.failure(
    String error, {
    bool permissionDenied = false,
    bool servicesOff = false,
  }) : this._(
          error: error,
          permissionDenied: permissionDenied,
          servicesOff: servicesOff,
        );

  bool get ok => lat != null && lng != null;
}

/// Captures the best GPS fix available within [window].
///
/// Listens to the position stream at navigation accuracy, keeps the
/// most accurate reading, and stops early once accuracy is at or
/// under [goodEnoughM]. A single `getCurrentPosition` call often
/// returns the first coarse fix; the short stream gives the chip
/// time to settle, which is what makes the stored point trustworthy.
/// Every failure path returns a rendered error, never a silent null.
Future<LocationFixResult> captureBestFix({
  Duration window = const Duration(seconds: 10),
  double goodEnoughM = 10,
}) async {
  try {
    final serviceOn = await Geolocator.isLocationServiceEnabled();
    if (!serviceOn) {
      return const LocationFixResult.failure(
        'Location is switched off on this device. Turn it on to use '
        'your current location.',
        servicesOff: true,
      );
    }
    var permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }
    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      return const LocationFixResult.failure(
        'Location permission was not granted. Allow location access '
        'to use your current location.',
        permissionDenied: true,
      );
    }

    final completer = Completer<LocationFixResult>();
    Position? best;
    StreamSubscription<Position>? sub;
    Timer? timer;

    void finish() {
      timer?.cancel();
      sub?.cancel();
      if (completer.isCompleted) return;
      final fix = best;
      if (fix == null) {
        completer.complete(
          const LocationFixResult.failure(
            'Could not get your location. Move to an open area and '
            'try again.',
          ),
        );
      } else {
        completer.complete(
          LocationFixResult.success(
            lat: fix.latitude,
            lng: fix.longitude,
            accuracyM: fix.accuracy,
          ),
        );
      }
    }

    sub = Geolocator.getPositionStream(
      locationSettings: const LocationSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
      ),
    ).listen(
      (pos) {
        if (best == null || pos.accuracy < best!.accuracy) {
          best = pos;
        }
        if (pos.accuracy <= goodEnoughM) finish();
      },
      onError: (Object _) => finish(),
    );
    timer = Timer(window, finish);
    return await completer.future;
  } catch (_) {
    return const LocationFixResult.failure(
      'Could not get your location. Try again.',
    );
  }
}

/// Opens the system screen that fixes a failed capture: app
/// settings for a denied permission, location settings when the
/// device location switch is off.
Future<void> openLocationFixSettings(LocationFixResult result) async {
  if (result.servicesOff) {
    await Geolocator.openLocationSettings();
  } else if (result.permissionDenied) {
    await Geolocator.openAppSettings();
  }
}

/// Straight-line distance in kilometers between two points
/// (haversine). Used for buckets and Express range checks, so it
/// never needs the platform location stack.
double distanceKmBetween(
  double lat1,
  double lng1,
  double lat2,
  double lng2,
) {
  const earthKm = 6371.0;
  double rad(double deg) => deg * math.pi / 180;
  final dLat = rad(lat2 - lat1);
  final dLng = rad(lng2 - lng1);
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(rad(lat1)) *
          math.cos(rad(lat2)) *
          math.sin(dLng / 2) *
          math.sin(dLng / 2);
  return earthKm * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
}

/// Coarse distance bucket shown to buyers. The listing only stores
/// coordinates rounded to a roughly 1 km grid, so an exact figure
/// would pretend to a precision the data does not have.
String distanceBucketLabel(double km) {
  if (km < 2) return 'Under 2 km away';
  if (km < 5) return '2 to 5 km away';
  if (km < 10) return '5 to 10 km away';
  if (km < 25) return '10 to 25 km away';
  if (km < 50) return '25 to 50 km away';
  return 'Over 50 km away';
}

/// City line plus an opt-in "See distance" action for the listing
/// detail page.
///
/// Location is requested only when the buyer taps, never on page
/// open. The distance is computed from the listing's rounded
/// pickup coordinates against the buyer's fix and shown as a
/// bucket. Every failure (permission, services off, no fix) is
/// rendered in place with a way forward.
class ListingDistanceLine extends StatefulWidget {
  final Listing listing;

  const ListingDistanceLine({super.key, required this.listing});

  @override
  State<ListingDistanceLine> createState() => _ListingDistanceLineState();
}

class _ListingDistanceLineState extends State<ListingDistanceLine> {
  bool _loading = false;
  String? _bucket;
  LocationFixResult? _failure;

  bool get _hasApprox =>
      widget.listing.pickupLatApprox != null &&
      widget.listing.pickupLngApprox != null;

  Future<void> _seeDistance() async {
    if (_loading) return;
    setState(() {
      _loading = true;
      _failure = null;
    });
    final result = await captureBestFix();
    if (!mounted) return;
    if (!result.ok) {
      setState(() {
        _loading = false;
        _failure = result;
      });
      return;
    }
    final km = distanceKmBetween(
      result.lat!,
      result.lng!,
      widget.listing.pickupLatApprox!,
      widget.listing.pickupLngApprox!,
    );
    setState(() {
      _loading = false;
      _bucket = distanceBucketLabel(km);
    });
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final city = widget.listing.city.trim();
    if (city.isEmpty && !_hasApprox) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(
              PhosphorIconsRegular.mapPin,
              size: 16,
              color: AppColors.primary,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                city.isEmpty ? 'Pickup location on file' : city,
                style: textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (_hasApprox && _bucket == null)
              TextButton(
                onPressed: _loading ? null : _seeDistance,
                child: Text(_loading ? 'Locating...' : 'See distance'),
              ),
          ],
        ),
        if (_hasApprox && _bucket == null)
          Padding(
            padding: const EdgeInsets.only(left: 22, top: 2),
            child: Text(
              'Uses your location once to estimate distance. Your exact '
              'location is not stored or shared.',
              style: textTheme.bodySmall,
            ),
          ),
        if (_bucket != null)
          Padding(
            padding: const EdgeInsets.only(left: 22, top: 2),
            child: Text(
              '$_bucket. Approximate, based on the seller area.',
              style: textTheme.bodySmall,
            ),
          ),
        if (_failure != null) ...[
          const SizedBox(height: 6),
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
                  _failure!.error ?? 'Could not get your location.',
                  style: textTheme.bodySmall?.copyWith(
                    color: AppColors.primaryDark,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    if (_failure!.permissionDenied ||
                        _failure!.servicesOff)
                      Expanded(
                        child: TregaButton(
                          label: 'Open settings',
                          secondary: true,
                          onPressed: () =>
                              openLocationFixSettings(_failure!),
                        ),
                      ),
                    if (_failure!.permissionDenied ||
                        _failure!.servicesOff)
                      const SizedBox(width: 8),
                    Expanded(
                      child: TregaButton(
                        label: 'Try again',
                        secondary: true,
                        onPressed: _seeDistance,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
