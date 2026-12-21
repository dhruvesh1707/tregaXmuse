import * as admin from "firebase-admin";
import { createHash } from "crypto";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import { minListPrice, readFeeConfig } from "./payments";
import { NotificationType } from "./notify";
import {
  contentFilterSellerMessage,
  scanListingText,
} from "./contentFilter";

/**
 * Listing safety checks, category price stats, and ban lookups.
 *
 * Publish sequence (verified against the app in main_ref): the sell
 * flow creates the listing doc first with status draft and an empty
 * photos array, because Storage rules need the listing to exist before
 * media can upload under listingMedia/{listingId}/. Media URLs and the
 * private details doc (pickup address, serial) land afterwards, in
 * parallel. So onListingCreate cannot see photos, hashes, video or the
 * serial. The checks therefore run from the update triggers once the
 * media is attached, guarded by checksDoneAt so they run exactly once:
 *
 * - onListingCreate: price floor and banned-seller fast rejects; runs
 *   the checks at once only if the create payload already carries the
 *   media (a future client could).
 * - onListingUpdate: runs the checks when a draft first has photos
 *   plus a video or photo hashes attached.
 * - onListingPrivateDetailsWrite: the private doc lands in parallel
 *   with the media update, so whichever arrives second re-attempts the
 *   checks. Without this, a media update that beats the private write
 *   would defer forever, because subcollection writes never fire the
 *   parent document trigger.
 * - sweepStaleDrafts (hourly): drafts older than 30 minutes that still
 *   have photos but no checks (for example a listing published from an
 *   older app build that writes photos only) get checked with force,
 *   so they land in pending with a missing_video flag instead of
 *   hanging in draft forever.
 *
 * Routing flags send the listing to pending for admin review. The
 * location_unverified flag is visibility only and never routes alone.
 */

export type ReviewFlag =
  | "duplicate_photo"
  | "duplicate_serial"
  | "new_seller_high_value"
  | "price_below_market"
  | "missing_video"
  | "content_filter"
  | "location_unverified";

const ROUTING_FLAGS: ReadonlySet<ReviewFlag> = new Set([
  "duplicate_photo",
  "duplicate_serial",
  "new_seller_high_value",
  "price_below_market",
  "missing_video",
  "content_filter",
]);

/** New sellers (no completed sale yet) may hold at most this many
 * live plus pending listings. */
const NEW_SELLER_ACTIVE_LIMIT = 3;
/** New seller listings above this price go to admin review. */
const NEW_SELLER_HIGH_VALUE_INR = 20000;
/** Duplicate photo threshold: Hamming distance at or below this many
 * bits out of 64 counts as the same photo. */
const PHOTO_MATCH_MAX_DISTANCE = 6;
/** Bounded scan window for the duplicate photo comparison. */
const PHOTO_SCAN_LIMIT = 500;
/** Price sanity needs at least this many live samples in a category. */
export const PRICE_SANITY_MIN_SAMPLES = 8;
/** Below this fraction of the category median, a price is suspicious. */
export const PRICE_SANITY_FRACTION = 0.3;
/** Bounded scan window for category stats recomputes. */
const CATEGORY_STATS_SCAN_LIMIT = 200;

export interface FeatureFlags {
  videoRequired: boolean;
  savedSearchAlerts: boolean;
  ratingsEnabled: boolean;
  referralProgram: boolean;
  /** Max Rs 100 rewards one referrer can earn (default 10). */
  referralRewardCap: number;
}

/**
 * Feature flags from config/app.flags, the rollback switches for
 * this build. One doc get per handler run; an absent doc, absent
 * flags map or absent key falls back to the defaults (video
 * required, alerts and ratings on), so a missing config can never
 * silently disable a safety check.
 */
export async function readFeatureFlags(
  db: admin.firestore.Firestore
): Promise<FeatureFlags> {
  const defaults: FeatureFlags = {
    videoRequired: true,
    savedSearchAlerts: true,
    ratingsEnabled: true,
    referralProgram: true,
    referralRewardCap: 10,
  };
  try {
    const snap = await db.collection("config").doc("app").get();
    const flags = snap.data()?.flags as Record<string, unknown> | undefined;
    if (!flags) return defaults;
    return {
      videoRequired:
        typeof flags.videoRequired === "boolean"
          ? flags.videoRequired
          : defaults.videoRequired,
      savedSearchAlerts:
        typeof flags.savedSearchAlerts === "boolean"
          ? flags.savedSearchAlerts
          : defaults.savedSearchAlerts,
      ratingsEnabled:
        typeof flags.ratingsEnabled === "boolean"
          ? flags.ratingsEnabled
          : defaults.ratingsEnabled,
      referralProgram:
        typeof flags.referralProgram === "boolean"
          ? flags.referralProgram
          : defaults.referralProgram,
      referralRewardCap:
        typeof flags.referralRewardCap === "number" &&
        Number.isFinite(flags.referralRewardCap) &&
        flags.referralRewardCap >= 0
          ? Math.floor(flags.referralRewardCap)
          : defaults.referralRewardCap,
    };
  } catch (e) {
    logger.warn("readFeatureFlags failed, using defaults", {
      error: String(e),
    });
    return defaults;
  }
}

