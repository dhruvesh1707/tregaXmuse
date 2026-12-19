import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../firebase/firebase_providers.dart';

/// Build / environment configuration for the Trega app.
///
/// The API base URL can be overridden at build time without code changes:
/// ```sh
/// flutter run --dart-define=TREGA_API_BASE_URL=https://api.trega.in/v1
/// ```
abstract final class AppConfig {
  static const String baseUrl = String.fromEnvironment(
    'TREGA_API_BASE_URL',
    defaultValue: 'https://api.trega.example.com/v1',
  );

  /// App name shown in UI chrome.
  static const String appName = 'Trega';

  /// Deep-link scheme reserved for Trega links (trega://listing/<id>).
  /// TODO: register scheme in AndroidManifest.xml / Info.plist.
  static const String deepLinkScheme = 'trega';
}

/// Remote feature flags from the `config/app` Firestore doc (public
/// read, console-only write, the same doc the force-update gate reads).
///
/// Flags let the team roll a feature back without a store release:
/// flip the boolean in the console and the app picks it up on the next
/// config read. Every flag fails safe: a missing doc, a missing field,
/// a wrong type, or a failed read all keep the bundled default, so a
/// bad config can never break the app. Field names in Firestore match
/// the Dart names exactly: `videoRequired`, `savedSearchAlerts`,
/// `ratingsEnabled`.
class FeatureFlags {
  /// New listings must carry a product video in the sell flow.
  /// Turn off to make the video optional again (rollback lever).
  final bool videoRequired;

  /// Saved-search match notifications are active.
  final bool savedSearchAlerts;

  /// Buyer and seller ratings are shown and can be submitted.
  final bool ratingsEnabled;

  const FeatureFlags({
    required this.videoRequired,
    required this.savedSearchAlerts,
    required this.ratingsEnabled,
  });

  /// Bundled defaults, used until (and unless) `config/app` loads.
  static const FeatureFlags defaults = FeatureFlags(
    videoRequired: true,
    savedSearchAlerts: true,
    ratingsEnabled: true,
  );

  factory FeatureFlags.fromMap(Map<String, dynamic>? map) {
    if (map == null) return defaults;
    bool flag(String key, bool fallback) {
      final value = map[key];
      return value is bool ? value : fallback;
    }

    return FeatureFlags(
      videoRequired: flag('videoRequired', defaults.videoRequired),
      savedSearchAlerts:
          flag('savedSearchAlerts', defaults.savedSearchAlerts),
      ratingsEnabled: flag('ratingsEnabled', defaults.ratingsEnabled),
    );
  }
}

/// Live feature flags: streams `config/app` so a console flip reaches
/// open apps without a restart. Read it with
/// `ref.watch(featureFlagsProvider).valueOrNull ?? FeatureFlags.defaults`
/// so the UI always has safe values while the first read is in flight
/// or if the read fails.
final featureFlagsProvider = StreamProvider<FeatureFlags>(
  (ref) => ref
      .watch(firestoreServiceProvider)
      .watchAppConfig()
      .map(FeatureFlags.fromMap),
);
