import 'dart:async';

import 'package:geocoding/geocoding.dart';
import 'package:geolocator/geolocator.dart';

/// A pickup location chosen by the seller: either a precise GPS
/// point (optionally fine-tuned on the map) or an explicit manual
/// fallback where only the typed address exists.
///
/// The precise point is stored owner-only in
/// `listings/{id}/private/details`. The public listing carries only
/// [latApprox]/[lngApprox] (rounded to 2 decimal places, about a
/// 1 km grid) plus the city, so buyers get distance buckets without
/// ever seeing the seller's exact spot.
class PickupLocationData {
  final double? lat;
  final double? lng;

  /// GPS accuracy radius in meters at capture time. When the seller
  /// moved the map pin, this stays the GPS accuracy and
  /// [pinAdjusted] records that the stored point is the pin.
  final double? accuracyM;
  final DateTime? capturedAt;

  /// True when the point came from GPS, false for manual entry.
  final bool verified;

  /// True when the seller moved the pin on the map after capture.
  final bool pinAdjusted;

  /// Reverse-geocoded facts for the stored point, when available.
  final String? geocodedCity;
  final String? geocodedState;
  final String? geocodedPincode;

  /// Short human label for the area, e.g. "Baner, Pune".
  final String? areaLabel;

  const PickupLocationData({
    this.lat,
    this.lng,
    this.accuracyM,
    this.capturedAt,
    required this.verified,
    this.pinAdjusted = false,
    this.geocodedCity,
    this.geocodedState,
    this.geocodedPincode,
    this.areaLabel,
  });

  /// The manual fallback: no coordinates, address fields only.
  const PickupLocationData.manual()
      : lat = null,
        lng = null,
        accuracyM = null,
        capturedAt = null,
        verified = false,
        pinAdjusted = false,
        geocodedCity = null,
        geocodedState = null,
        geocodedPincode = null,
        areaLabel = null;

  bool get hasPoint => lat != null && lng != null;

  /// `gps` or `manual`, the wire value for `locationSource`.
  String get source => verified ? 'gps' : 'manual';

  /// Coordinates rounded to 2 decimal places for the public doc.
  double? get latApprox => lat == null ? null : roundApprox(lat!);
  double? get lngApprox => lng == null ? null : roundApprox(lng!);

  PickupLocationData copyWith({
    double? lat,
    double? lng,
    bool? pinAdjusted,
    String? geocodedCity,
    String? geocodedState,
    String? geocodedPincode,
    String? areaLabel,
  }) {
    return PickupLocationData(
      lat: lat ?? this.lat,
      lng: lng ?? this.lng,
      accuracyM: accuracyM,
      capturedAt: capturedAt,
      verified: verified,
      pinAdjusted: pinAdjusted ?? this.pinAdjusted,
      geocodedCity: geocodedCity ?? this.geocodedCity,
      geocodedState: geocodedState ?? this.geocodedState,
      geocodedPincode: geocodedPincode ?? this.geocodedPincode,
      areaLabel: areaLabel ?? this.areaLabel,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'lat': lat,
      'lng': lng,
      'accuracyM': accuracyM,
      'capturedAt': capturedAt?.toIso8601String(),
      'verified': verified,
      'pinAdjusted': pinAdjusted,
      'geocodedCity': geocodedCity,
      'geocodedState': geocodedState,
      'geocodedPincode': geocodedPincode,
      'areaLabel': areaLabel,
    };
  }

  factory PickupLocationData.fromJson(Map<String, dynamic> json) {
    return PickupLocationData(
      lat: (json['lat'] as num?)?.toDouble(),
      lng: (json['lng'] as num?)?.toDouble(),
      accuracyM: (json['accuracyM'] as num?)?.toDouble(),
      capturedAt: json['capturedAt'] == null
          ? null
          : DateTime.tryParse(json['capturedAt'] as String),
      verified: json['verified'] as bool? ?? false,
      pinAdjusted: json['pinAdjusted'] as bool? ?? false,
      geocodedCity: json['geocodedCity'] as String?,
      geocodedState: json['geocodedState'] as String?,
      geocodedPincode: json['geocodedPincode'] as String?,
      areaLabel: json['areaLabel'] as String?,
    );
  }
}

/// Rounds a coordinate to 2 decimal places (about a 1 km grid).
double roundApprox(double value) => (value * 100).round() / 100;

/// Why a capture failed, so the UI can offer the right fix.
enum PickupFixError {
  servicesOff,
  permissionDenied,
  permissionDeniedForever,
  noFix,
  unknown,
}

/// Outcome of [capturePickupFix]: data on success, a typed error
/// with a seller-facing message on failure.
class PickupFixResult {
  final PickupLocationData? data;
  final PickupFixError? errorKind;
  final String? errorMessage;

  const PickupFixResult.success(this.data)
      : errorKind = null,
        errorMessage = null;

  const PickupFixResult.failure(this.errorKind, this.errorMessage)
      : data = null;

  bool get ok => data != null;
}

