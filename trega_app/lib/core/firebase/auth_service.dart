import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/user.dart';
import 'firestore_service.dart';

/// Phone-OTP authentication backed by Firebase Auth.
///
/// Flow:
///  1. [sendOtp], Firebase sends an SMS to the full E.164 number
///     (country code defaults to +91, editable on the login
///     screen). The returned
///     verificationId is held by the UI (or this service) for step 2.
///  2. [verifyOtp], builds a [PhoneAuthCredential] from verificationId + the
///     6-digit SMS code and signs in. On first sign-in a `users/{uid}` doc is
///     created via [FirestoreService.ensureUser].
///
/// Web note: on Flutter web, [verifyPhoneNumber] needs a reCAPTCHA verifier.
/// The Firebase JS SDK handles it automatically for invisible reCAPTCHA as
/// long as the site domain is allow-listed in the Firebase console
/// (Authentication → Settings → Authorized domains). No app code changes
/// needed, but `flutterfire configure` must include the web app.
class AuthService {
  AuthService({
    required FirebaseAuth auth,
    required FirestoreService firestore,
  })  : _auth = auth,
        _firestore = firestore;

  final FirebaseAuth _auth;
  final FirestoreService _firestore;

  /// SharedPreferences keys for the in-flight OTP attempt. If the OS kills
  /// the app mid-verification (e.g. during the iOS reCAPTCHA round-trip),
  /// the phone screen restores the OTP-entry state instead of dropping the
  /// user back at the phone-number step.
  static const _kPendingVerificationId = 'trega_pending_verification_id';
  static const _kPendingPhone = 'trega_pending_phone';
  static const _kPendingTs = 'trega_pending_ts';

  /// How long a persisted OTP attempt stays restorable (Firebase SMS codes
  /// live ~2 minutes; we allow a generous window for slow round-trips).
  static const _pendingTtl = Duration(minutes: 10);

  /// Persists the phone number the moment the user taps "Send OTP",
  /// *before* Firebase runs. On iOS the reCAPTCHA can appear immediately,
  /// and if the OS kills the app while it is up there is no verificationId
  /// yet; the persisted phone still lets the UI offer a one-tap retry.
  static Future<void> savePendingAttempt({
    required String phoneNumber,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPendingPhone, phoneNumber);
    await prefs.setInt(
        _kPendingTs, DateTime.now().millisecondsSinceEpoch,);
  }

  /// Persists an in-flight OTP attempt. Called when Firebase reports
  /// `codeSent` (adds the verificationId to the attempt saved by
  /// [savePendingAttempt]).
  static Future<void> savePendingVerification({
    required String verificationId,
    required String phoneNumber,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPendingVerificationId, verificationId);
    await prefs.setString(_kPendingPhone, phoneNumber);
    await prefs.setInt(
        _kPendingTs, DateTime.now().millisecondsSinceEpoch,);
  }

  /// Returns the persisted attempt, or `null` when there is none or it is
  /// older than [_pendingTtl]. [verificationId] is null when the app was
  /// killed before Firebase reported `codeSent` (e.g. during the iOS
  /// reCAPTCHA); the phone number is still available so the UI can offer a
  /// one-tap retry instead of a blank phone field.
  static Future<({String? verificationId, String phoneNumber})?>
      loadPendingVerification() async {
    final prefs = await SharedPreferences.getInstance();
    final verificationId = prefs.getString(_kPendingVerificationId);
    final phone = prefs.getString(_kPendingPhone);
    final ts = prefs.getInt(_kPendingTs);
    if (phone == null || ts == null) return null;
    final age =
        DateTime.now().millisecondsSinceEpoch - ts;
    if (age > _pendingTtl.inMilliseconds) {
      await clearPendingVerification();
      return null;
    }
    return (verificationId: verificationId, phoneNumber: phone);
  }