function formatINR(amount: number): string {
  return `₹${Math.round(amount).toLocaleString("en-IN")}`;
}

function asStringArray(v: unknown): string[] {
  if (!Array.isArray(v)) return [];
  return v.filter((x): x is string => typeof x === "string");
}

/** True when the listing carries the media the checks need: at least
 * one photo, plus a video or the client computed photo hashes. The
 * hashes ride in the same media update as the video fields, so either
 * one marks the publish media step as done. A listing with photos but
 * neither is mid-publish (or from an older app build); the stale
 * draft sweep handles the older-build case with force. */
export function listingMediaReady(
  data: admin.firestore.DocumentData | undefined
): boolean {
  if (!data) return false;
  const photos = asStringArray(data.photos);
  if (photos.length === 0) return false;
  const videoUrl = typeof data.videoUrl === "string" ? data.videoUrl : "";
  const hashes = asStringArray(data.photoHashes);
  return videoUrl.trim() !== "" || hashes.length > 0;
}

// ------------------------------------------------------------- bans ------

/** Normalizes a phone number to E.164 for hashing, so the same
 * person hashes identically no matter which copy of their number
 * a caller read:
 *
 * - Firebase Auth numbers are already E.164 (`+919876543210`,
 *   `+16505550123` for a review test number): kept as-is.
 * - Legacy user docs written by older app builds store Indian
 *   numbers as bare 10 digits (`9876543210`): mapped to `+91...`,
 *   the only country those builds could produce. Newer builds
 *   store full E.164 for every country.
 * - `91` plus 10 digits without the plus, and a trunk-`0` Indian
 *   number, map to the same `+91...` form.
 *
 * Anything else keeps its digits behind a plus. The result is
 * what `phoneHashFor` hashes for bans and referral self-checks,
 * so Auth-sourced and doc-sourced copies now agree for Indian
 * and non-Indian numbers alike. */
export function normalizePhone(phone: string): string {
  const trimmed = phone.trim();
  const digits = trimmed.replace(/\D/g, "");
  if (trimmed.startsWith("+")) return `+${digits}`;
  if (digits.length === 10) return `+91${digits}`;
  if (digits.length === 12 && digits.startsWith("91")) return `+${digits}`;
  if (digits.length === 11 && digits.startsWith("0")) {
    return `+91${digits.slice(1)}`;
  }
  return `+${digits}`;
}

/** One-way phone identifier stored on bannedIdentities. The prefix
 * domain-separates it from every other hash in the system. */
export function phoneHashFor(phone: string): string {
  return createHash("sha256")
    .update(`trega-phone:${normalizePhone(phone)}`)
    .digest("hex");
}

async function hasActiveBan(
  db: admin.firestore.Firestore,
  field: "phoneHash" | "aadhaarFingerprint",
  value: string
): Promise<boolean> {
  const snap = await db
    .collection("bannedIdentities")
    .where(field, "==", value)
    .limit(5)
    .get();
  return snap.docs.some((d) => d.data().active === true);
}

export function hasActiveBanByPhoneHash(
  db: admin.firestore.Firestore,
  phoneHash: string
): Promise<boolean> {
  return hasActiveBan(db, "phoneHash", phoneHash);
}

export function hasActiveBanByFingerprint(
  db: admin.firestore.Firestore,
  fingerprint: string
): Promise<boolean> {
  return hasActiveBan(db, "aadhaarFingerprint", fingerprint);
}

export const BANNED_MESSAGE =
  "This account is banned from Trega. Write to contact@trega.in if you believe this is a mistake.";

/** Refuses a banned caller. Used by the bid callables; KYC has its own
 * identity-based checks in kyc.ts. */
export async function assertCallerNotBanned(
  db: admin.firestore.Firestore,
  uid: string
): Promise<void> {
  const snap = await db.collection("users").doc(uid).get();
  if (snap.data()?.banned === true) {
    throw new HttpsError("permission-denied", BANNED_MESSAGE);
  }
}

// ---------------------------------------------------------- serials ------

const SERIAL_RE = /^[A-Za-z0-9-]{5,30}$/;

/** Canonical serial form for indexing: uppercase, spaces and dashes
 * removed, so "ab-123 cd" and "AB123CD" collide as they should. */
export function normalizeSerial(serial: string): string {
  return serial.trim().toUpperCase().replace(/[\s-]/g, "");
}

/** Returns the normalized serial when the raw value is well formed,
 * else null. Format: 5 to 30 chars, letters, digits and dashes (the
 * app validates IMEI with Luhn on top of this for phones). */
export function validSerial(serial: unknown): string | null {
  if (typeof serial !== "string") return null;
  const trimmed = serial.trim();
  if (!SERIAL_RE.test(trimmed)) return null;
  return normalizeSerial(trimmed);
}

export function serialIndexKey(normalizedSerial: string): string {
  return createHash("sha256").update(normalizedSerial).digest("hex");
}

/** Public display form, last 4 chars only. The full serial never
 * leaves the private details doc. */
export function serialMaskedFor(normalizedSerial: string): string {
  return `....${normalizedSerial.slice(-4)}`;
}

