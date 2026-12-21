import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import { assertAmount, assertDocId, assertOptionalText } from "./validate";
import { queueNotification, NotificationType } from "./notify";
import { readFeatureFlags } from "./safety";

/**
 * Saved searches: a buyer saves a query plus optional filters, and
 * gets one notification when a matching listing goes live. Writes go
 * through callables so the per-user cap is enforceable; the match
 * itself runs from the listing update trigger when a listing first
 * becomes live (publish checks or an admin approval).
 */

const MAX_SAVED_SEARCHES_PER_USER = 10;
/** A search that notified within this window stays quiet, so a burst
 * of matching listings cannot spam the buyer. */
const NOTIFY_THROTTLE_MS = 30 * 60 * 1000;
/** Bounded candidate window per match run. */
const MATCH_SCAN_LIMIT = 200;
/** Bounded notifications per newly live listing. */
const MATCH_NOTIFY_LIMIT = 100;

function formatINR(amount: number): string {
  return `₹${Math.round(amount).toLocaleString("en-IN")}`;
}

/** Saves a search for the caller. Cap: 10 per user. */
export async function saveSearchHandler(
  uid: string,
  input: {
    query?: string;
    categoryId?: string | null;
    maxPrice?: number | null;
    city?: string | null;
  }
): Promise<{ searchId: string }> {
  const query = (assertOptionalText(input.query, "search text", 100) ?? "")
    .toLowerCase();
  let categoryId: string | null = null;
  if (input.categoryId !== undefined && input.categoryId !== null && input.categoryId !== "") {
    assertDocId(input.categoryId, "categoryId");
    categoryId = input.categoryId;
  }
  let maxPrice: number | null = null;
  if (input.maxPrice !== undefined && input.maxPrice !== null) {
    maxPrice = assertAmount(input.maxPrice, "max price");
  }
  const cityRaw = assertOptionalText(input.city, "city", 60);
  const city = cityRaw ? cityRaw.toLowerCase() : null;

  const db = admin.firestore();
  const mine = await db
    .collection("savedSearches")
    .where("uid", "==", uid)
    .limit(MAX_SAVED_SEARCHES_PER_USER + 1)
    .get();
  if (mine.size >= MAX_SAVED_SEARCHES_PER_USER) {
    throw new HttpsError(
      "failed-precondition",
      "You can save up to 10 searches. Delete one to save a new search."
    );
  }

  const ref = db.collection("savedSearches").doc();
  await ref.set({
    uid,
    query,
    categoryId,
    maxPrice,
    city,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
    lastNotifiedAt: null,
  });
  return { searchId: ref.id };
}

