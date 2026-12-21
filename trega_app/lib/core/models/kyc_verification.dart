/// Status of an Aadhaar KYC attempt, stored in `kycVerifications/{uid}`.
///
/// Canonical values (`trega_functions/FIRESTORE_MODEL.md`):
/// `otp_sent` → `verified` | `failed`. When no document exists the user is
/// treated as unverified.
enum KycStatus {
  unverified,
  otpSent,
  verified,
  failed,
}

extension KycStatusWire on KycStatus {
  String get wireValue {
    switch (this) {
      case KycStatus.unverified:
        return 'unverified';
      case KycStatus.otpSent:
        return 'otp_sent';
      case KycStatus.verified:
        return 'verified';
      case KycStatus.failed:
        return 'failed';
    }
  }

  static KycStatus fromWire(String value) {
    return KycStatus.values.firstWhere(
      (s) => s.wireValue == value,
      orElse: () => KycStatus.unverified,
    );
  }
}

/// Aadhaar verification record.
///
/// Data minimization: the Aadhaar number itself is NEVER stored,
/// and neither are the demographic details the provider returns
/// during the check. The server keeps only the BulkPe `refId`,
/// the verified name, the verification result, a one-way
/// Aadhaar fingerprint, the consent time, and an `ageVerified`
/// note recording that the seller proved they are 18 or older.
/// Date of birth is used by the server in the moment of
/// verification to compute that note and is then discarded;
/// gender and address are never kept. The actual BulkPe calls
/// happen in Cloud Functions (which hold the API token); the app
/// only invokes the `requestAadhaarOtp` / `verifyAadhaarOtp`
/// callables via [FunctionsService].
class KycVerification {
  final String uid;
  final KycStatus status;
  final String? refId;
  final String? name;

  /// True once the server confirmed the seller is 18 or older.
  final bool ageVerified;

  /// Why the last attempt failed, when the server recorded one:
  /// `under_18` or `age_unproven`.
  final String? failureReason;

  const KycVerification({
    required this.uid,
    this.status = KycStatus.unverified,
    this.refId,
    this.name,
    this.ageVerified = false,
    this.failureReason,
  });

  static KycVerification fromFirestore(Map<String, dynamic> data, String uid) {
    return KycVerification(
      uid: uid,
      status: KycStatusWire.fromWire(data['status'] as String? ?? ''),
      refId: data['refId'] as String?,
      name: data['name'] as String?,
      ageVerified: data['ageVerified'] as bool? ?? false,
      failureReason: data['failureReason'] as String?,
    );
  }
}
