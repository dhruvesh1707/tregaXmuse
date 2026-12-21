import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { assertDocId, assertOptionalText } from "./validate";
import { NotificationType } from "./notify";
import { readFeatureFlags, recomputeSellerRankScores } from "./safety";
import { scanText } from "./contentFilter";

/**
 * Post-delivery ratings. One rating per side per order, enforced by
 * the doc id ratings/{orderId}_{raterUid}. The ratee aggregates on
 * users/{uid} (ratingAvg, ratingCount) are maintained in the same
 * transaction as the rating write, reads before writes.
 *
 * Ratings become possible once the order is delivered: deliveredAt
 * set (buyer confirmed, or the 48h auto-confirm sweep ran) or status
 * delivered (courier marked it, buyer has not confirmed yet). See the
 * delivery rule in FIRESTORE_MODEL.md.
 */

function orderTitle(order: admin.firestore.DocumentData): string {
  return (order.listingTitle as string | undefined) || "the item";
}

function assertStars(v: unknown): number {
  if (typeof v !== "number" || !Number.isInteger(v) || v < 1 || v > 5) {
    throw new HttpsError("invalid-argument", "Pick a rating from 1 to 5 stars.");
  }
  return v;
}

/**
 * Counts a completed order into the seller and buyer aggregates,
 * exactly once per order (guarded by the aggregatesCounted marker
 * on the order doc, which the caller sets in its own order update).
 * Called from confirmDelivery when deliveredAt is first set. The
 * caller must have read the order and both user docs inside the
 * same transaction before calling this.
 */
export function countCompletedOrderTx(
  tx: admin.firestore.Transaction,
  order: admin.firestore.DocumentData,
  sellerExists: boolean,
  buyerExists: boolean
): void {
  if (order.aggregatesCounted === true) return;
  const db = admin.firestore();
  if (sellerExists) {
    tx.update(db.collection("users").doc(order.sellerId as string), {
      completedSales: admin.firestore.FieldValue.increment(1),
    });
  }
  if (buyerExists) {
    tx.update(db.collection("users").doc(order.buyerId as string), {
      completedPurchases: admin.firestore.FieldValue.increment(1),
    });
  }
}