/** Deletes one of the caller's saved searches. */
export async function deleteSavedSearchHandler(
  uid: string,
  input: { searchId?: string }
): Promise<{ deleted: true }> {
  const { searchId } = input;
  assertDocId(searchId, "searchId");
  const db = admin.firestore();
  const ref = db.collection("savedSearches").doc(searchId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Saved search not found.");
  if (snap.data()?.uid !== uid) {
    throw new HttpsError(
      "permission-denied",
      "You can only delete your own saved searches."
    );
  }
  await ref.delete();
  return { deleted: true as const };
}

function searchMatches(
  search: admin.firestore.DocumentData,
  listing: { titleLower: string; price: number; cityLower: string }
): boolean {
  const query = typeof search.query === "string" ? search.query : "";
  if (query !== "" && !listing.titleLower.includes(query)) return false;
  if (typeof search.maxPrice === "number" && listing.price > search.maxPrice) {
    return false;
  }
  const city = typeof search.city === "string" ? search.city : null;
  if (city && city !== listing.cityLower) return false;
  return true;
}

/**
 * Notifies buyers whose saved search matches a listing that just went
 * live. Candidate searches come from two single-field queries: the
 * listing's category, and category-less searches (stored as explicit
 * null, which a where == null query matches). Each user is notified
 * at most once per listing even when several of their searches match,
 * and a search that notified in the last 30 minutes is skipped.
 * Failures are logged, never thrown: matching must not break the
 * trigger that also maintains category stats.
 */
export async function matchSavedSearchesForListing(
  listingId: string,
  listing: admin.firestore.DocumentData
): Promise<void> {
  try {
    const db = admin.firestore();
    // Rollback switch: with savedSearchAlerts off, matching is a
    // no-op and no lastNotifiedAt stamps move.
    const featureFlags = await readFeatureFlags(db);
    if (!featureFlags.savedSearchAlerts) return;
    const categoryId =
      typeof listing.categoryId === "string" ? listing.categoryId : "";
    const view = {
      titleLower: ((listing.title as string | undefined) ?? "").toLowerCase(),
      price: typeof listing.price === "number" ? listing.price : 0,
      cityLower: ((listing.city as string | undefined) ?? "").toLowerCase(),
    };
    const sellerId = listing.sellerId as string | undefined;

    const candidates = new Map<string, admin.firestore.QueryDocumentSnapshot>();
    if (categoryId) {
      const byCategory = await db
        .collection("savedSearches")
        .where("categoryId", "==", categoryId)
        .limit(MATCH_SCAN_LIMIT)
        .get();
      for (const doc of byCategory.docs) candidates.set(doc.id, doc);
    }
    const noCategory = await db
      .collection("savedSearches")
      .where("categoryId", "==", null)
      .limit(MATCH_SCAN_LIMIT)
      .get();
    for (const doc of noCategory.docs) candidates.set(doc.id, doc);

    const now = Date.now();
    const notifiedUids = new Set<string>();
    const matchedRefs: admin.firestore.DocumentReference[] = [];
    for (const doc of candidates.values()) {
      const search = doc.data();
      const uid = search.uid as string | undefined;
      if (!uid || uid === sellerId) continue;
      const lastMs =
        (search.lastNotifiedAt as admin.firestore.Timestamp | undefined)
          ?.toMillis?.() ?? 0;
      if (lastMs > 0 && now - lastMs < NOTIFY_THROTTLE_MS) continue;
      if (!searchMatches(search, view)) continue;
      matchedRefs.push(doc.ref);
      notifiedUids.add(uid);
      if (notifiedUids.size >= MATCH_NOTIFY_LIMIT) break;
    }
    if (notifiedUids.size === 0) return;

    // Block guard (Guideline 1.2): a buyer who blocked this
    // seller never hears about their new listings. Their saved
    // search also keeps its lastNotifiedAt stamp unmoved, so the
    // alert can still fire for a later listing from someone else.
    if (sellerId) {
      const blockChecks = await Promise.all(
        [...notifiedUids].map(async (uid) => {
          const snap = await db
            .collection("users")
            .doc(uid)
            .collection("blocked")
            .doc(sellerId)
            .get();
          return { uid, blocked: snap.exists };
        })
      );
      const blockedUids = new Set(
        blockChecks.filter((c) => c.blocked).map((c) => c.uid)
      );
      if (blockedUids.size > 0) {
        for (const uid of blockedUids) notifiedUids.delete(uid);
        const keptRefs: admin.firestore.DocumentReference[] = [];
        for (const ref of matchedRefs) {
          const owner = candidates.get(ref.id)?.data().uid as
            | string
            | undefined;
          if (!owner || !blockedUids.has(owner)) keptRefs.push(ref);
        }
        matchedRefs.length = 0;
        matchedRefs.push(...keptRefs);
      }
      if (notifiedUids.size === 0) return;
    }

    const title = (listing.title as string | undefined) ?? "A listing";
    const priceText = view.price > 0 ? ` at ${formatINR(view.price)}` : "";
    const writes: Array<(batch: admin.firestore.WriteBatch) => void> = [];
    for (const uid of notifiedUids) {
      writes.push((batch) =>
        queueNotification(batch, uid, {
          type: NotificationType.savedSearchMatch,
          data: { listingId },
          title: "New match for your saved search",
          body: `"${title}"${priceText} just went live on Trega.`,
        })
      );
    }
    for (const ref of matchedRefs) {
      writes.push((batch) =>
        batch.update(ref, {
          lastNotifiedAt: admin.firestore.FieldValue.serverTimestamp(),
        })
      );
    }
    for (let i = 0; i < writes.length; i += 400) {
      const batch = db.batch();
      for (const w of writes.slice(i, i + 400)) w(batch);
      await batch.commit();
    }
  } catch (e) {
    logger.warn("matchSavedSearchesForListing failed", {
      listingId,
      error: String(e),
    });
  }
}
