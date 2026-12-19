import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:dio/dio.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'app.dart';
import 'core/firebase/functions_service.dart';
import 'core/navigation/deep_link.dart';
import 'core/referral/referral_attribution.dart';
import 'core/widgets/trega_toast.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'core/network/connectivity_service.dart';
import 'core/notifications/notification_router.dart';
import 'features/listing_detail/screens/listing_detail_screen.dart';
import 'firebase_options.dart';

/// Entry point for the Trega marketplace app.
///
/// Backend: Firebase project `tregaxmuse`.
/// Run `flutterfire configure --project=tregaxmuse` once on your machine to
/// generate the real `lib/firebase_options.dart` before first run.
///
/// Handles notification taps that arrive while the app is terminated.
/// Background/killed presentation is the OS's (FCM tray); foreground
/// pushes on Android are shown via flutter_local_notifications below.
///
/// Observability: Firebase Crashlytics (crash reporting) + Firebase
/// Performance Monitoring (app-start, screen & network traces) ride on the
/// existing tregaxmuse project, no keys, no extra accounts, no build flags.
/// Crash collection is disabled in debug builds.
@pragma('vm:entry-point')
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );
}

/// Local notifications, Android foreground display. FCM presents pushes
/// itself when the app is backgrounded or killed, but a push that arrives
/// while the app is OPEN is handed to Dart and never shown; this plugin
/// turns it into a banner. The channel id must match the manifest's
/// default_notification_channel_id and the backend's FCM channelId.
const String _alertsChannelId = 'trega_alerts';

final FlutterLocalNotificationsPlugin _localNotifications =
    FlutterLocalNotificationsPlugin();

/// The shared Android notification style for foreground pushes.
AndroidNotificationDetails _androidDetails({
  StyleInformation? styleInformation,
}) {
  return AndroidNotificationDetails(
    _alertsChannelId,
    'Trega alerts',
    channelDescription: 'Offers, order updates and listing alerts from Trega.',
    importance: Importance.high,
    priority: Priority.high,
    icon: '@drawable/ic_stat_notification',
    styleInformation: styleInformation,
  );
}

/// Shows a foreground push as a local notification. The payload is the
/// FCM data map as JSON, so a tap routes exactly like a tray-push tap.
Future<void> _showForegroundPush(RemoteMessage message) async {
  // iOS presents foreground pushes itself (see the presentation options
  // in main); only Android needs the local-notification path.
  if (defaultTargetPlatform != TargetPlatform.android) return;
  final notification = message.notification;
  if (notification == null) return;
  // Rich pushes (campaigns) carry an image URL in the data payload:
  // download it and show the big-picture style. Any failure falls back
  // to the plain banner, a push must never be lost over a photo.
  var details = _androidDetails();
  final imageUrl = message.data['imageUrl']?.toString();
  if (imageUrl != null && imageUrl.isNotEmpty) {
    try {
      final response = await Dio().get<List<int>>(
        imageUrl,
        options: Options(
          responseType: ResponseType.bytes,
          receiveTimeout: const Duration(seconds: 5),
        ),
      );
      final bytes = response.data;
      if (bytes != null && bytes.isNotEmpty) {
        final bitmap = ByteArrayAndroidBitmap(Uint8List.fromList(bytes));
        details = _androidDetails(
          styleInformation: BigPictureStyleInformation(
            bitmap,
            largeIcon: bitmap,
          ),
        );
      }
    } catch (_) {
      // Keep the plain details.
    }
  }
  await _localNotifications.show(
    message.hashCode,
    notification.title,
    notification.body,
    NotificationDetails(android: details),
    payload: jsonEncode(message.data),
  );
}

/// A tap on a foreground-shown local notification. The app is alive, so
/// route immediately through the same resolver tray taps use.
void _onLocalNotificationTap(NotificationResponse response) {
  final payload = response.payload;
  if (payload == null || payload.isEmpty) return;
  Map<String, dynamic> data;
  try {
    data = jsonDecode(payload) as Map<String, dynamic>;
  } catch (_) {
    return;
  }
  final target = targetForNotification(
    type: data['type']?.toString() ?? 'system',
    data: data,
  );
  if (target == null) return;
  tregaNavigatorKey.currentState
      ?.pushNamed(target.routeName, arguments: target.arguments);
}

