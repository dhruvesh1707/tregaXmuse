import 'package:shared_preferences/shared_preferences.dart';

import '../firebase/functions_service.dart';

/// On-device stash for a referral code that arrived before the
/// user could be attributed (a shared link opened while signed
/// out, or during signup).
///
/// The code is kept until attribution succeeds or the user
/// replaces it on the profile setup screen. Attribution itself is
/// server-side (`attributeReferral`): first login only, refused
/// when already attributed or the account is older than 7 days.
class ReferralCodeStore {
  static const _key = 'trega_pending_referral_code_v1';

  /// Normalizes a code the way codes are shared: trimmed and
  /// uppercased. Returns null for empty input.
  static String? normalize(String? raw) {
    final v = raw?.trim().toUpperCase() ?? '';
    return v.isEmpty ? null : v;
  }

  static Future<void> save(String code) async {
    final normalized = normalize(code);
    if (normalized == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key, normalized);
    } catch (_) {
      // A failed stash only loses the prefill; manual entry on
      // the setup and referral screens still works.
    }
  }

  static Future<String?> read() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return normalize(prefs.getString(_key));
    } catch (_) {
      return null;
    }
  }

  static Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key);
    } catch (_) {
      // Nothing to surface: the server refuses double attribution.
    }
  }
}

/// Outcome of one attribution attempt, ready to render.
class ReferralAttributionResult {
  final bool applied;

  /// Honest, user-facing explanation of what happened.
  final String message;

  const ReferralAttributionResult({
    required this.applied,
    required this.message,
  });
}

/// Calls `attributeReferral` for [code] and turns the result into
/// a renderable outcome. Never throws: signup must never be
/// blocked by a referral problem, so every failure comes back as
/// a message the caller shows while letting the user continue.
///
/// On success the stashed code is cleared. On failure the stash
/// is kept only when the failure looks transient (network), so a
/// retry stays one tap; a definitive refusal (invalid code,
/// already attributed, window closed) clears it.
Future<ReferralAttributionResult> attemptReferralAttribution(
  FunctionsService functions,
  String code,
) async {
  final normalized = ReferralCodeStore.normalize(code);
  if (normalized == null) {
    return const ReferralAttributionResult(
      applied: false,
      message: 'Enter a referral code first.',
    );
  }
  try {
    await functions.attributeReferral(code: normalized);
    await ReferralCodeStore.clear();
    return const ReferralAttributionResult(
      applied: true,
      message: 'Referral applied. You and your friend each get '
          'Rs 100 on UPI after your first completed order.',
    );
  } catch (e) {
    final message = functionsErrorMessage(
      e,
      fallback: 'That referral code could not be applied. '
          'Check the code and try again, or continue without it.',
    );
    final lower = e.toString().toLowerCase();
    final transient = lower.contains('unavailable') ||
        lower.contains('network') ||
        lower.contains('deadline');
    if (!transient) {
      await ReferralCodeStore.clear();
    }
    return ReferralAttributionResult(applied: false, message: message);
  }
}

/// Attributes the stashed code, when one exists. Returns null
/// when there is nothing stashed, so callers can stay silent.
Future<ReferralAttributionResult?> attemptStashedReferral(
  FunctionsService functions,
) async {
  final code = await ReferralCodeStore.read();
  if (code == null) return null;
  return attemptReferralAttribution(functions, code);
}
