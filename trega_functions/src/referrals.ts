import * as admin from "firebase-admin";
import { randomInt } from "crypto";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import { assertDocId, assertText } from "./validate";
import { queueNotification, NotificationType } from "./notify";
import { phoneHashFor, readFeatureFlags } from "./safety";

/**
 * Referral program with direct UPI payouts (no Trega credit, no
 * wallet). Both the referrer and the invited user get Rs 100 by
 * UPI after the invited user's first qualifying order fully
 * clears: settlement eligible or paid (delivered, the 72 hour
 * support window closed, no open dispute), agreed price at least
 * Rs 500, and not dispute-refunded.
 *
 * Data:
 * - users/{uid}.referralCode / referredBy / referredAt:
 *   server-written only (rules reject client writes).
 * - referralCodes/{code}: {uid, createdAt}. The claim doc that
 *   makes codes unique; claimed in a transaction.
 * - referrals/{inviteeUid}: {referrerUid, inviteeUid, code,
 *   status: attributed | ordered | rewarded |
 *   rewarded_invitee_only | blocked, blockReason?, fraudFlags[],
 *   qualifyingOrderId?, inviteePhoneHash, createdAt, rewardedAt?}.
 *   The doc id is the invitee uid, which enforces one reward per
 *   invited account structurally. rewarded_invitee_only means the
 *   invitee earned their Rs 100 but the referrer had already hit
 *   the reward cap, so no referrer payout was created.
 * - referralPayouts/{payoutId}: {uid, referralId, orderId, role:
 *   referrer | invitee, amount: 100, upiId, status:
 *   pending_details | ready | paid | rejected, rejectReason,
 *   fraudFlags[], createdAt, readyAt?, paidAt?, utr?}. Payout ids
 *   are {inviteeUid}_referrer and {inviteeUid}_invitee, so the
 *   reward sweep is idempotent.
 *
 * Anti-abuse:
 * - Attribution only inside the first 7 days of the account, only
 *   when referredBy is unset. It is never changeable.
 * - Self-referral is refused when the code belongs to the caller,
 *   when both accounts share a phone hash (sha256 of the E.164
 *   number with the "trega-phone:" prefix, the same hash bans
 *   use), or when both accounts carry the same Aadhaar
 *   fingerprint in kycVerifications. The fingerprint and phone
 *   checks run again in the reward sweep, because an invitee may
 *   complete KYC after attributing.
 * - One reward per invited identity: if another invitee account
 *   with the same phone hash was already rewarded, the referral is
 *   blocked with blockReason duplicate_identity.
 * - Duplicate UPI: a UPI ID that another user already has on a
 *   ready or paid payout never auto-readies a second payout. The
 *   payout stays pending_details with fraudFlags
 *   ["duplicate_upi"] for admin review. The admin may still mark
 *   it paid after review (the flag stays visible) or reject it.
 * - Banned accounts earn nothing: attribution refuses a banned
 *   caller or referrer, and the sweep blocks referrals where
 *   either side is banned.
 * - Flag referralProgram (config/app flags, default true): when
 *   off, codes still attribute but the sweep creates no payouts.
 * - Referrer cap: a referrer earns for at most
 *   flags.referralRewardCap invited users (default 10, so at most
 *   Rs 1,000). users.referralRewardsEarned is incremented in the
 *   same transaction that creates the referrer payout. The 11th
 *   qualifying invite still pays the invitee their own Rs 100
 *   (the invitee side is never capped by the referrer cap) and
 *   marks the referral rewarded_invitee_only. Blocked
 *   duplicate-identity attempts never consume a cap slot and
 *   carry fraudFlags on the referral for admin review.
 *
 * Payout timing copy is "paid after admin verification"; the
 * transfer itself is a manual UPI payment by the team, recorded
 * with its UTR through markReferralPayoutPaid.
 */

export const REFERRAL_REWARD_INR = 100;
export const REFERRAL_MIN_ORDER_INR = 500;
const ATTRIBUTION_WINDOW_MS = 7 * 24 * 60 * 60 * 1000;
const CODE_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789";
const CODE_LENGTH = 8;
const CODE_RE = /^[A-Z0-9]{8}$/;
/** Loose UPI shape: name@bank. Deliberately permissive; the admin
 * verifies before paying, and a wrong ID fails at the bank, not
 * here. */
const UPI_RE = /^[a-zA-Z0-9._-]{2,}@[a-zA-Z]{2,}$/;