/// Captures the most precise GPS fix available right now.
///
/// Strategy: listen to the position stream at
/// [LocationAccuracy.bestForNavigation] for up to 10 seconds,
/// keep the fix with the smallest accuracy radius, and stop early
/// once accuracy reaches 10 m or better. The first fix a phone
/// reports is often a coarse network estimate; waiting for the
/// stream to settle is what makes the pickup point trustworthy.
///
/// [onProgress] receives the best accuracy seen so far, in meters,
/// so the UI can show the fix tightening. Reverse geocoding runs
/// after the fix and never fails the capture: a point without a
/// geocoded city is still a verified point.
Future<PickupFixResult> capturePickupFix({
  void Function(double accuracyM)? onProgress,
}) async {
  final serviceOn = await Geolocator.isLocationServiceEnabled();
  if (!serviceOn) {
    return const PickupFixResult.failure(
      PickupFixError.servicesOff,
      'Location is switched off on this phone. '
      'Turn it on so the courier can find your pickup point, '
      'or enter your address manually below.',
    );
  }

  var permission = await Geolocator.checkPermission();
  if (permission == LocationPermission.denied) {
    permission = await Geolocator.requestPermission();
  }
  if (permission == LocationPermission.deniedForever) {
    return const PickupFixResult.failure(
      PickupFixError.permissionDeniedForever,
      'Location permission is blocked for Trega. '
      'Allow it in your phone settings so the courier can find '
      'your pickup point, or enter your address manually below.',
    );
  }
  if (permission == LocationPermission.denied ||
      permission == LocationPermission.unableToDetermine) {
    return const PickupFixResult.failure(
      PickupFixError.permissionDenied,
      'We could not get location permission. '
      'An exact pickup point means fewer failed pickups. '
      'You can try again, or enter your address manually below.',
    );
  }

  final completer = Completer<PickupFixResult>();
  Position? best;
  StreamSubscription<Position>? subscription;
  Timer? timer;

  void finish(PickupFixResult result) {
    if (completer.isCompleted) return;
    timer?.cancel();
    subscription?.cancel();
    completer.complete(result);
  }

  Future<void> finishWithBest() async {
    final position = best;
    if (position == null) {
      finish(
        const PickupFixResult.failure(
          PickupFixError.noFix,
          'We could not get a GPS fix. '
          'Try again near a window or outdoors, '
          'or enter your address manually below.',
        ),
      );
      return;
    }
    final geo = await reverseGeocode(position.latitude, position.longitude);
    finish(
      PickupFixResult.success(
        PickupLocationData(
          lat: position.latitude,
          lng: position.longitude,
          accuracyM: position.accuracy,
          capturedAt: position.timestamp,
          verified: true,
          geocodedCity: geo?.city,
          geocodedState: geo?.state,
          geocodedPincode: geo?.pincode,
          areaLabel: geo?.areaLabel,
        ),
      ),
    );
  }

  timer = Timer(const Duration(seconds: 10), () {
    finishWithBest();
  });

  subscription = Geolocator.getPositionStream(
    locationSettings: const LocationSettings(
      accuracy: LocationAccuracy.bestForNavigation,
      distanceFilter: 0,
    ),
  ).listen(
    (position) {
      final current = best;
      // An accuracy of 0 means "unknown" on some Android devices;
      // treat it as worse than any real reading.
      final accuracy = position.accuracy <= 0 ? 9999.0 : position.accuracy;
      if (current == null || accuracy < current.accuracy) {
        best = position;
        onProgress?.call(accuracy);
      }
      if (accuracy <= 10) {
        finishWithBest();
      }
    },
    onError: (Object error) {
      if (error is LocationServiceDisabledException) {
        finish(
          const PickupFixResult.failure(
            PickupFixError.servicesOff,
            'Location is switched off on this phone. '
            'Turn it on so the courier can find your pickup point, '
            'or enter your address manually below.',
          ),
        );
      } else if (error is PermissionDeniedException) {
        finish(
          const PickupFixResult.failure(
            PickupFixError.permissionDenied,
            'We could not get location permission. '
            'An exact pickup point means fewer failed pickups. '
            'You can try again, or enter your address manually below.',
          ),
        );
      } else {
        finishWithBest();
      }
    },
  );

  return completer.future;
}

/// Reverse-geocoded facts for one point. Null when the platform
/// geocoder has no answer or fails; callers keep the typed address.
Future<({String? city, String? state, String? pincode, String? areaLabel})?>
    reverseGeocode(double lat, double lng) async {
  try {
    final places = await placemarkFromCoordinates(lat, lng);
    if (places.isEmpty) return null;
    final place = places.first;
    String? clean(String? value) {
      final trimmed = value?.trim();
      return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
    }

    final city = clean(place.locality) ?? clean(place.subAdministrativeArea);
    final state = clean(place.administrativeArea);
    final pincode = clean(place.postalCode);
    final area = clean(place.subLocality);
    final labelParts = <String>[
      if (area != null) area,
      if (city != null) city,
    ];
    return (
      city: city,
      state: state,
      pincode: pincode,
      areaLabel: labelParts.isEmpty ? null : labelParts.join(', '),
    );
  } catch (_) {
    return null;
  }
}