// ------------------------------------------------------- photo hashes ----

/** Hamming distance between two 64-bit dHashes given as 16-char hex.
 * Returns null when either value is not a well formed hash. */
export function hammingDistanceHex(a: string, b: string): number | null {
  if (!/^[0-9a-fA-F]{16}$/.test(a) || !/^[0-9a-fA-F]{16}$/.test(b)) {
    return null;
  }
  let x = BigInt(`0x${a}`) ^ BigInt(`0x${b}`);
  let distance = 0;
  while (x !== 0n) {
    x &= x - 1n;
    distance++;
  }
  return distance;
}

// ----------------------------------------------------- category stats ----

/**
 * Recomputes categoryStats/{categoryId} from live listings. Uses the
 * existing listings composite index (status, categoryId, createdAt)
 * with a bounded newest-first window, so no new index is needed.
 * Failures are logged and swallowed: stats feed a review flag, they
 * must never break a publish or a price edit.
 */
export async function recomputeCategoryStats(
  categoryId: string | undefined
): Promise<void> {
  if (!categoryId) return;
  try {
    const db = admin.firestore();
    const snap = await db
      .collection("listings")
      .where("status", "==", "live")
      .where("categoryId", "==", categoryId)
      .orderBy("createdAt", "desc")
      .limit(CATEGORY_STATS_SCAN_LIMIT)
      .get();
    const prices = snap.docs
      .map((d) => d.data().price)
      .filter((p): p is number => typeof p === "number" && p > 0)
      .sort((x, y) => x - y);
    const sampleSize = prices.length;
    let medianPrice = 0;
    if (sampleSize > 0) {
      const mid = Math.floor(sampleSize / 2);
      medianPrice =
        sampleSize % 2 === 1
          ? prices[mid]
          : (prices[mid - 1] + prices[mid]) / 2;
    }
    await db.collection("categoryStats").doc(categoryId).set({
      medianPrice,
      sampleSize,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  } catch (e) {
    logger.warn("recomputeCategoryStats failed", { categoryId, error: String(e) });
  }
}

// ------------------------------------------------------- rank score ----

/**
 * Search relevance score, stored on the listing as rankScore (0 to
 * 100) and used by the app's Recommended sort. Computed server-side
 * at publish (runListingChecks), on price edit (editListingPrice),
 * and for a seller's live listings when their rating changes
 * (submitRating / hideRating via recomputeSellerRankScores). The
 * view-velocity term uses viewCount at compute time; there is no
 * per-view recompute, views would make ranking write-hot.
 *
 * Formula (contract, commit 2):
 * - Recency, max 40: 40 * max(0, 1 - ageDays / 14), age from the
 *   listing createdAt. A two-week-old listing scores 0 here.
 * - Seller rating, max 20: ratingAvg / 5 * 20, and 0 when the
 *   seller has no ratings yet.
 * - Completeness, max 30: video 10, four or more photos 10, a
 *   serial on file 5, GPS-verified pickup location 5.
 * - Price sanity, max 10: price within 0.5x to 2x of the category
 *   median scores 10, outside scores 0, and 5 when the category
 *   has too few samples for a median (under 8, the same floor the
 *   price_below_market flag uses).
 * - View velocity, max 10: min(viewCount, 50) / 50 * 10.
 */
export interface RankScoreInput {
  createdAtMs: number;
  ratingAvg: number;
  ratingCount: number;
  hasVideo: boolean;
  photoCount: number;
  hasSerial: boolean;
  locationVerified: boolean;
  price: number;
  categoryMedian: number;
  categorySampleSize: number;
  viewCount: number;
}

export function computeRankScore(input: RankScoreInput): number {
  const now = Date.now();
  const ageDays =
    input.createdAtMs > 0
      ? Math.max(0, (now - input.createdAtMs) / (24 * 60 * 60 * 1000))
      : 0;
  const recency = 40 * Math.max(0, 1 - ageDays / 14);
  const rating =
    input.ratingCount > 0 ? (input.ratingAvg / 5) * 20 : 0;
  const completeness =
    (input.hasVideo ? 10 : 0) +
    (input.photoCount >= 4 ? 10 : 0) +
    (input.hasSerial ? 5 : 0) +
    (input.locationVerified ? 5 : 0);
  let priceSanity = 5;
  if (input.categorySampleSize >= PRICE_SANITY_MIN_SAMPLES && input.categoryMedian > 0) {
    priceSanity =
      input.price >= 0.5 * input.categoryMedian &&
      input.price <= 2 * input.categoryMedian
        ? 10
        : 0;
  }
  const views = (Math.min(Math.max(input.viewCount, 0), 50) / 50) * 10;
  const total = recency + rating + completeness + priceSanity + views;
  return Math.round(total * 10) / 10;
}

function rankInputFromListing(
  listing: admin.firestore.DocumentData,
  seller: admin.firestore.DocumentData,
  stats: admin.firestore.DocumentData | undefined,
  overrides?: { price?: number; hasSerial?: boolean }
): RankScoreInput {
  const photos = asStringArray(listing.photos);
  const videoUrl =
    typeof listing.videoUrl === "string" ? listing.videoUrl : "";
  return {
    createdAtMs:
      (listing.createdAt as admin.firestore.Timestamp | undefined)
        ?.toMillis?.() ?? 0,
    ratingAvg: typeof seller.ratingAvg === "number" ? seller.ratingAvg : 0,
    ratingCount:
      typeof seller.ratingCount === "number" ? seller.ratingCount : 0,
    hasVideo: videoUrl.trim() !== "",
    photoCount: photos.length,
    hasSerial:
      overrides?.hasSerial ??
      (typeof listing.serialMasked === "string" &&
        listing.serialMasked !== ""),
    locationVerified: listing.locationVerified === true,
    price:
      overrides?.price ??
      (typeof listing.price === "number" ? listing.price : 0),
    categoryMedian:
      typeof stats?.medianPrice === "number" ? stats.medianPrice : 0,
    categorySampleSize:
      typeof stats?.sampleSize === "number" ? stats.sampleSize : 0,
    viewCount: typeof listing.viewCount === "number" ? listing.viewCount : 0,
  };
}

/** Computes the rank score for one listing, reading the seller and
 * category stats. Used by the price edit and rating paths; the
 * publish checks compute inline from data they already read. */
export async function rankScoreForListing(
  db: admin.firestore.Firestore,
  listing: admin.firestore.DocumentData,
  overrides?: { price?: number; hasSerial?: boolean }
): Promise<number> {
  const sellerId = listing.sellerId as string;
  const categoryId =
    typeof listing.categoryId === "string" ? listing.categoryId : "";
  const [sellerSnap, statsSnap] = await Promise.all([
    db.collection("users").doc(sellerId).get(),
    categoryId
      ? db.collection("categoryStats").doc(categoryId).get()
      : Promise.resolve(null),
  ]);
  return computeRankScore(
    rankInputFromListing(
      listing,
      sellerSnap.data() ?? {},
      statsSnap?.data(),
      overrides
    )
  );
}

/**
 * Recomputes rankScore for a seller's live listings after their
 * rating aggregates change. Bounded (newest 100 seller listings,
 * at most 50 live ones updated). Best-effort: failures are logged
 * and swallowed, a rating must never fail over ranking.
 */
export async function recomputeSellerRankScores(
  sellerId: string
): Promise<void> {
  try {
    const db = admin.firestore();
    const [sellerSnap, listingsSnap] = await Promise.all([
      db.collection("users").doc(sellerId).get(),
      db
        .collection("listings")
        .where("sellerId", "==", sellerId)
        .limit(100)
        .get(),
    ]);
    const seller = sellerSnap.data() ?? {};
    const live = listingsSnap.docs
      .filter((d) => d.data().status === "live")
      .slice(0, 50);
    if (live.length === 0) return;
    const categoryIds = new Set<string>();
    for (const doc of live) {
      const c = doc.data().categoryId;
      if (typeof c === "string" && c) categoryIds.add(c);
    }
    const statsByCategory = new Map<string, admin.firestore.DocumentData>();
    await Promise.all(
      [...categoryIds].map(async (categoryId) => {
        const snap = await db
          .collection("categoryStats")
          .doc(categoryId)
          .get();
        if (snap.exists) statsByCategory.set(categoryId, snap.data()!);
      })
    );
    const batch = db.batch();
    for (const doc of live) {
      const data = doc.data();
      const categoryId =
        typeof data.categoryId === "string" ? data.categoryId : "";
      const score = computeRankScore(
        rankInputFromListing(data, seller, statsByCategory.get(categoryId))
      );
      if (data.rankScore !== score) {
        batch.update(doc.ref, {
          rankScore: score,
          rankScoreAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      }
    }
    await batch.commit();
  } catch (e) {
    logger.warn("recomputeSellerRankScores failed", {
      sellerId,
      error: String(e),
    });
  }
}

// ------------------------------------------------- completed sales -------

/**
 * The seller's completed sale count for the new-seller limits. The
 * stored aggregate is maintained by confirmDelivery, but orders whose
 * deliveredAt was set by the 48h auto-confirm sweep or before this
 * feature shipped never incremented it, so the count is verified
 * against the orders themselves (bounded scan) and the higher value
 * wins. The caller writes the corrected value back when it changed.
 */
async function completedSalesFor(
  db: admin.firestore.Firestore,
  sellerId: string,
  stored: unknown
): Promise<{ effective: number; storedValue: number }> {
  const storedValue = typeof stored === "number" ? stored : 0;
  let counted = 0;
  try {
    const snap = await db
      .collection("orders")
      .where("sellerId", "==", sellerId)
      .limit(100)
      .get();
    for (const doc of snap.docs) {
      const o = doc.data();
      if (o.deliveredAt) counted++;
    }
  } catch (e) {
    logger.warn("completedSalesFor: orders scan failed", {
      sellerId,
      error: String(e),
    });
  }
  return { effective: Math.max(storedValue, counted), storedValue };
}

// ------------------------------------------------------ listing checks ---

interface CheckOutcome {
  flags: ReviewFlag[];
  details: Record<string, Record<string, unknown>>;
  rejectReason: string | null;
  serialKey: string | null;
  serialNormalized: string | null;
  completedSales: number;
  storedCompletedSales: number;
  rankScore: number;
}

/** Phase 1 of the checks: plain reads only, no writes. The serial
 * index claim and the final listing write happen in a transaction
 * afterwards, because two listings with the same serial could
 * otherwise both pass. */
async function gatherCheckData(
  db: admin.firestore.Firestore,
  listingId: string,
  listing: admin.firestore.DocumentData
): Promise<CheckOutcome> {
  const flags: ReviewFlag[] = [];
  const details: Record<string, Record<string, unknown>> = {};
  let rejectReason: string | null = null;

  const sellerId = listing.sellerId as string;
  const price = typeof listing.price === "number" ? listing.price : 0;
  const categoryId =
    typeof listing.categoryId === "string" ? listing.categoryId : "";

  const [userSnap, privateSnap, statsSnap, feeCfg, featureFlags] =
    await Promise.all([
      db.collection("users").doc(sellerId).get(),
      db
        .collection("listings")
        .doc(listingId)
        .collection("private")
        .doc("details")
        .get(),
      categoryId
        ? db.collection("categoryStats").doc(categoryId).get()
        : Promise.resolve(null),
      readFeeConfig(db),
      readFeatureFlags(db),
    ]);
  const user = userSnap.data() ?? {};

  // Price floor, rechecked here because a draft price can still change
  // between create and the media update.
  if (price > 0 && price < minListPrice(feeCfg)) {
    rejectReason = `Below the minimum listing price of ${formatINR(minListPrice(feeCfg))}.`;
  }

  // Banned seller: hard reject, nothing else matters.
  if (user.banned === true) {
    rejectReason = "This account is banned from selling on Trega.";
  }

  // Missing video, routed to review only while the videoRequired
  // flag is on (default on). Grandfathering is automatic: only
  // drafts created after this deploy reach the checks, existing live
  // listings never re-trigger.
  const videoUrl = typeof listing.videoUrl === "string" ? listing.videoUrl : "";
  if (featureFlags.videoRequired && videoUrl.trim() === "") {
    flags.push("missing_video");
  }

  // New seller limits.
  const { effective: completedSales, storedValue: storedCompletedSales } =
    await completedSalesFor(db, sellerId, user.completedSales);
  if (completedSales === 0) {
    const sellerListings = await db
      .collection("listings")
      .where("sellerId", "==", sellerId)
      .limit(100)
      .get();
    let active = 0;
    for (const doc of sellerListings.docs) {
      if (doc.id === listingId) continue;
      const s = doc.data().status;
      if (s === "live" || s === "pending") active++;
    }
    if (active >= NEW_SELLER_ACTIVE_LIMIT && !rejectReason) {
      rejectReason =
        "New sellers can have up to 3 active listings. Complete a sale to list more.";
    }
    if (price > NEW_SELLER_HIGH_VALUE_INR) {
      flags.push("new_seller_high_value");
      details.new_seller_high_value = { price, limit: NEW_SELLER_HIGH_VALUE_INR };
    }
  }

  // Duplicate photo: compare this listing's dHashes against the
  // newest listings from other sellers that are live or pending.
  const myHashes = asStringArray(listing.photoHashes);
  if (myHashes.length > 0) {
    const recent = await db
      .collection("listings")
      .orderBy("createdAt", "desc")
      .limit(PHOTO_SCAN_LIMIT)
      .get();
    let best: { listingId: string; distance: number } | null = null;
    for (const doc of recent.docs) {
      if (doc.id === listingId) continue;
      const other = doc.data();
      if (other.sellerId === sellerId) continue;
      if (other.status !== "live" && other.status !== "pending") continue;
      for (const theirs of asStringArray(other.photoHashes)) {
        for (const mine of myHashes) {
          const distance = hammingDistanceHex(mine, theirs);
          if (distance === null) continue;
          if (!best || distance < best.distance) {
            best = { listingId: doc.id, distance };
          }
        }
      }
      if (best && best.distance === 0) break;
    }
    if (best && best.distance <= PHOTO_MATCH_MAX_DISTANCE) {
      flags.push("duplicate_photo");
      details.duplicate_photo = {
        matchedListingId: best.listingId,
        distance: best.distance,
      };
    }
  }

  // Duplicate serial: the index claim itself happens in the write
  // transaction; here we only resolve the key.
  const serialNormalized = validSerial(privateSnap.data()?.serialNumber);
  const serialKey = serialNormalized ? serialIndexKey(serialNormalized) : null;

  // Price sanity against the category median.
  const stats = statsSnap?.data();
  const sampleSize = typeof stats?.sampleSize === "number" ? stats.sampleSize : 0;
  const median = typeof stats?.medianPrice === "number" ? stats.medianPrice : 0;
  if (
    sampleSize >= PRICE_SANITY_MIN_SAMPLES &&
    median > 0 &&
    price > 0 &&
    price < PRICE_SANITY_FRACTION * median
  ) {
    flags.push("price_below_market");
    details.price_below_market = { median, sampleSize, price };
  }

  // Content filter: seller written text (title, description, spec
  // values) is scanned for profanity, prohibited items, contact
  // details, and off-platform payment bait. A match routes to
  // pending for human review, never an auto-reject, because false
  // positives on brand and model names are real. Details carry
  // categories and counts only, never the matched text.
  const contentScan = scanListingText(listing);
  if (contentScan.flagged) {
    flags.push("content_filter");
    details.content_filter = {
      categories: contentScan.categories,
      fields: contentScan.fields,
      matchCount: contentScan.matchCount,
    };
  }

  // Location: visibility flag only, never routes to pending alone.
  if (listing.locationVerified !== true) flags.push("location_unverified");

  // Search rank score at publish, from the data already read here.
  // The serial term uses the resolved serial, since serialMasked is
  // only written by the checks themselves.
  const rankScore = computeRankScore(
    rankInputFromListing(listing, user, stats, {
      hasSerial: serialNormalized !== null,
    })
  );

  return {
    flags,
    details,
    rejectReason,
    serialKey,
    serialNormalized,
    completedSales,
    storedCompletedSales,
    rankScore,
  };
}

/**
 * Runs the publish safety checks once for a draft listing and flips it
 * to live, pending or rejected. Guarded by checksDoneAt inside the
 * write transaction, so concurrent trigger deliveries (listing update
 * plus private write) cannot double-run. Defers silently when the
 * private details doc has not landed yet, unless forced by the stale
 * draft sweep.
 */
export async function runListingChecks(
  listingId: string,
  opts?: { force?: boolean }
): Promise<void> {
  const db = admin.firestore();
  const listingRef = db.collection("listings").doc(listingId);
  const listingSnap = await listingRef.get();
  if (!listingSnap.exists) return;
  const listing = listingSnap.data()!;
  if (listing.status !== "draft" || listing.checksDoneAt) return;
  if (!opts?.force && !listingMediaReady(listing)) return;

  const privateSnap = await listingRef
    .collection("private")
    .doc("details")
    .get();
  if (!privateSnap.exists && !opts?.force) {
    // The private doc lands in parallel with the media update; the
    // private-details trigger re-attempts the checks when it arrives.
    return;
  }

  const outcome = await gatherCheckData(db, listingId, listing);
  const sellerId = listing.sellerId as string;
  const title = (listing.title as string | undefined) ?? listingId;

  let finalStatus: "live" | "pending" | "rejected" = "live";
  let finalFlags: ReviewFlag[] = outcome.flags;

  await db.runTransaction(async (tx) => {
    // All reads before all writes.
    const freshSnap = await tx.get(listingRef);
    const fresh = freshSnap.data();
    if (!freshSnap.exists || !fresh) return;
    if (fresh.status !== "draft" || fresh.checksDoneAt) return;
    const userRef = db.collection("users").doc(sellerId);
    const userSnap = await tx.get(userRef);
    let serialSnap: admin.firestore.DocumentSnapshot | null = null;
    let serialRef: admin.firestore.DocumentReference | null = null;
    let serialHolderGone = false;
    if (outcome.serialKey) {
      serialRef = db.collection("serialIndex").doc(outcome.serialKey);
      serialSnap = await tx.get(serialRef);
      // A deleted listing must not block its serial forever: when the
      // index points at a listing that no longer exists (owner
      // deleted it directly), the serial is free to claim.
      const holderListingId = serialSnap.data()?.listingId as
        | string
        | undefined;
      if (serialSnap.exists && holderListingId && holderListingId !== listingId) {
        const holderSnap = await tx.get(
          db.collection("listings").doc(holderListingId)
        );
        serialHolderGone = !holderSnap.exists;
      }
    }

    const flags = [...outcome.flags];
    const details = { ...outcome.details };
    let rejectReason = outcome.rejectReason;
    if (userSnap.data()?.banned === true && !rejectReason) {
      rejectReason = "This account is banned from selling on Trega.";
    }

    // Serial claim: a different seller holding this serial is a
    // duplicate. The same seller relisting their own item just moves
    // the index pointer to the newest listing.
    let claimSerial = false;
    if (serialSnap && serialRef) {
      if (serialSnap.exists && !serialHolderGone) {
        const holder = serialSnap.data() ?? {};
        if (holder.sellerId !== sellerId && holder.listingId !== listingId) {
          flags.push("duplicate_serial");
          details.duplicate_serial = {
            matchedListingId: holder.listingId ?? null,
          };
        } else {
          claimSerial = true;
        }
      } else {
        claimSerial = true;
      }
    }

    const routing = flags.some((f) => ROUTING_FLAGS.has(f));
    finalStatus = rejectReason ? "rejected" : routing ? "pending" : "live";
    finalFlags = flags;

    const update: admin.firestore.UpdateData<admin.firestore.DocumentData> = {
      status: finalStatus,
      reviewFlags: flags,
      reviewFlagDetails: details,
      checksDoneAt: admin.firestore.FieldValue.serverTimestamp(),
      rankScore: outcome.rankScore,
      rankScoreAt: admin.firestore.FieldValue.serverTimestamp(),
    };
    if (finalStatus === "live") {
      update.liveAt = admin.firestore.FieldValue.serverTimestamp();
    }
    if (finalStatus === "rejected") {
      update.rejectionReason = rejectReason ?? "Rejected.";
    }
    if (outcome.serialNormalized) {
      update.serialMasked = serialMaskedFor(outcome.serialNormalized);
    }
    tx.update(listingRef, update);

    if (claimSerial && serialRef) {
      tx.set(serialRef, {
        listingId,
        sellerId,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
    }

    // Backfill the completed-sales aggregate when the orders scan
    // found more than the stored value.
    if (
      userSnap.exists &&
      outcome.completedSales !== outcome.storedCompletedSales
    ) {
      tx.update(userRef, { completedSales: outcome.completedSales });
    }

    // Admin inbox reflects the outcome and the flags.
    const flagText = flags.length ? ` Flags: ${flags.join(", ")}.` : "";
    tx.set(db.collection("adminNotifications").doc(), {
      type: "listing_review",
      listingId,
      title: (fresh.title as string | undefined) ?? "New listing",
      message:
        finalStatus === "live"
          ? `New listing "${title}" is live.${flagText} Review and flag if suspicious.`
          : finalStatus === "pending"
            ? `New listing "${title}" needs review before it goes live.${flagText}`
            : `New listing "${title}" was rejected: ${rejectReason}`,
      read: false,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    // Tell the seller when the listing did not go straight live, so
    // a pending or rejected publish never looks like a silent failure.
    if (finalStatus === "pending") {
      // A content_filter hold names the rule that matched, so the
      // seller can fix the text instead of guessing. Other holds
      // keep the generic wording.
      const contentCategories = (
        details.content_filter as { categories?: string[] } | undefined
      )?.categories;
      const pendingBody = flags.includes("content_filter")
        ? `"${title}" is under review. ${contentFilterSellerMessage(
            (contentCategories ?? []) as Parameters<
              typeof contentFilterSellerMessage
            >[0]
          )}`
        : `"${title}" is being reviewed by the Trega team before it goes live. This usually takes a few hours.`;
      tx.set(
        db.collection("users").doc(sellerId).collection("notifications").doc(),
        {
          type: NotificationType.listingFlagged,
          data: { listingId },
          title: "Your listing is under review",
          body: pendingBody,
          read: false,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        }
      );
    } else if (finalStatus === "rejected") {
      tx.set(
        db.collection("users").doc(sellerId).collection("notifications").doc(),
        {
          type: NotificationType.listingFlagged,
          data: { listingId },
          title: "Your listing could not be published",
          body: `"${title}" was not published: ${rejectReason}`,
          read: false,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        }
      );
    }
  });

  logger.info("runListingChecks finished", {
    listingId,
    status: finalStatus,
    flags: finalFlags,
  });
}

/**
 * Serial-only recheck for listings whose checks already ran: covers a
 * serial written to the private doc after the checks completed (the
 * private write and the media update race, and a seller could add the
 * serial in a second private write). A late duplicate pulls a live
 * listing back to pending for admin review.
 */
export async function recheckSerial(listingId: string): Promise<void> {
  const db = admin.firestore();
  const listingRef = db.collection("listings").doc(listingId);
  const [listingSnap, privateSnap] = await Promise.all([
    listingRef.get(),
    listingRef.collection("private").doc("details").get(),
  ]);
  if (!listingSnap.exists) return;
  const listing = listingSnap.data()!;
  if (!listing.checksDoneAt) return;
  if (listing.status !== "live" && listing.status !== "pending") return;
  const normalized = validSerial(privateSnap.data()?.serialNumber);
  if (!normalized) return;
  const sellerId = listing.sellerId as string;
  const key = serialIndexKey(normalized);
  const serialRef = db.collection("serialIndex").doc(key);
  // The serial term of the rank score turns on with this write.
  const rankScore = await rankScoreForListing(db, listing, {
    hasSerial: true,
  });

  await db.runTransaction(async (tx) => {
    const freshSnap = await tx.get(listingRef);
    const serialSnap = await tx.get(serialRef);
    const fresh = freshSnap.data();
    if (!freshSnap.exists || !fresh) return;
    if (fresh.status !== "live" && fresh.status !== "pending") return;
    // Same deleted-holder rule as the publish checks.
    const holderListingId = serialSnap.data()?.listingId as string | undefined;
    let holderGone = false;
    if (serialSnap.exists && holderListingId && holderListingId !== listingId) {
      const holderSnap = await tx.get(
        db.collection("listings").doc(holderListingId)
      );
      holderGone = !holderSnap.exists;
    }
    const flags = asStringArray(fresh.reviewFlags);
    const details =
      (fresh.reviewFlagDetails as Record<string, unknown> | undefined) ?? {};

    if (!serialSnap.exists || holderGone) {
      tx.set(serialRef, {
        listingId,
        sellerId,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      tx.update(listingRef, {
        serialMasked: serialMaskedFor(normalized),
        rankScore,
        rankScoreAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      return;
    }
    const holder = serialSnap.data() ?? {};
    if (holder.sellerId === sellerId) {
      tx.set(
        serialRef,
        {
          listingId,
          sellerId,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
      tx.update(listingRef, {
        serialMasked: serialMaskedFor(normalized),
        rankScore,
        rankScoreAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      return;
    }
    if (flags.includes("duplicate_serial")) return;
    flags.push("duplicate_serial");
    tx.update(listingRef, {
      status: "pending",
      reviewFlags: flags,
      reviewFlagDetails: {
        ...details,
        duplicate_serial: { matchedListingId: holder.listingId ?? null },
      },
      serialMasked: serialMaskedFor(normalized),
      rankScore,
      rankScoreAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    tx.set(db.collection("adminNotifications").doc(), {
      type: "listing_review",
      listingId,
      title: (fresh.title as string | undefined) ?? "Listing",
      message: `Listing "${(fresh.title as string | undefined) ?? listingId}" was moved to review: duplicate_serial (serial added after publish checks).`,
      read: false,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  });
}

/**
 * Content recheck for listings whose checks already ran: covers a
 * title, description, or spec edit after publish. Rules let the
 * owner edit listing text on a live listing, so without this the
 * publish-time filter could be bypassed by editing clean text
 * into flagged text after going live.
 *
 * Flagged text pulls a live listing back to pending with the
 * content_filter flag (the same shape recheckSerial uses). Clean
 * text removes the flag, and when no routing flag remains the
 * listing returns to live without waiting for an admin, so a
 * seller who fixes the text is not stuck behind a queue for a
 * problem that no longer exists. Other routing flags (duplicate
 * photo, price sanity) are untouched and keep the listing pending.
 *
 * Called from onListingUpdate only when the text fields changed,
 * so the status and flag writes here never retrigger it.
 */
export async function recheckContent(listingId: string): Promise<void> {
  const db = admin.firestore();
  const listingRef = db.collection("listings").doc(listingId);
  const listingSnap = await listingRef.get();
  if (!listingSnap.exists) return;
  const listing = listingSnap.data()!;
  if (!listing.checksDoneAt) return;
  if (listing.status !== "live" && listing.status !== "pending") return;

  const sellerId = listing.sellerId as string;
  const title = (listing.title as string | undefined) ?? "Your listing";

  await db.runTransaction(async (tx) => {
    // All reads before all writes.
    const freshSnap = await tx.get(listingRef);
    const fresh = freshSnap.data();
    if (!freshSnap.exists || !fresh) return;
    if (fresh.status !== "live" && fresh.status !== "pending") return;
    // Rescan the fresh text inside the transaction: a second edit
    // may have landed between the outer read and now.
    const freshScan = scanListingText(fresh);
    const flags = asStringArray(fresh.reviewFlags);
    const details =
      (fresh.reviewFlagDetails as Record<string, unknown> | undefined) ?? {};
    const hadFlag = flags.includes("content_filter");

    if (freshScan.flagged) {
      const nextFlags = hadFlag ? flags : [...flags, "content_filter"];
      const nextDetails = {
        ...details,
        content_filter: {
          categories: freshScan.categories,
          fields: freshScan.fields,
          matchCount: freshScan.matchCount,
        },
      };
      const wasLive = fresh.status === "live";
      tx.update(listingRef, {
        status: "pending",
        reviewFlags: nextFlags,
        reviewFlagDetails: nextDetails,
      });
      tx.set(db.collection("adminNotifications").doc(), {
        type: "listing_review",
        listingId,
        title: (fresh.title as string | undefined) ?? "Listing",
        message: `Listing "${title}" was moved to review: content_filter (text edited after publish checks). Categories: ${freshScan.categories.join(", ")}.`,
        read: false,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      if (wasLive) {
        tx.set(
          db.collection("users").doc(sellerId).collection("notifications").doc(),
          {
            type: NotificationType.listingFlagged,
            data: { listingId },
            title: "Your listing is under review",
            body: `"${title}" was moved to review after your edit. ${contentFilterSellerMessage(freshScan.categories)}`,
            read: false,
            createdAt: admin.firestore.FieldValue.serverTimestamp(),
          }
        );
      }
      return;
    }

    if (!hadFlag) return;
    // Text is clean now: drop the flag. The listing returns to
    // live only when no other routing flag holds it in pending.
    const nextFlags = flags.filter((f) => f !== "content_filter");
    const nextDetails = { ...details };
    delete nextDetails.content_filter;
    const stillRouting = nextFlags.some((f) =>
      ROUTING_FLAGS.has(f as ReviewFlag)
    );
    const update: admin.firestore.UpdateData<admin.firestore.DocumentData> = {
      reviewFlags: nextFlags,
      reviewFlagDetails: nextDetails,
    };
    if (!stillRouting && fresh.status === "pending") {
      update.status = "live";
      update.liveAt = admin.firestore.FieldValue.serverTimestamp();
    }
    tx.update(listingRef, update);
    if (!stillRouting && fresh.status === "pending") {
      tx.set(
        db.collection("users").doc(sellerId).collection("notifications").doc(),
        {
          type: NotificationType.listingFlagged,
          data: { listingId },
          title: "Your listing is live",
          body: `"${title}" passed review and is now live on Trega.`,
          read: false,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        }
      );
    }
  });
}