/// Creates the Android alerts channel (high importance = banner + sound)
/// and wires the foreground-display path. Called once at startup.
/// Android only: iOS presents foreground pushes itself (see the
/// presentation options in main), and flutter_local_notifications
/// throws an ArgumentError on iOS when no Darwin settings are supplied,
/// so the plugin must not be touched at all off Android. This runs
/// before runApp, so throwing here would strand the app on a blank
/// screen, the guard is load-bearing, not cosmetic.
Future<void> _initLocalNotifications() async {
  if (defaultTargetPlatform != TargetPlatform.android) return;
  await _localNotifications.initialize(
    InitializationSettings(
      android: AndroidInitializationSettings('@drawable/ic_stat_notification'),
    ),
    onDidReceiveNotificationResponse: _onLocalNotificationTap,
  );
  await _localNotifications
      .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(
        AndroidNotificationChannel(
          _alertsChannelId,
          'Trega alerts',
          description: 'Offers, order updates and listing alerts from Trega.',
          importance: Importance.high,
        ),
      );
  FirebaseMessaging.onMessage.listen(_showForegroundPush);
}

/// Routes a tapped push notification to the screen it is about.
void _routePushMessage(RemoteMessage message) {
  final target = targetForNotification(
    type: message.data['type']?.toString() ?? 'system',
    data: message.data,
  );
  if (target == null) return;
  tregaNavigatorKey.currentState
      ?.pushNamed(target.routeName, arguments: target.arguments);
}

/// Deep links from shared listings and referral invites:
///   - trega://listing/<id> (custom scheme), and
///   - https://listings.trega.in/l/<id> (Android App Links, the manifest
///     declares autoVerify for this host/path, and assetlinks.json proves
///     ownership). The old https://tregaxmuse.web.app/l/<id> form is still
///     accepted for links shared before the domain migration.
/// Cold start: stashed for the splash screen (navigator isn't up yet),
/// same mechanism as a tapped push on a terminated app.
/// Warm (app already running): routed immediately like a tapped push.
/// Referral links: trega://referral/<code> and
/// https://trega.in/r/<code> (the share link). The code is
/// stashed on-device; attribution happens at profile setup for
/// new users, at sign-in for returning users inside the
/// window, or right away on a warm link when already signed
/// in. Server rules decide eligibility; the outcome renders
/// as a toast and never blocks anything.
///
/// Note: https app-link verification for trega.in (assetlinks
/// plus the manifest intent filter) is a native-config step;
/// the custom scheme works wherever the scheme is registered.
Future<void> _handleReferralLink(String code, {required bool cold}) async {
  final normalized = ReferralCodeStore.normalize(code);
  if (normalized == null) return;
  await ReferralCodeStore.save(normalized);
  if (cold) return;
  if (FirebaseAuth.instance.currentUser == null) return;
  final functions =
      FunctionsService(FirebaseFunctions.instanceFor(region: 'asia-south1'));
  final result = await attemptStashedReferral(functions);
  if (result == null) return;
  final context = tregaNavigatorKey.currentContext;
  if (context == null || !context.mounted) return;
  await showTregaToast(
    context,
    result.message,
    title: result.applied ? 'Referral applied' : 'Referral code',
    kind: result.applied ? TregaToastKind.success : TregaToastKind.info,
  );
}

