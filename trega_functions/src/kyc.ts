import * as admin from "firebase-admin";
import { createHash, createHmac } from "crypto";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import { BULKPE_API_TOKEN, BULKPE_BASE, KYC_SALT } from "./config";
import { assertText } from "./validate";
import {
  BANNED_MESSAGE,
  hasActiveBanByFingerprint,
  hasActiveBanByPhoneHash,
  phoneHashFor,
} from "./safety";

export type KycStatus = "unverified" | "pending" | "verified" | "rejected";

interface BulkPeResponse {
  status: boolean;
  statusCode: number;
  message?: string;
  data?: {
    ref_id?: string;
    status?: string;
    // Fields returned by verifyAadharOtp on VALID. Of these,
    // only `name` is ever persisted. `dob` and `year_of_birth`
    // are read in memory to compute the 18-plus verdict and then
    // discarded; `gender`, `care_of` and `address` are ignored.
    name?: string;
    dob?: string;
    gender?: string;
    care_of?: string;
    address?: string;
    year_of_birth?: string;
    mobile_hash?: string;
    split_address?: Record<string, string>;
  };
}

async function bulkpePost(
  path: string,
  payload: Record<string, unknown>
): Promise<BulkPeResponse> {
  const token = BULKPE_API_TOKEN.value();
  if (!token) {
    throw new HttpsError("failed-precondition", "KYC provider is not configured.");
  }
  const res = await fetch(`${BULKPE_BASE}${path}`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${token}`,
    },
    body: JSON.stringify(payload),
  });
  if (!res.ok) {
    // BulkPe usually returns a JSON {message} even on errors, surface it
    // instead of a generic failure so the app can tell the user what
    // actually happened (bad number, provider outage, bad token, ...).
    let detail = "";
    try {
      detail = (await res.text()).slice(0, 300);
    } catch {
      /* ignore */
    }
    logger.warn("BulkPe KYC provider error", { path, status: res.status, detail });
    let message = `KYC provider error (HTTP ${res.status}). Please try again.`;
    try {
      const parsed = JSON.parse(detail) as { message?: string };
      if (parsed?.message) message = parsed.message;
    } catch {
      /* keep default */
    }
    throw new HttpsError("unavailable", message);
  }
  return (await res.json()) as BulkPeResponse;
}

/** UIDAI-issued Aadhaar numbers are 12 digits and never start with 0 or 1. */
export function assertValidAadhaar(aadhaar: unknown): asserts aadhaar is string {
  if (typeof aadhaar !== "string" || !/^[2-9]\d{11}$/.test(aadhaar.trim())) {
    throw new HttpsError("invalid-argument", "Enter a valid 12-digit Aadhaar number.");
  }
}

/** Parses a provider date of birth into a UTC date, or null when
 * the value is not a full date. Accepts the shapes UIDAI-backed
 * providers return: `YYYY-MM-DD`, `DD-MM-YYYY`, `DD/MM/YYYY` and
 * `YYYY/MM/DD`. The parsed value is used in memory only, to
 * compute the 18-plus verdict; it is never persisted. */
export function parseDob(raw: string | undefined): Date | null {
  if (!raw) return null;
  const m = raw.trim().match(/^(\d{4})[-\/](\d{1,2})[-\/](\d{1,2})$/) ??
    raw.trim().match(/^(\d{1,2})[-\/](\d{1,2})[-\/](\d{4})$/);
  if (!m) return null;
  const first = Number(m[1]);
  const second = Number(m[2]);
  const third = Number(m[3]);
  const year = first > 31 ? first : third;
  const month = second;
  const day = first > 31 ? third : first;
  if (month < 1 || month > 12 || day < 1 || day > 31) return null;
  const date = new Date(Date.UTC(year, month - 1, day));
  // Reject overflow dates like 31-02-1990 rolling into March.
  if (
    date.getUTCFullYear() !== year ||
    date.getUTCMonth() !== month - 1 ||
    date.getUTCDate() !== day
  ) {
    return null;
  }
  return date;
}

/** True when the person is 18 or older today (UTC). Returns null
 * when age cannot be proven from the provider response: no
 * parseable full date of birth, and a bare year of birth whose
 * 18th birthday may not have happened yet this year. Callers
 * fail closed on null, selling stays gated until age is proven. */
export function isAdult(
  dobRaw: string | undefined,
  yearOfBirthRaw: string | undefined,
  now: Date = new Date()
): boolean | null {
  const dob = parseDob(dobRaw);
  if (dob) {
    const eighteenth = new Date(
      Date.UTC(dob.getUTCFullYear() + 18, dob.getUTCMonth(), dob.getUTCDate())
    );
    return now.getTime() >= eighteenth.getTime();
  }
  const yob = Number((yearOfBirthRaw ?? "").trim());
  if (Number.isInteger(yob) && yob > 1900 && yob <= now.getUTCFullYear()) {
    const yearDiff = now.getUTCFullYear() - yob;
    if (yearDiff > 18) return true;
    if (yearDiff < 18) return false;
    return null; // Turns 18 sometime this year; exact day unknown.
  }
  return null;
}

const OTP_THROTTLE_MS = 60_000;

/**
 * Non-reversible fingerprint of an Aadhaar number, used ONLY to detect the
 * same Aadhaar being verified on two different Trega accounts. The number
 * itself is never stored anywhere.
 *
 * HMAC with the KYC_SALT secret when set; falls back to a domain-separated
 * plain hash (with a loud warning) so verification keeps working if the
 * secret was never configured, dedupe still works, hashes are just weaker
 * against offline brute force.
 */
export function aadhaarFingerprint(aadhaar: string): string {
  const digits = aadhaar.trim();
  const salt = KYC_SALT.value();
  if (!salt) {
    logger.warn(
      "KYC_SALT secret is not set; Aadhaar dedupe hashes are unsalted. " +
        "Run: firebase functions:secrets:set KYC_SALT"
    );
    return createHash("sha256").update(`trega-aadhaar:${digits}`).digest("hex");
  }
  return createHmac("sha256", salt).update(digits).digest("hex");
}

export async function requestAadhaarOtpHandler(
  uid: string,
  aadhaarNumber: string
): Promise<{ refId: string }> {
  assertValidAadhaar(aadhaarNumber);
  const db = admin.firestore();
  const kycRef = db.collection("kycVerifications").doc(uid);

  // Lightweight throttle: one OTP request per minute per user.
  const snap = await kycRef.get();
  const last = snap.data()?.requestedAt?.toMillis?.() as number | undefined;
  if (last && Date.now() - last < OTP_THROTTLE_MS) {
    throw new HttpsError(
      "resource-exhausted",
      "Please wait a minute before requesting another OTP."
    );
  }

  // Ban enforcement: a banned account, or a phone number tied to an
  // active ban, never gets a fresh KYC OTP. Checked before the
  // provider call so a ban also stops OTP spend. The phone comes
  // from the verified Auth record, falling back to the user doc.
  const userSnap = await db.collection("users").doc(uid).get();
  if (userSnap.data()?.banned === true) {
    throw new HttpsError("permission-denied", BANNED_MESSAGE);
  }
  let phone: string | undefined;
  try {
    phone = (await admin.auth().getUser(uid)).phoneNumber ?? undefined;
  } catch {
    phone = undefined;
  }
  phone = phone ?? (userSnap.data()?.phone as string | undefined);
  if (phone && (await hasActiveBanByPhoneHash(db, phoneHashFor(phone)))) {
    throw new HttpsError("permission-denied", BANNED_MESSAGE);
  }

  const out = await bulkpePost("/client/verifyAadhar", {
    aadhaar: aadhaarNumber.trim(),
  });
  const refId = out.data?.ref_id;
  if (!out.status || !refId) {
    throw new HttpsError(
      "failed-precondition",
      out.message || "Could not initiate Aadhaar verification."
    );
  }

  await kycRef.set(
    {
      refId,
      status: "otp_sent",
      requestedAt: admin.firestore.FieldValue.serverTimestamp(),
      // The app gates the Aadhaar field behind an explicit consent
      // checkbox, so reaching this call means consent was given.
      consentAt: admin.firestore.FieldValue.serverTimestamp(),
      // Fingerprint (salted hash, never the number) so verify time can
      // reject the same Aadhaar on a second account.
      aadhaarFingerprint: aadhaarFingerprint(aadhaarNumber),
    },
    { merge: true }
  );
  await db
    .collection("users")
    .doc(uid)
    .set({ kycStatus: "pending" satisfies KycStatus }, { merge: true });

  // refId is an opaque provider reference, safe to return to the client.
  return { refId };
}

export async function verifyAadhaarOtpHandler(
  uid: string,
  refId: string,
  otp: string
): Promise<{ verified: boolean; name: string }> {
  const refIdText = assertText(refId, "verification reference", 1, 128);
  if (typeof otp !== "string" || !/^\d{4,8}$/.test(otp.trim())) {
    throw new HttpsError("invalid-argument", "Enter the OTP you received.");
  }

  // Ban enforcement by Aadhaar fingerprint, before the provider call:
  // an Aadhaar tied to an active ban must not verify a fresh account.
  // The fingerprint was stored (salted hash, never the number) when
  // the OTP was requested.
  const dbEarly = admin.firestore();
  const earlyKycSnap = await dbEarly.collection("kycVerifications").doc(uid).get();
  const earlyFingerprint = earlyKycSnap.data()?.aadhaarFingerprint as
    | string
    | undefined;
  const earlyUserSnap = await dbEarly.collection("users").doc(uid).get();
  if (earlyUserSnap.data()?.banned === true) {
    throw new HttpsError("permission-denied", BANNED_MESSAGE);
  }
  if (
    earlyFingerprint &&
    (await hasActiveBanByFingerprint(dbEarly, earlyFingerprint))
  ) {
    throw new HttpsError("permission-denied", BANNED_MESSAGE);
  }

  const out = await bulkpePost("/client/verifyAadharOtp", {
    ref_id: refIdText,
    otp: otp.trim(),
  });

  const data = out.data;
  if (!out.status || data?.status !== "VALID") {
    await admin
      .firestore()
      .collection("kycVerifications")
      .doc(uid)
      .set(
        {
          status: "failed",
          failedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    throw new HttpsError(
      "failed-precondition",
      "OTP verification failed. Check the code and try again."
    );
  }

  // ── Duplicate-KYC guard ──────────────────────────────────────────
  // The same Aadhaar must never verify two different Trega accounts.
  // The fingerprint was stored (salted hash, never the number) when the OTP
  // was requested. Claim it in a transaction so two simultaneous
  // verifications with the same Aadhaar can't both succeed; the loser gets
  // a clear "already verified on another account" error.
  // NOTE: the check runs at VERIFY time (not OTP-request time) so typing an
  // Aadhaar number alone can't be used to probe whether it's taken, you
  // need the OTP from the Aadhaar-linked mobile too.
  const db = admin.firestore();
  const kycRef = db.collection("kycVerifications").doc(uid);
  const pendingSnap = await kycRef.get();
  const fingerprint = pendingSnap.data()?.aadhaarFingerprint as string | undefined;
  if (!fingerprint) {
    // Legacy in-flight verification from before fingerprints existed.
    logger.warn("verifyAadhaarOtp: no aadhaarFingerprint on pending KYC doc", { uid });
  }

  // ── 18-plus gate, computed before anything is stored ─────────
  // The provider returns a date of birth; it is used here, in
  // memory only, to prove the seller is 18 or older, and is then
  // discarded. Only the boolean verdict is persisted
  // (`ageVerified`). An under-18 result (or an age the response
  // cannot prove) fails verification: the refusal outcome is
  // recorded, the Aadhaar fingerprint is NOT claimed, and no
  // demographic field is written.
  const adult = isAdult(data?.dob, data?.year_of_birth);
  if (adult !== true) {
    await db
      .collection("kycVerifications")
      .doc(uid)
      .set(
        {
          status: "failed",
          failureReason: adult === false ? "under_18" : "age_unproven",
          failedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    await db
      .collection("users")
      .doc(uid)
      .set({ kycStatus: "rejected" satisfies KycStatus }, { merge: true });
    throw new HttpsError(
      "failed-precondition",
      adult === false
        ? "Selling on Trega requires you to be 18 or older. " +
            "This Aadhaar shows an age under 18, so seller " +
            "verification cannot be completed. You can still " +
            "browse and buy on Trega."
        : "We could not confirm from this verification that you " +
            "are 18 or older, which selling on Trega requires. " +
            "Please try again, or contact support if this keeps " +
            "happening."
    );
  }

  // Store only what verification needs: the name (display and
  // legal record), the status, the consent time recorded at OTP
  // request, the Aadhaar fingerprint (already on the doc), and
  // the age verdict. Date of birth, gender, care-of and address
  // are never persisted; the deletes below also strip them from
  // docs written before minimization, whenever a user verifies
  // again. Never persist photo_link / xml blobs.
  await db.runTransaction(async (tx) => {
    if (fingerprint) {
      const idxRef = db.collection("aadhaarIndex").doc(fingerprint);
      const idxSnap = await tx.get(idxRef);
      const ownerUid = idxSnap.data()?.uid as string | undefined;
      if (idxSnap.exists && ownerUid !== uid) {
        throw new HttpsError(
          "already-exists",
          "This Aadhaar number is already verified on another Trega account. " +
            "Each Aadhaar number can verify only one account."
        );
      }
      tx.set(
        idxRef,
        {
          uid,
          verifiedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }
    tx.set(
      kycRef,
      {
        status: "verified",
        failureReason: admin.firestore.FieldValue.delete(),
        refId: refIdText,
        name: data?.name ?? null,
        ageVerified: true,
        dob: admin.firestore.FieldValue.delete(),
        gender: admin.firestore.FieldValue.delete(),
        careOf: admin.firestore.FieldValue.delete(),
        address: admin.firestore.FieldValue.delete(),
        yearOfBirth: admin.firestore.FieldValue.delete(),
        verifiedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
    tx.set(
      db.collection("users").doc(uid),
      {
        kycStatus: "verified" satisfies KycStatus,
        kycName: data?.name ?? null,
        kycAgeVerified: true,
        kycDob: admin.firestore.FieldValue.delete(),
      },
      { merge: true }
    );
  });

  return { verified: true, name: data?.name ?? "" };
}