function generateCode(): string {
  let code = "";
  for (let i = 0; i < CODE_LENGTH; i++) {
    code += CODE_ALPHABET[randomInt(CODE_ALPHABET.length)];
  }
  return code;
}

function normalizeCode(v: unknown): string {
  if (typeof v !== "string") {
    throw new HttpsError("invalid-argument", "Enter a valid referral code.");
  }
  const code = v.trim().toUpperCase();
  if (!CODE_RE.test(code)) {
    throw new HttpsError("invalid-argument", "Enter a valid referral code.");
  }
  return code;
}

/** Normalizes and validates a UPI ID. Stored lowercased so the
 * duplicate-UPI comparison is case-insensitive. */
export function normalizeUpiId(v: unknown): string {
  if (typeof v !== "string") {
    throw new HttpsError("invalid-argument", "Enter a valid UPI ID.");
  }
  const upiId = v.trim().toLowerCase();
  if (!UPI_RE.test(upiId)) {
    throw new HttpsError(
      "invalid-argument",
      "Enter a valid UPI ID, like yourname@okbank."
    );
  }
  return upiId;
}

/** The account's phone number: the verified Auth record first, the
 * user doc copy as fallback (same pattern as kyc.ts). */
async function phoneOf(
  uid: string,
  user: admin.firestore.DocumentData | undefined
): Promise<string | null> {
  try {
    const authPhone = (await admin.auth().getUser(uid)).phoneNumber;
    if (authPhone) return authPhone;
  } catch {
    // Fall through to the user doc copy.
  }
  return typeof user?.phone === "string" ? user.phone : null;
}

async function phoneHashOf(
  uid: string,
  user: admin.firestore.DocumentData | undefined
): Promise<string | null> {
  const phone = await phoneOf(uid, user);
  return phone ? phoneHashFor(phone) : null;
}

async function fingerprintOf(
  db: admin.firestore.Firestore,
  uid: string
): Promise<string | null> {
  const snap = await db.collection("kycVerifications").doc(uid).get();
  const fp = snap.data()?.aadhaarFingerprint;
  return typeof fp === "string" && fp !== "" ? fp : null;
}

/** Account creation time: the user doc createdAt, falling back to
 * the Auth record. Returns 0 when neither exists. */
async function accountCreatedMs(
  uid: string,
  user: admin.firestore.DocumentData | undefined
): Promise<number> {
  const fromDoc =
    (user?.createdAt as admin.firestore.Timestamp | undefined)
      ?.toMillis?.() ?? 0;
  if (fromDoc > 0) return fromDoc;
  try {
    const creation = (await admin.auth().getUser(uid)).metadata.creationTime;
    const ms = creation ? Date.parse(creation) : 0;
    return Number.isFinite(ms) ? ms : 0;
  } catch {
    return 0;
  }
}

/**
 * Returns the caller's referral code, generating and claiming one
 * lazily on first call. The claim runs in a transaction against
 * referralCodes/{code}, so two users can never hold the same code.
 * Also returns simple counts for the profile referral screen.
 */