void _handleDeepLink(Uri uri, {required bool cold}) {
  String? referralCode;
  if (uri.scheme == 'trega' && uri.host == 'referral') {
    referralCode =
        uri.pathSegments.isNotEmpty ? uri.pathSegments.first : null;
  } else if (uri.scheme == 'https' &&
      uri.host == 'trega.in' &&
      uri.pathSegments.length >= 2 &&
      uri.pathSegments.first == 'r') {
    referralCode = uri.pathSegments[1];
  }
  if (referralCode != null && referralCode.isNotEmpty) {
    unawaited(_handleReferralLink(referralCode, cold: cold));
    return;
  }
  String? id;
  if (uri.scheme == 'trega' && uri.host == 'listing') {
    id = uri.pathSegments.isNotEmpty ? uri.pathSegments.first : null;
  } else if (uri.scheme == 'https' &&
      (uri.host == 'listings.trega.in' || uri.host == 'tregaxmuse.web.app') &&
      uri.pathSegments.length >= 2 &&
      uri.pathSegments.first == 'l') {
    id = uri.pathSegments[1];
  }
  if (id == null || id.isEmpty) return;
  const route = ListingDetailScreen.routeName;
  if (cold) {
    pendingNotificationTarget =
        NotificationTarget(route, ListingDetailArgs(listingId: id));
  } else {
    tregaNavigatorKey.currentState
        ?.pushNamed(route, arguments: ListingDetailArgs(listingId: id));
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );

  // Crashlytics: every Flutter framework error...
  FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;
  // ...and every uncaught async error outside the framework.
  PlatformDispatcher.instance.onError = (error, stack) {
    FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
    return true;
  };
  // No crash noise from debug builds; release/profile report
  // normally. Collection toggling does not gate the first
  // frame, so it runs unawaited: the error handlers above are
  // already wired synchronously.
  unawaited(
    FirebaseCrashlytics.instance
        .setCrashlyticsCollectionEnabled(!kDebugMode)
        .catchError((_) {}),
  );

  FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);

  // iOS: show the banner + badge + sound even when the app is
  // in the foreground. Without this, foreground pushes are
  // silently swallowed. Unawaited for startup: presentation
  // options matter when a push arrives, not for first paint.
  unawaited(
    FirebaseMessaging.instance
        .setForegroundNotificationPresentationOptions(
          alert: true,
          badge: true,
          sound: true,
        )
        .catchError((_) {}),
  );

  // Android: create the alerts channel + show foreground
  // pushes (FCM never displays a push while the app is open).
  // No-op pieces on iOS. Unawaited for startup: the channel
  // and the foreground listener land moments after first
  // paint, before any push can realistically arrive. The
  // Android-only guard inside stays load-bearing.
  unawaited(_initLocalNotifications().catchError((_) {}));

  // Tapping a push while the app is backgrounded: the navigator is already
  // up, so route straight away.
  FirebaseMessaging.onMessageOpenedApp.listen(_routePushMessage);
  // Tapping a push while the app is terminated: stash the target, the
  // splash screen pushes it once initial routing settles.
  FirebaseMessaging.instance.getInitialMessage().then((message) {
    if (message == null) return;
    pendingNotificationTarget = targetForNotification(
      type: message.data['type']?.toString() ?? 'system',
      data: message.data,
    );
  });

  // Shared-listing deep links (trega://listing/<id>,
  // https://listings.trega.in/l/<id>, legacy tregaxmuse.web.app form too).
  //
  // The launch link is exposed for the splash screen: it awaits it (bounded)
  // before consuming the stashed cold-start target, so a slow platform
  // channel can't slip the link in after the splash already read the empty
  // stash and silently drop it.
  launchDeepLink = tregaAppLinks.getInitialLink().then((uri) {
    if (uri != null) _handleDeepLink(uri, cold: true);
    return uri;
  }).catchError((_) => null);
  tregaAppLinks.uriLinkStream.listen(
    (uri) => _handleDeepLink(uri, cold: false),
    onError: (_) {},
  );

  // Local cache: Firestore keeps query results on disk and serves them
  // instantly on cold start / offline, then syncs with the server in the
  // background. Must be set before any Firestore read happens.
  FirebaseFirestore.instance.settings = const Settings(
    persistenceEnabled: true,
    cacheSizeBytes: Settings.CACHE_SIZE_UNLIMITED,
  );

  // Connectivity: start monitoring alongside first paint
  // instead of gating it. The service defaults to online and
  // corrects itself on the first platform read, so the
  // offline pill settles within the first frames; network
  // actions re-check at tap time either way.
  unawaited(ConnectivityService.instance.init().catchError((_) {}));

  runApp(const ProviderScope(child: TregaApp()));
}