/** Buyer or seller rates the other party after delivery. */
export async function submitRatingHandler(
  uid: string,
  input: { orderId?: string; stars?: number; text?: string }
): Promise<{ ratingId: string }> {
  const { orderId } = input;
  assertDocId(orderId, "orderId");
  const stars = assertStars(input.stars);
  const text = assertOptionalText(input.text, "review text", 300);

  // Content filter (Guideline 1.2): rating text is short and
  // optional, so a match refuses the submission with a reword
  // message instead of routing to a review queue. Prohibited item
  // words do not refuse: a rating may honestly describe a bad
  // item, and ratings can be reported and hidden by admins.
  if (text) {
    const scan = scanText(text);
    const refusing = scan.categories.filter(
      (c) => c === "profanity" || c === "contact_info" || c === "off_platform"
    );
    if (refusing.length > 0) {
      throw new HttpsError(
        "invalid-argument",
        "Your review could not be posted. Please remove offensive language, contact details, or payment requests and try again."
      );
    }
  }

  const db = admin.firestore();
  // Rollback switch: with ratingsEnabled off, new ratings are
  // refused; existing ratings and aggregates stay readable.
  const featureFlags = await readFeatureFlags(db);
  if (!featureFlags.ratingsEnabled) {
    throw new HttpsError(
      "failed-precondition",
      "Ratings are not available right now."
    );
  }
  const orderRef = db.collection("orders").doc(orderId);
  const ratingRef = db.collection("ratings").doc(`${orderId}_${uid}`);
  // Set inside the transaction when the ratee is the seller, so
  // their listings can be re-ranked after the aggregates move.
  let sellerRateeUid = "";

  await db.runTransaction(async (tx) => {
    // All reads before all writes.
    const orderSnap = await tx.get(orderRef);
    const order = orderSnap.data();
    if (!orderSnap.exists || !order) {
      throw new HttpsError("not-found", "Order not found.");
    }
    const isBuyer = order.buyerId === uid;
    const isSeller = order.sellerId === uid;
    if (!isBuyer && !isSeller) {
      throw new HttpsError("permission-denied", "This order is not yours.");
    }
    const delivered =
      Boolean(order.deliveredAt) || order.status === "delivered";
    if (!delivered) {
      throw new HttpsError(
        "failed-precondition",
        "You can rate this order once it is delivered."
      );
    }
    const ratingSnap = await tx.get(ratingRef);
    if (ratingSnap.exists) {
      throw new HttpsError(
        "already-exists",
        "You already rated this order."
      );
    }
    const rateeUid = (isBuyer ? order.sellerId : order.buyerId) as string;
    if (isBuyer) sellerRateeUid = rateeUid;
    const rateeRef = db.collection("users").doc(rateeUid);
    const rateeSnap = await tx.get(rateeRef);

    tx.set(ratingRef, {
      orderId,
      listingId: (order.listingId as string | undefined) ?? null,
      raterUid: uid,
      rateeUid,
      raterRole: isBuyer ? "buyer" : "seller",
      stars,
      text,
      hidden: false,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    // Ratee aggregates, maintained transactionally so the average can
    // never drift from the ratings themselves.
    if (rateeSnap.exists) {
      const prev = rateeSnap.data() ?? {};
      const prevCount =
        typeof prev.ratingCount === "number" ? prev.ratingCount : 0;
      const prevAvg = typeof prev.ratingAvg === "number" ? prev.ratingAvg : 0;
      const nextCount = prevCount + 1;
      const nextAvg =
        Math.round(((prevAvg * prevCount + stars) / nextCount) * 100) / 100;
      tx.update(rateeRef, { ratingAvg: nextAvg, ratingCount: nextCount });
    }

    tx.set(rateeRef.collection("notifications").doc(), {
      type: NotificationType.ratingReceived,
      data: { orderId },
      title: "You received a rating",
      body: `You got a ${stars} star rating for "${orderTitle(order)}".`,
      read: false,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  });

  // The seller rating term of the rank score just changed;
  // refresh the seller's live listings (bounded, best-effort).
  if (sellerRateeUid) await recomputeSellerRankScores(sellerRateeUid);

  return { ratingId: ratingRef.id };
}

/**
 * Admin moderation: hide or unhide a rating. Hidden ratings disappear
 * from public reads (firestore.rules) and from the aggregates, which
 * are recomputed here from the visible ratings so the average always
 * matches what buyers see.
 */
export async function hideRatingHandler(
  isAdmin: boolean,
  input: { ratingId?: string; hidden?: boolean }
): Promise<{ ratingId: string; hidden: boolean }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { ratingId, hidden } = input;
  assertDocId(ratingId, "ratingId");
  if (typeof hidden !== "boolean") {
    throw new HttpsError("invalid-argument", "hidden must be true or false.");
  }

  const db = admin.firestore();
  const ratingRef = db.collection("ratings").doc(ratingId);
  const ratingSnap = await ratingRef.get();
  if (!ratingSnap.exists) throw new HttpsError("not-found", "Rating not found.");
  const rateeUid = ratingSnap.data()?.rateeUid as string | undefined;

  // Recompute the ratee aggregates over visible ratings, applying this
  // toggle in code. Single-field query plus in-code filter, bounded.
  let nextAvg = 0;
  let nextCount = 0;
  if (rateeUid) {
    const all = await db
      .collection("ratings")
      .where("rateeUid", "==", rateeUid)
      .limit(500)
      .get();
    let sum = 0;
    for (const doc of all.docs) {
      const r = doc.data();
      const isHidden = doc.id === ratingId ? hidden : r.hidden === true;
      if (isHidden) continue;
      if (typeof r.stars === "number") {
        sum += r.stars;
        nextCount++;
      }
    }
    nextAvg = nextCount > 0 ? Math.round((sum / nextCount) * 100) / 100 : 0;
  }

  const batch = db.batch();
  batch.update(ratingRef, {
    hidden,
    hiddenUpdatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  if (rateeUid) {
    batch.update(db.collection("users").doc(rateeUid), {
      ratingAvg: nextAvg,
      ratingCount: nextCount,
    });
  }
  await batch.commit();
  // Aggregates moved with the visibility toggle; re-rank the
  // ratee's live listings the same way submitRating does.
  if (rateeUid) await recomputeSellerRankScores(rateeUid);
  return { ratingId, hidden };
}