export async function getReferralInfoHandler(uid: string): Promise<{
  code: string;
  programActive: boolean;
  invitedCount: number;
  rewardedCount: number;
  referredBy: string | null;
  referralRewardsEarned: number;
  referralRewardCap: number;
  referralCapReached: boolean;
}> {
  const db = admin.firestore();
  const userRef = db.collection("users").doc(uid);
  let code = "";
  for (let attempt = 0; attempt < 8 && !code; attempt++) {
    const candidate = generateCode();
    code = await db.runTransaction(async (tx) => {
      // All reads before all writes.
      const userSnap = await tx.get(userRef);
      if (!userSnap.exists) {
        throw new HttpsError("not-found", "Account not found.");
      }
      const existing = userSnap.data()?.referralCode;
      if (typeof existing === "string" && existing !== "") return existing;
      const codeRef = db.collection("referralCodes").doc(candidate);
      const codeSnap = await tx.get(codeRef);
      if (codeSnap.exists) return "";
      tx.set(codeRef, {
        uid,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      tx.update(userRef, { referralCode: candidate });
      return candidate;
    });
  }
  if (!code) {
    throw new HttpsError(
      "internal",
      "Could not create a referral code. Please try again."
    );
  }

  const [flags, userSnap, referralsSnap] = await Promise.all([
    readFeatureFlags(db),
    userRef.get(),
    db.collection("referrals").where("referrerUid", "==", uid).limit(200).get(),
  ]);
  let rewardedCount = 0;
  for (const doc of referralsSnap.docs) {
    if (doc.data().status === "rewarded") rewardedCount++;
  }
  const referredBy = userSnap.data()?.referredBy;
  const storedEarned = userSnap.data()?.referralRewardsEarned;
  const referralRewardsEarned =
    typeof storedEarned === "number" ? storedEarned : rewardedCount;
  return {
    code,
    programActive: flags.referralProgram,
    invitedCount: referralsSnap.size,
    rewardedCount,
    referredBy: typeof referredBy === "string" ? referredBy : null,
    referralRewardsEarned,
    referralRewardCap: flags.referralRewardCap,
    referralCapReached: referralRewardsEarned >= flags.referralRewardCap,
  };
}

/**
 * Attributes the caller to a referrer. First-login window only:
 * referredBy must be unset and the account at most 7 days old.
 * Refuses self-referral (same account, same phone hash, same
 * Aadhaar fingerprint), unknown codes, and banned accounts on
 * either side. A phone identity that already earned a reward on
 * another account is recorded as blocked (duplicate_identity).
 */
export async function attributeReferralHandler(
  uid: string,
  input: { code?: string }
): Promise<{ attributed: boolean; blocked?: boolean }> {
  const code = normalizeCode(input.code);
  const db = admin.firestore();
  const userRef = db.collection("users").doc(uid);
  const referralRef = db.collection("referrals").doc(uid);

  const [userSnap, codeSnap, existingSnap] = await Promise.all([
    userRef.get(),
    db.collection("referralCodes").doc(code).get(),
    referralRef.get(),
  ]);
  const user = userSnap.data();
  if (!userSnap.exists || !user) {
    throw new HttpsError("not-found", "Account not found.");
  }
  if (typeof user.referredBy === "string" && user.referredBy !== "") {
    throw new HttpsError(
      "failed-precondition",
      "A referral code is already applied to this account."
    );
  }
  if (existingSnap.exists) {
    throw new HttpsError(
      "failed-precondition",
      "A referral code is already applied to this account."
    );
  }
  const createdMs = await accountCreatedMs(uid, user);
  if (createdMs > 0 && Date.now() - createdMs > ATTRIBUTION_WINDOW_MS) {
    throw new HttpsError(
      "failed-precondition",
      "Referral codes can only be applied in the first 7 days after signup."
    );
  }
  if (!codeSnap.exists) {
    throw new HttpsError("not-found", "This referral code is not valid.");
  }
  const referrerUid = codeSnap.data()?.uid as string | undefined;
  if (!referrerUid) {
    throw new HttpsError("not-found", "This referral code is not valid.");
  }
  if (referrerUid === uid) {
    throw new HttpsError(
      "invalid-argument",
      "You cannot use your own referral code."
    );
  }
  if (user.banned === true) {
    throw new HttpsError(
      "permission-denied",
      "Referrals are not available for this account."
    );
  }
  const referrerSnap = await db.collection("users").doc(referrerUid).get();
  const referrer = referrerSnap.data();
  if (!referrerSnap.exists || !referrer) {
    throw new HttpsError("not-found", "This referral code is not valid.");
  }
  if (referrer.banned === true) {
    throw new HttpsError(
      "permission-denied",
      "Referrals are not available for this code."
    );
  }

  // Self-referral across accounts: same phone identity or same
  // Aadhaar fingerprint on both sides.
  const [callerHash, referrerHash, callerFp, referrerFp] = await Promise.all([
    phoneHashOf(uid, user),
    phoneHashOf(referrerUid, referrer),
    fingerprintOf(db, uid),
    fingerprintOf(db, referrerUid),
  ]);
  if (callerHash && referrerHash && callerHash === referrerHash) {
    throw new HttpsError(
      "invalid-argument",
      "You cannot use your own referral code."
    );
  }
  if (callerFp && referrerFp && callerFp === referrerFp) {
    throw new HttpsError(
      "invalid-argument",
      "You cannot use your own referral code."
    );
  }

  // One reward per invited identity: this phone identity already
  // earned a reward on a different account.
  if (callerHash) {
    const sameIdentity = await db
      .collection("referrals")
      .where("inviteePhoneHash", "==", callerHash)
      .limit(5)
      .get();
    const alreadyRewarded = sameIdentity.docs.some(
      (d) => d.id !== uid && d.data().status === "rewarded"
    );
    if (alreadyRewarded) {
      const batch = db.batch();
      batch.set(referralRef, {
        referrerUid,
        inviteeUid: uid,
        code,
        status: "blocked",
        blockReason: "duplicate_identity",
        fraudFlags: ["duplicate_identity"],
        inviteePhoneHash: callerHash,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      batch.update(userRef, {
        referredBy: referrerUid,
        referredAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      await batch.commit();
      return { attributed: false, blocked: true };
    }
  }

  await db.runTransaction(async (tx) => {
    // All reads before all writes; re-check inside the transaction
    // so a double submit cannot attribute twice.
    const freshUser = await tx.get(userRef);
    const freshReferral = await tx.get(referralRef);
    if (!freshUser.exists) {
      throw new HttpsError("not-found", "Account not found.");
    }
    if (freshReferral.exists) {
      throw new HttpsError(
        "failed-precondition",
        "A referral code is already applied to this account."
      );
    }
    const referredBy = freshUser.data()?.referredBy;
    if (typeof referredBy === "string" && referredBy !== "") {
      throw new HttpsError(
        "failed-precondition",
        "A referral code is already applied to this account."
      );
    }
    tx.set(referralRef, {
      referrerUid,
      inviteeUid: uid,
      code,
      status: "attributed",
      fraudFlags: [],
      inviteePhoneHash: callerHash,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    tx.update(userRef, {
      referredBy: referrerUid,
      referredAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  });
  return { attributed: true };
}

/** True when another user already holds this UPI ID on a ready or
 * paid payout. Single-field query on upiId, status filtered in
 * code. */
async function hasDuplicateUpi(
  db: admin.firestore.Firestore,
  uid: string,
  upiId: string
): Promise<boolean> {
  const snap = await db
    .collection("referralPayouts")
    .where("upiId", "==", upiId)
    .limit(10)
    .get();
  return snap.docs.some((d) => {
    const p = d.data();
    return p.uid !== uid && (p.status === "ready" || p.status === "paid");
  });
}

interface PayoutSeed {
  uid: string;
  role: "referrer" | "invitee";
  upiId: string | null;
  status: "pending_details" | "ready";
  fraudFlags: string[];
}

/** Builds the initial payout state for one side of a reward,
 * reusing the saved payout UPI (users/{uid}/private/payout) when
 * present and clean. */
async function payoutSeedFor(
  db: admin.firestore.Firestore,
  uid: string,
  role: "referrer" | "invitee"
): Promise<PayoutSeed> {
  const payoutSnap = await db
    .collection("users")
    .doc(uid)
    .collection("private")
    .doc("payout")
    .get();
  const saved = payoutSnap.data()?.upiId;
  if (typeof saved !== "string" || saved.trim() === "") {
    return { uid, role, upiId: null, status: "pending_details", fraudFlags: [] };
  }
  let upiId: string;
  try {
    upiId = normalizeUpiId(saved);
  } catch {
    return { uid, role, upiId: null, status: "pending_details", fraudFlags: [] };
  }
  if (await hasDuplicateUpi(db, uid, upiId)) {
    return {
      uid,
      role,
      upiId,
      status: "pending_details",
      fraudFlags: ["duplicate_upi"],
    };
  }
  return { uid, role, upiId, status: "ready", fraudFlags: [] };
}

function rewardNotificationBody(seed: PayoutSeed): string {
  return seed.status === "ready"
    ? "Your Rs 100 referral reward is ready. It will be paid to your UPI after admin verification."
    : "You earned a Rs 100 referral reward. Add your UPI ID to receive your Rs 100.";
}

/**
 * Hourly reward sweep. Scans referrals in attributed or ordered
 * state (bounded), re-checks bans and identity matches, and
 * rewards the first qualifying order: agreed price at least
 * Rs 500, settlement eligible or paid, not dispute-refunded. A
 * paid order that has not cleared yet moves the referral to
 * ordered. Idempotent: payout ids are deterministic and the
 * referral status flip happens in the same transaction.
 */
export async function processReferralRewardsHandler(): Promise<{
  rewarded: number;
  ordered: number;
  blocked: number;
  capped: number;
  skipped: boolean;
}> {
  const db = admin.firestore();
  const flags = await readFeatureFlags(db);
  if (!flags.referralProgram) {
    return { rewarded: 0, ordered: 0, blocked: 0, capped: 0, skipped: true };
  }
  const rewardCap = flags.referralRewardCap;

  const referralsSnap = await db
    .collection("referrals")
    .where("status", "in", ["attributed", "ordered"])
    .limit(200)
    .get();
  let rewarded = 0;
  let ordered = 0;
  let blocked = 0;
  let capped = 0;

  for (const referralDoc of referralsSnap.docs) {
    const referral = referralDoc.data();
    const inviteeUid = referralDoc.id;
    const referrerUid = referral.referrerUid as string | undefined;
    if (!referrerUid) continue;
    // Account deletion anonymizes the referrer link instead of
    // deleting the invitee record. A deleted referrer earns
    // nothing, but the invitee side of the reward still pays.
    const referrerDeleted = referrerUid === "deleted-user";

    const [inviteeSnap, referrerSnap] = await Promise.all([
      db.collection("users").doc(inviteeUid).get(),
      referrerDeleted
        ? Promise.resolve(null)
        : db.collection("users").doc(referrerUid).get(),
    ]);
    const invitee = inviteeSnap.data();
    const referrer = referrerSnap?.data();

    const blockWith = async (
      blockReason: string,
      fraudFlags: string[] = []
    ): Promise<void> => {
      await referralDoc.ref.update({
        status: "blocked",
        blockReason,
        fraudFlags,
        blockedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      blocked++;
    };

    if (!inviteeSnap.exists || (!referrerDeleted && !referrerSnap?.exists)) {
      await blockWith("account_missing");
      continue;
    }
    if (invitee?.banned === true || referrer?.banned === true) {
      await blockWith("banned");
      continue;
    }

    // Identity re-checks: KYC or a phone change after attribution
    // can reveal a self-referral that was invisible at signup.
    const [inviteeHash, referrerHash, inviteeFp, referrerFp] =
      await Promise.all([
        phoneHashOf(inviteeUid, invitee),
        phoneHashOf(referrerUid, referrer),
        fingerprintOf(db, inviteeUid),
        fingerprintOf(db, referrerUid),
      ]);
    if (
      (inviteeHash && referrerHash && inviteeHash === referrerHash) ||
      (inviteeFp && referrerFp && inviteeFp === referrerFp)
    ) {
      await blockWith("self_referral", ["self_referral"]);
      continue;
    }
    const identityHash =
      inviteeHash ??
      (typeof referral.inviteePhoneHash === "string"
        ? referral.inviteePhoneHash
        : null);
    if (identityHash) {
      const sameIdentity = await db
        .collection("referrals")
        .where("inviteePhoneHash", "==", identityHash)
        .limit(5)
        .get();
      const alreadyRewarded = sameIdentity.docs.some(
        (d) => d.id !== inviteeUid && d.data().status === "rewarded"
      );
      if (alreadyRewarded) {
        // Flagged for admin review; a blocked attempt never
        // consumes a referrer cap slot (no payout is created).
        await blockWith("duplicate_identity", ["duplicate_identity"]);
        continue;
      }
    }

    const ordersSnap = await db
      .collection("orders")
      .where("buyerId", "==", inviteeUid)
      .limit(50)
      .get();
    let qualifying: admin.firestore.QueryDocumentSnapshot | null = null;
    let qualifyingMs = Number.POSITIVE_INFINITY;
    let hasPaidOrder = false;
    for (const orderDoc of ordersSnap.docs) {
      const o = orderDoc.data();
      const amount = typeof o.amount === "number" ? o.amount : 0;
      if (amount < REFERRAL_MIN_ORDER_INR) continue;
      if (o.paymentStatus === "SUCCESS" && o.status !== "cancelled") {
        hasPaidOrder = true;
      }
      const cleared =
        o.settlementStatus === "eligible" || o.settlementStatus === "paid";
      const refunded =
        o.refundStatus === "refunded" || o.disputeStatus === "open";
      if (!cleared || refunded) continue;
      const createdMs =
        (o.createdAt as admin.firestore.Timestamp | undefined)
          ?.toMillis?.() ?? 0;
      if (createdMs < qualifyingMs) {
        qualifying = orderDoc;
        qualifyingMs = createdMs;
      }
    }

    if (!qualifying) {
      if (hasPaidOrder && referral.status === "attributed") {
        await referralDoc.ref.update({ status: "ordered" });
        ordered++;
      }
      continue;
    }

    const orderId = qualifying.id;
    const [referrerSeed, inviteeSeed] = await Promise.all([
      referrerDeleted
        ? Promise.resolve(null)
        : payoutSeedFor(db, referrerUid, "referrer"),
      payoutSeedFor(db, inviteeUid, "invitee"),
    ]);

    let wasCapped = false;
    const didReward = await db.runTransaction(async (tx) => {
      // All reads before all writes. The referrer user doc is read
      // inside the transaction so the cap check and the counter
      // increment are atomic with the payout creation: two invites
      // qualifying in the same sweep cannot both take the last
      // cap slot.
      const fresh = await tx.get(referralDoc.ref);
      const status = fresh.data()?.status;
      if (status !== "attributed" && status !== "ordered") return false;
      const referrerRef = db.collection("users").doc(referrerUid);
      const referrerTxSnap = referrerDeleted
        ? null
        : await tx.get(referrerRef);
      const earnedRaw = referrerTxSnap?.data()?.referralRewardsEarned;
      const earned = typeof earnedRaw === "number" ? earnedRaw : 0;
      wasCapped = earned >= rewardCap;
      const seeds =
        wasCapped || !referrerSeed ? [inviteeSeed] : [referrerSeed, inviteeSeed];
      for (const seed of seeds) {
        const payoutRef = db
          .collection("referralPayouts")
          .doc(`${inviteeUid}_${seed.role}`);
        tx.set(payoutRef, {
          uid: seed.uid,
          referralId: inviteeUid,
          orderId,
          role: seed.role,
          amount: REFERRAL_REWARD_INR,
          upiId: seed.upiId,
          status: seed.status,
          rejectReason: null,
          fraudFlags: seed.fraudFlags,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
          ...(seed.status === "ready"
            ? { readyAt: admin.firestore.FieldValue.serverTimestamp() }
            : {}),
          paidAt: null,
          utr: null,
        });
        tx.set(
          db
            .collection("users")
            .doc(seed.uid)
            .collection("notifications")
            .doc(),
          {
            type: NotificationType.referralRewardReady,
            data: { payoutId: payoutRef.id },
            title: "Referral reward earned",
            body: rewardNotificationBody(seed),
            read: false,
            createdAt: admin.firestore.FieldValue.serverTimestamp(),
          }
        );
      }
      if (!wasCapped && referrerSeed) {
        // The cap counter moves in the same transaction as the
        // referrer payout, so the count can never drift from the
        // payouts actually created.
        tx.update(referrerRef, {
          referralRewardsEarned:
            admin.firestore.FieldValue.increment(1),
        });
      }
      tx.update(referralDoc.ref, {
        status:
          wasCapped || !referrerSeed ? "rewarded_invitee_only" : "rewarded",
        qualifyingOrderId: orderId,
        rewardedAt: admin.firestore.FieldValue.serverTimestamp(),
        ...(wasCapped ? { referrerCapped: true } : {}),
        ...(referrerDeleted ? { referrerDeleted: true } : {}),
      });
      return true;
    });
    if (didReward) {
      rewarded++;
      if (wasCapped) capped++;
    }
  }

  logger.info("processReferralRewards finished", {
    rewarded,
    ordered,
    blocked,
    capped,
  });
  return { rewarded, ordered, blocked, capped, skipped: false };
}

/**
 * The payout owner adds or changes their UPI ID. A UPI ID another
 * user already holds on a ready or paid payout is stored but held:
 * the payout stays pending_details with a duplicate_upi flag for
 * admin review. A clean ID readies the payout and clears the
 * flag. saveForReuse stores the ID on the private payout doc for
 * future rewards (the app shows the consent text).
 */
export async function submitPayoutUpiHandler(
  uid: string,
  input: { payoutId?: string; upiId?: string; saveForReuse?: boolean }
): Promise<{ status: string; flagged: boolean }> {
  const { payoutId } = input;
  assertDocId(payoutId, "payoutId");
  const upiId = normalizeUpiId(input.upiId);

  const db = admin.firestore();
  const payoutRef = db.collection("referralPayouts").doc(payoutId);
  const payoutSnap = await payoutRef.get();
  const payout = payoutSnap.data();
  if (!payoutSnap.exists || !payout) {
    throw new HttpsError("not-found", "Payout not found.");
  }
  if (payout.uid !== uid) {
    throw new HttpsError("permission-denied", "This payout is not yours.");
  }
  if (payout.status !== "pending_details" && payout.status !== "ready") {
    throw new HttpsError(
      "failed-precondition",
      "This payout can no longer be changed."
    );
  }

  const duplicate = await hasDuplicateUpi(db, uid, upiId);
  const batch = db.batch();
  if (duplicate) {
    batch.update(payoutRef, {
      upiId,
      status: "pending_details",
      fraudFlags: ["duplicate_upi"],
      upiUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  } else {
    batch.update(payoutRef, {
      upiId,
      status: "ready",
      fraudFlags: [],
      readyAt: admin.firestore.FieldValue.serverTimestamp(),
      upiUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  }
  if (input.saveForReuse === true) {
    batch.set(
      db.collection("users").doc(uid).collection("private").doc("payout"),
      {
        upiId,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
  }
  await batch.commit();
  return {
    status: duplicate ? "pending_details" : "ready",
    flagged: duplicate,
  };
}

/** Admin records a completed UPI transfer with its UTR. A payout
 * held by the duplicate_upi flag may be marked paid after review;
 * the flag stays on the doc as the audit trail. A payout with no
 * UPI ID cannot be paid. */
export async function markReferralPayoutPaidHandler(
  isAdmin: boolean,
  adminUid: string,
  input: { payoutId?: string; utr?: string }
): Promise<{ paid: true }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { payoutId } = input;
  assertDocId(payoutId, "payoutId");
  const utr = assertText(input.utr, "UTR", 1, 64);

  const db = admin.firestore();
  const payoutRef = db.collection("referralPayouts").doc(payoutId);
  const payoutSnap = await payoutRef.get();
  const payout = payoutSnap.data();
  if (!payoutSnap.exists || !payout) {
    throw new HttpsError("not-found", "Payout not found.");
  }
  if (payout.status === "paid") {
    throw new HttpsError("failed-precondition", "This payout is already paid.");
  }
  if (payout.status === "rejected") {
    throw new HttpsError("failed-precondition", "This payout was rejected.");
  }
  if (typeof payout.upiId !== "string" || payout.upiId === "") {
    throw new HttpsError(
      "failed-precondition",
      "This payout has no UPI ID yet."
    );
  }

  const batch = db.batch();
  batch.update(payoutRef, {
    status: "paid",
    utr,
    paidAt: admin.firestore.FieldValue.serverTimestamp(),
    paidBy: adminUid,
  });
  queueNotification(batch, payout.uid as string, {
    type: NotificationType.referralPayoutPaid,
    data: { payoutId },
    title: "Referral reward paid",
    body: `Your Rs ${REFERRAL_REWARD_INR} referral reward was sent to your UPI. Reference: ${utr}.`,
  });
  await batch.commit();
  return { paid: true as const };
}

/** Admin rejects a payout with a reason the user can see. Paid
 * payouts cannot be rejected. */
export async function rejectReferralPayoutHandler(
  isAdmin: boolean,
  adminUid: string,
  input: { payoutId?: string; reason?: string }
): Promise<{ rejected: true }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { payoutId } = input;
  assertDocId(payoutId, "payoutId");
  const reason = assertText(input.reason, "reason", 1, 300);

  const db = admin.firestore();
  const payoutRef = db.collection("referralPayouts").doc(payoutId);
  const payoutSnap = await payoutRef.get();
  const payout = payoutSnap.data();
  if (!payoutSnap.exists || !payout) {
    throw new HttpsError("not-found", "Payout not found.");
  }
  if (payout.status === "paid") {
    throw new HttpsError("failed-precondition", "This payout is already paid.");
  }
  if (payout.status === "rejected") {
    throw new HttpsError(
      "failed-precondition",
      "This payout was already rejected."
    );
  }

  const batch = db.batch();
  batch.update(payoutRef, {
    status: "rejected",
    rejectReason: reason,
    rejectedAt: admin.firestore.FieldValue.serverTimestamp(),
    rejectedBy: adminUid,
  });
  queueNotification(batch, payout.uid as string, {
    type: NotificationType.referralPayoutRejected,
    data: { payoutId },
    title: "Referral reward not approved",
    body: `Your Rs ${REFERRAL_REWARD_INR} referral reward was not approved: ${reason}`,
  });
  await batch.commit();
  return { rejected: true as const };
}