  static Future<void> clearPendingVerification() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kPendingVerificationId);
    await prefs.remove(_kPendingPhone);
    await prefs.remove(_kPendingTs);
  }

  User? get currentUser => _auth.currentUser;

  Stream<User?> authStateChanges() => _auth.authStateChanges();

  /// Builds a full E.164 number from a country code and a
  /// national number as typed, or returns null when the pair
  /// cannot be a valid E.164 number. Spaces, dashes and other
  /// formatting are stripped. Indian numbers get one courtesy:
  /// a trunk `0` (`098765 43210`) is dropped. Validation is the
  /// E.164 shape only (plus, a non-zero country code of 1 to 3
  /// digits, 7 to 15 digits total; exactly 10 national digits
  /// for +91), so Firebase test numbers used in App Review
  /// (for example +1 650-555-xxxx or a +91 test number with a
  /// fixed code) pass exactly like real numbers. Whether a
  /// number is a test number is decided by Firebase Auth from
  /// the console configuration, never by the app.
  static String? e164For(String countryCode, String phoneNumber) {
    final codeDigits = countryCode.replaceAll(RegExp(r'[^0-9]'), '');
    var national = phoneNumber.replaceAll(RegExp(r'[^0-9]'), '');
    if (codeDigits.isEmpty ||
        codeDigits.length > 3 ||
        codeDigits.startsWith('0')) {
      return null;
    }
    if (codeDigits == '91' &&
        national.length == 11 &&
        national.startsWith('0')) {
      national = national.substring(1);
    }
    if (codeDigits == '91' && national.length != 10) return null;
    if (national.length < 6) return null;
    final total = codeDigits.length + national.length;
    if (total < 7 || total > 15) return null;
    return '+$codeDigits$national';
  }

  /// Sends an OTP to the given phone number. [countryCode] defaults to
  /// +91; the login screen lets it be changed so full international
  /// numbers (including Firebase test numbers used in App Review) can
  /// be entered. The number is normalized to E.164 first; an
  /// unusable number fails through [onError] without calling
  /// Firebase.
  ///
  /// Calls [onCodeSent] with the verificationId when the SMS is dispatched.
  /// [onAutoVerified] fires on Android auto-retrieval / instant verification.
  Future<void> sendOtp({
    required String phoneNumber,
    String countryCode = '+91',
    required void Function(String verificationId, int? resendToken) onCodeSent,
    required void Function(String message) onError,
    void Function(PhoneAuthCredential credential)? onAutoVerified,
  }) async {
    final fullPhone = e164For(countryCode, phoneNumber);
    if (fullPhone == null) {
      onError('Enter a valid mobile number.');
      return;
    }
    await _auth.verifyPhoneNumber(
      phoneNumber: fullPhone,
      timeout: const Duration(seconds: 60),
      verificationCompleted: (credential) async {
        // Android auto-retrieval / instant verification path.
        onAutoVerified?.call(credential);
      },
      verificationFailed: (e) {
        debugPrint('Trega phone auth failed: ${e.code} ${e.message}');
        onError(_friendlyError(e));
      },
      codeSent: (verificationId, resendToken) {
        onCodeSent(verificationId, resendToken);
      },
      codeAutoRetrievalTimeout: (verificationId) {
        // SMS not auto-retrieved in time, user types the code manually.
        debugPrint('Trega auto-retrieval timeout for $verificationId');
      },
    );
  }

  /// Verifies the SMS code and signs the user in, creating the Firestore
  /// user document on first login.
  ///
  /// Returns the signed-in user plus whether this was their first-ever
  /// sign-in (so the UI can route new users through profile setup).
  Future<({AppUser user, bool isNewUser})> verifyOtp({
    required String verificationId,
    required String smsCode,
    required String phoneNumber,
  }) async {
    final credential = PhoneAuthProvider.credential(
      verificationId: verificationId,
      smsCode: smsCode,
    );
    return _signInWithCredential(
      credential,
      phoneNumber: phoneNumber,
    );
  }

  /// Signs in with an auto-retrieved credential (Android).
  Future<({AppUser user, bool isNewUser})> signInWithAutoCredential(
    PhoneAuthCredential credential, {
    required String phoneNumber,
  }) =>
      _signInWithCredential(credential, phoneNumber: phoneNumber);

  Future<({AppUser user, bool isNewUser})> _signInWithCredential(
    PhoneAuthCredential credential, {
    required String phoneNumber,
  }) async {
    final userCredential = await _auth.signInWithCredential(credential);
    final firebaseUser = userCredential.user;
    if (firebaseUser == null) {
      throw StateError('Firebase sign-in returned no user.');
    }

    // Create the users/{uid} doc on first sign-in; never overwrite existing.
    final isNewUser =
        await _firestore.ensureUser(firebaseUser.uid, phone: phoneNumber);
    // Register this device for push notifications (best-effort; never
    // blocks sign-in). Sign-in never pops the system permission
    // prompt on its own: the login screen explains notifications
    // first (pre-prompt) and only an explicit Allow asks the
    // system. When permission was already granted earlier, the
    // token is saved straight away. Token refreshes are picked
    // up for the session.
    unawaited(registerFcmTokenIfPermitted(firebaseUser.uid));

    final stored = await _firestore.getUser(firebaseUser.uid);
    final appUser = stored ??
        AppUser(
          id: firebaseUser.uid,
          name: firebaseUser.displayName ?? '',
          phone: phoneNumber,
          avatarUrl: firebaseUser.photoURL,
          joinedAt: DateTime.now(),
        );
    await clearPendingVerification();
    return (user: appUser, isNewUser: isNewUser);
  }

  /// Saves the FCM device token to the user doc. Skipped on web (needs a
  /// VAPID key), push targets Android/iOS in v1.
  static bool _fcmRefreshHooked = false;

  static const _kPushPrePromptSeen = 'trega_push_preprompt_seen';

  /// Whether the one-time notifications explanation (pre-prompt)
  /// has already been shown on this device.
  static Future<bool> pushPrePromptSeen() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_kPushPrePromptSeen) ?? false;
  }

  static Future<void> markPushPrePromptSeen() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_kPushPrePromptSeen, true);
  }

  /// Current system notification permission, without prompting.
  Future<AuthorizationStatus> pushPermissionStatus() async {
    if (kIsWeb) return AuthorizationStatus.notDetermined;
    final settings =
        await FirebaseMessaging.instance.getNotificationSettings();
    return settings.authorizationStatus;
  }

  /// Saves the device token when notification permission is
  /// already granted. Never prompts; safe to call at sign-in.
  Future<void> registerFcmTokenIfPermitted(String uid) async {
    try {
      if (kIsWeb) return;
      final status = await pushPermissionStatus();
      if (status != AuthorizationStatus.authorized &&
          status != AuthorizationStatus.provisional) {
        return;
      }
      await _saveFcmToken(uid);
    } catch (e) {
      debugPrint('FCM token registration skipped: $e');
    }
  }

  /// Asks the system for notification permission (only ever
  /// called after the user tapped Allow on the pre-prompt, or
  /// turned a notification toggle on in Settings) and saves the
  /// token when granted.
  Future<void> requestPushPermissionAndRegister(String uid) async {
    try {
      if (kIsWeb) return;
      final messaging = FirebaseMessaging.instance;
      final settings = await messaging.requestPermission();
      if (settings.authorizationStatus == AuthorizationStatus.authorized ||
          settings.authorizationStatus == AuthorizationStatus.provisional) {
        await _saveFcmToken(uid);
      }
    } catch (e) {
      debugPrint('FCM token registration skipped: $e');
    }
  }

  Future<void> _saveFcmToken(String uid) async {
    final messaging = FirebaseMessaging.instance;
    final token = await messaging.getToken();
    if (token != null) {
      await _firestore.saveFcmToken(uid, token);
    }
    if (!_fcmRefreshHooked) {
      _fcmRefreshHooked = true;
      messaging.onTokenRefresh.listen((t) {
        _firestore.saveFcmToken(uid, t).catchError((_) {});
      });
    }
  }

  Future<void> signOut() async {
    await clearPendingVerification();
    await _auth.signOut();
  }

  String _friendlyError(FirebaseAuthException e) {
    switch (e.code) {
      case 'invalid-phone-number':
        return 'That phone number looks invalid. Please check and retry.';
      case 'too-many-requests':
        return 'Too many attempts. Please wait a few minutes and try again.';
      case 'quota-exceeded':
        return 'SMS quota exceeded. Please try again later.';
      case 'operation-not-allowed':
        // Thrown when the Firebase console's SMS region policy blocks the
        // destination region (Authentication → Settings → SMS region
        // policy). Nothing the app can do, the region must be allowlisted.
        return 'SMS sign-in is blocked for this region in the Firebase console. Please contact support.';
      default:
        return 'Could not send OTP (${e.code}). Please try again.';
    }
  }
}
