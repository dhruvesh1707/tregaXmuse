import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import { DEFAULT_RULES } from "./rateLimit";
import { recomputeSellerRankScores } from "./safety";

/**
 * Deletes a user account and every record tied to it.
 *
 * Guard: deletion is refused while any order is still in progress
 * (payment pending inside its window, paid and not yet delivered,
 * delivered inside the 72 hour support window, settlement pending,
 * held, or eligible and still unpaid, a returned order whose refund
 * has not landed, or a dispute open), and while a referral reward
 * for the user is still to be paid (ready, or earned and waiting on
 * payout details). A settlement or reward owed TO the user must
 * never vanish silently with the account. The refusal message tells
 * the user the account stays usable until the order, support
 * window, payout, refund, or reward settles, and deletion can be
 * retried then. Apple permits this temporary, clearly explained
 * block while a transaction completes.
 *
 * Firestore deletes,
 *   `users/{uid}` and ALL its subcollections (notifications inbox,
 *   private payout/addresses, wishlist, ...),
 *   listings where `sellerId == uid` (+ their `private/details` doc),
 *   bids placed BY the user and bids placed ON the user's listings,
 *   reviews and ratings written by or about the user,
 *   saved searches,
 *   serialIndex entries claimed by the user's listings,
 *   reports filed by the user and reports on the user's listings,
 *   admin inbox entries for the user's listings,
 *   support tickets by the user (+ their messages),
 *   referral attribution where the user is the invitee, referral
 *   payouts for the user (including stored payout UPI IDs), and the
 *   user's referral code claim; referrals where the user is the
 *   referrer are anonymized (`referrerUid` becomes `deleted-user`)
 *   and the invitee's `referredBy` pointer is cleared, so the
 *   invitee keeps their own record and can still earn their side
 *   of the reward (the reward sweep pays the invitee only),
 *   disputes filed by the user as buyer,
 *   listingViews recorded for the user as viewer and on the
 *   user's listings,
 *   the user's uid in other listings' `likedBy` wishlist arrays
 *   (removed, with `likesCount` decremented),
 *   `shiprocketPickups/{uid}` and the user's rate-limit buckets,
 *   `kycVerifications/{uid}`,
 *   `aadhaarIndex` docs claimed by the uid (only the one-way
 *   fingerprint is stored, never the number itself).
 * Firestore anonymizes (financial skeleton kept for tax, dispute,
 * and counterparty records, personal details removed),
 *   completed orders: the deleting side's id becomes
 *   `deleted-user`, the buyer's delivery address and the Cashfree
 *   payment session id are removed when the buyer deletes, and the
 *   listing photo URL is removed when the seller deletes (the
 *   media itself is deleted below),
 *   ratings the user gave are deleted and each ratee's rating
 *   aggregates are recomputed over their remaining visible
 *   ratings, so no phantom rating survives on a counterparty,
 *   disputes where the user is the seller: `sellerId` becomes
 *   `deleted-user` (the buyer's report record stays intact).
 * Storage, `avatars/{uid}.jpg`, `listingMedia/{listingId}/...` for
 * the user's listings, `supportMedia/{ticketId}/...` for the user's
 * tickets, `disputeEvidence/{orderId}/...` for disputes the user
 * filed as buyer.
 * Auth, the Firebase Auth user itself, deleted last.
 *
 * There is no undo. The app gates this behind an explicit
 * confirmation dialog with a checklist of what disappears.
 */
export async function deleteAccountHandler(
  uid: string
): Promise<{ deleted: boolean }> {
  const db = admin.firestore();
  const bucket = admin.storage().bucket();
  const docRefs: FirebaseFirestore.DocumentReference[] = [];
  const updates: Array<{
    ref: FirebaseFirestore.DocumentReference;
    data: Record<string, unknown>;
  }> = [];

  const collect = async (q: FirebaseFirestore.Query): Promise<void> => {
    const snap = await q.get();
    for (const d of snap.docs) docRefs.push(d.ref);
  };

  const userRef = db.collection("users").doc(uid);

  // 0. Active order guard. Reads happen before any write, so a
  //    refused deletion changes nothing.
  const buyerOrders = await db
    .collection("orders")
    .where("buyerId", "==", uid)
    .get();
  const sellerOrders = await db
    .collection("orders")
    .where("sellerId", "==", uid)
    .get();
  const orderDocs = [...buyerOrders.docs, ...sellerOrders.docs];
  const now = Date.now();
  const supportWindowMs = 72 * 60 * 60 * 1000;
  const isActiveOrder = (
    d: FirebaseFirestore.QueryDocumentSnapshot
  ): boolean => {
    const o = d.data();
    if (o.disputeStatus === "open") return true;
    // Eligible means the support window closed and a payout is owed
    // to the seller but not yet sent. Deleting here would erase the
    // seller identity and payout UPI the payment still needs.
    if (
      o.settlementStatus === "pending" ||
      o.settlementStatus === "held" ||
      o.settlementStatus === "eligible"
    ) {
      return true;
    }
    // A returned order still owes the buyer a refund until the
    // refund is recorded or the settlement is cancelled.
    if (
      o.status === "returned" &&
      o.refundStatus !== "refunded" &&
      o.settlementStatus !== "cancelled"
    ) {
      return true;
    }
    if (o.paymentStatus === "PENDING" && o.status !== "cancelled") {
      return true;
    }
    if (
      o.paymentStatus === "SUCCESS" &&
      ["placed", "pickup_scheduled", "picked_up", "in_transit",
        "out_for_delivery"].includes(o.status)
    ) {
      return true;
    }
    if (o.status === "delivered") {
      const settled =
        o.settlementStatus === "paid" ||
        o.settlementStatus === "cancelled" ||
        o.refundStatus === "refunded";
      if (settled) return false;
      // Legacy orders without settlement tracking: active only
      // inside the 72 hour support window.
      const deliveredAt = o.deliveredAt as
        | FirebaseFirestore.Timestamp
        | undefined;
      if (!deliveredAt) return true;
      return now - deliveredAt.toMillis() < supportWindowMs;
    }
    return false;
  };
  if (orderDocs.some(isActiveOrder)) {
    throw new HttpsError(
      "failed-precondition",
      "You have an order in progress. Account deletion can finish " +
        "once the order is delivered, the 72 hour support window " +
        "has closed, and any payout or refund is settled. Your " +
        "account stays fully usable until then."
    );
  }
  // Open disputes block deletion even if an order flag drifted.
  // Single-field queries with the status filtered in code: two
  // where() filters would need a composite index this collection
  // does not have.
  const [buyerDisputeSnap, sellerDisputeSnap] = await Promise.all([
    db.collection("disputes").where("buyerId", "==", uid).get(),
    db.collection("disputes").where("sellerId", "==", uid).get(),
  ]);
  const hasOpenDispute = [...buyerDisputeSnap.docs, ...sellerDisputeSnap.docs]
    .some((d) => d.data().status === "open");
  if (hasOpenDispute) {
    throw new HttpsError(
      "failed-precondition",
      "You have an open dispute. Account deletion can finish once " +
        "the dispute is resolved and any payout or refund is " +
        "settled. Your account stays fully usable until then."
    );
  }
  // A referral reward owed to the user must be paid or rejected
  // first; deleting would erase the payout record and its UPI ID.
  const payoutsSnap = await db
    .collection("referralPayouts")
    .where("uid", "==", uid)
    .get();
  const rewardOwed = payoutsSnap.docs.some((d) => {
    const s = d.data().status;
    return s === "ready" || s === "pending_details";
  });
  if (rewardOwed) {
    throw new HttpsError(
      "failed-precondition",
      "A referral reward is still to be paid to you. Account " +
        "deletion can finish once the reward is paid. Your account " +
        "stays fully usable until then."
    );
  }

  // 1. All subcollections under users/{uid} (notifications, private,
  //    ...), enumerated generically and recursively so nothing is
  //    missed at any depth.
  const collectTree = async (
    ref: FirebaseFirestore.DocumentReference
  ): Promise<void> => {
    const subs = await ref.listCollections();
    for (const col of subs) {
      const snap = await col.get();
      for (const d of snap.docs) {
        docRefs.push(d.ref);
        await collectTree(d.ref);
      }
    }
  };
  await collectTree(userRef);

  // 2. The user's listings (+ their private details doc).
  const listingIds: string[] = [];
  const listingsSnap = await db
    .collection("listings")
    .where("sellerId", "==", uid)
    .get();
  for (const d of listingsSnap.docs) {
    listingIds.push(d.id);
    docRefs.push(d.ref);
    docRefs.push(d.ref.collection("private").doc("details"));
  }

  // 3. Bids on the user's listings + bids the user placed.
  for (const listingId of listingIds) {
    await collect(db.collection("bids").where("listingId", "==", listingId));
  }
  await collect(db.collection("bids").where("buyerId", "==", uid));

  // 4. Completed orders are anonymized, not deleted: the
  //    counterparty keeps their order history and the financial
  //    skeleton survives for tax and dispute records, with the
  //    deleting side's identity and personal details removed.
  for (const d of orderDocs) {
    const o = d.data();
    const data: Record<string, unknown> = {
      paymentSessionId: admin.firestore.FieldValue.delete(),
    };
    if (o.buyerId === uid) {
      data.buyerId = "deleted-user";
      data.deliveryAddress = admin.firestore.FieldValue.delete();
    }
    if (o.sellerId === uid) {
      data.sellerId = "deleted-user";
      // The listing media is deleted below; a dangling photo URL
      // on the counterparty record would only break their history.
      data.listingPhotoUrl = admin.firestore.FieldValue.delete();
    }
    updates.push({ ref: d.ref, data });
  }

  // 5. Reviews and ratings written by or about the user. Ratees of
  //    ratings the user gave keep their accounts, so their rating
  //    aggregates are recomputed after the deletes land (step 8b).
  await collect(db.collection("reviews").where("reviewerId", "==", uid));
  await collect(db.collection("reviews").where("revieweeId", "==", uid));
  const givenRatings = await db
    .collection("ratings")
    .where("raterUid", "==", uid)
    .get();
  const rateeUids = new Set<string>();
  for (const d of givenRatings.docs) {
    docRefs.push(d.ref);
    const ratee = d.data().rateeUid as string | undefined;
    if (ratee && ratee !== uid) rateeUids.add(ratee);
  }
  await collect(db.collection("ratings").where("rateeUid", "==", uid));

  // 5b. Saved searches and serial index claims.
  await collect(db.collection("savedSearches").where("uid", "==", uid));
  await collect(db.collection("serialIndex").where("sellerId", "==", uid));

  // 6. Reports filed by the user, reports on the user's listings,
  //    and admin inbox entries for those listings. The listings
  //    themselves are deleted, so records pointing at them go too.
  await collect(db.collection("reports").where("reporterId", "==", uid));
  for (const listingId of listingIds) {
    await collect(db.collection("reports").where("listingId", "==", listingId));
    await collect(
      db.collection("adminNotifications").where("listingId", "==", listingId)
    );
    await collect(
      db.collection("listingViews").where("listingId", "==", listingId)
    );
  }

  // 6b. Support tickets (+ messages subcollections).
  const ticketIds: string[] = [];
  const ticketsSnap = await db
    .collection("supportTickets")
    .where("uid", "==", uid)
    .get();
  for (const d of ticketsSnap.docs) {
    ticketIds.push(d.id);
    docRefs.push(d.ref);
    const ticketSubs = await d.ref.listCollections();
    for (const col of ticketSubs) {
      await collect(col);
    }
  }

  // 6c. Referrals, payouts (stored UPI IDs included), code claim.
  const ownReferral = await db.collection("referrals").doc(uid).get();
  if (ownReferral.exists) docRefs.push(ownReferral.ref);
  const asReferrer = await db
    .collection("referrals")
    .where("referrerUid", "==", uid)
    .get();
  for (const d of asReferrer.docs) {
    // The referral doc is the invitee's record (doc id is the
    // invitee uid, and it carries the invitee phone hash). Anonymize
    // the referrer link instead of deleting the invitee's record;
    // the reward sweep pays the invitee side only for a deleted
    // referrer.
    updates.push({ ref: d.ref, data: { referrerUid: "deleted-user" } });
    const inviteeUid = d.data().inviteeUid as string | undefined;
    if (inviteeUid && inviteeUid !== uid) {
      // A batch update on a missing doc would fail the whole
      // deletion, so only clear the pointer when the invitee
      // account still exists.
      const inviteeSnap = await db.collection("users").doc(inviteeUid).get();
      if (inviteeSnap.exists) {
        updates.push({
          ref: inviteeSnap.ref,
          data: { referredBy: admin.firestore.FieldValue.delete() },
        });
      }
    }
  }
  await collect(db.collection("referralPayouts").where("uid", "==", uid));
  await collect(db.collection("referralCodes").where("uid", "==", uid));

  // 6d. Disputes: the buyer's own reports delete with their
  //     evidence; disputes against the user as seller anonymize.
  const buyerDisputeOrderIds: string[] = [];
  const buyerDisputes = await db
    .collection("disputes")
    .where("buyerId", "==", uid)
    .get();
  for (const d of buyerDisputes.docs) {
    buyerDisputeOrderIds.push(d.id);
    docRefs.push(d.ref);
  }
  const sellerDisputes = await db
    .collection("disputes")
    .where("sellerId", "==", uid)
    .get();
  for (const d of sellerDisputes.docs) {
    if (d.data().buyerId === uid) continue; // already collected
    updates.push({ ref: d.ref, data: { sellerId: "deleted-user" } });
  }

  // 6e. Listing view cooldown records for the user as viewer.
  await collect(db.collection("listingViews").where("viewerId", "==", uid));

  // 6f. Blocks and reports about the user (Guideline 1.2 data).
  //     The generic subcollection sweep in step 1 already collects
  //     users/{uid}/blocked, so each user this account blocked
  //     gets their blockedByCount decremented here. Blocks other
  //     users hold against this account live under their docs:
  //     delete them and decrement each blocker's blockedCount, so
  //     no block record or counter survives the deletion.
  const ownBlocks = await userRef.collection("blocked").get();
  for (const d of ownBlocks.docs) {
    updates.push({
      ref: db.collection("users").doc(d.id),
      data: {
        blockedByCount: admin.firestore.FieldValue.increment(-1),
      },
    });
  }
  const reverseBlocks = await db
    .collectionGroup("blocked")
    .where("blockedUid", "==", uid)
    .get();
  for (const d of reverseBlocks.docs) {
    docRefs.push(d.ref);
    const blockerUid = d.ref.parent.parent?.id;
    if (blockerUid && blockerUid !== uid) {
      updates.push({
        ref: db.collection("users").doc(blockerUid),
        data: {
          blockedCount: admin.firestore.FieldValue.increment(-1),
        },
      });
    }
  }
  // Reports about this user, about their listings, and about
  // ratings they received. Reports the user filed are step 6.
  await collect(db.collection("reports").where("targetId", "==", uid));
  for (const listingId of listingIds) {
    await collect(
      db.collection("reports").where("listingId", "==", listingId)
    );
  }
  const receivedRatings = await db
    .collection("ratings")
    .where("rateeUid", "==", uid)
    .get();
  for (const d of receivedRatings.docs) {
    await collect(db.collection("reports").where("targetId", "==", d.id));
  }

  // 6g. Wishlist entries: the user's uid sits in other listings'
  //     likedBy arrays. Remove it and decrement the like counts.
  const likedSnap = await db
    .collection("listings")
    .where("likedBy", "array-contains", uid)
    .get();
  for (const d of likedSnap.docs) {
    if (listingIds.includes(d.id)) continue; // deleted anyway
    updates.push({
      ref: d.ref,
      data: {
        likedBy: admin.firestore.FieldValue.arrayRemove(uid),
        likesCount: admin.firestore.FieldValue.increment(-1),
      },
    });
  }

  // 6h. Courier pickup record and rate-limit buckets keyed by uid.
  docRefs.push(db.collection("shiprocketPickups").doc(uid));
  const rateTiers = new Set(Object.keys(DEFAULT_RULES));
  try {
    const rateCfg = await db.collection("config").doc("rateLimits").get();
    for (const k of Object.keys(rateCfg.data() ?? {})) rateTiers.add(k);
  } catch {
    // Defaults still cover every tier the code uses.
  }
  for (const tier of rateTiers) {
    docRefs.push(db.collection("rateLimits").doc(`${tier}:uid:${uid}`));
  }

  // 7. KYC record + Aadhaar fingerprint claims.
  docRefs.push(db.collection("kycVerifications").doc(uid));
  await collect(db.collection("aadhaarIndex").where("uid", "==", uid));

  // bannedIdentities records are deliberately kept: a ban must
  // survive account deletion, or deleting the account would launder
  // the identity. They hold only one-way hashes, never raw numbers.
  // This retention is disclosed in the privacy policy.

  // 8. The user doc itself, last among Firestore writes.
  docRefs.push(userRef);

  // De-dupe (a bid can match two queries above) and apply deletes
  // and anonymizing updates in chunks, Firestore batches cap at
  // 500 writes.
  const seen = new Set<string>();
  const unique = docRefs.filter((r) => {
    if (seen.has(r.path)) return false;
    seen.add(r.path);
    return true;
  });
  const batches: FirebaseFirestore.WriteBatch[] = [];
  let batch = db.batch();
  let inBatch = 0;
  const flushIfFull = (): void => {
    if (inBatch >= 400) {
      batches.push(batch);
      batch = db.batch();
      inBatch = 0;
    }
  };
  for (const r of unique) {
    batch.delete(r);
    inBatch++;
    flushIfFull();
  }
  for (const u of updates) {
    batch.update(u.ref, u.data);
    inBatch++;
    flushIfFull();
  }
  batches.push(batch);
  for (const b of batches) {
    await b.commit();
  }

  // 8b. Rating aggregates for counterparties the user rated: the
  //     deleted ratings must stop counting on their profiles.
  for (const rateeUid of rateeUids) {
    try {
      const rateeRef = db.collection("users").doc(rateeUid);
      const rateeSnap = await rateeRef.get();
      if (!rateeSnap.exists) continue;
      const remaining = await db
        .collection("ratings")
        .where("rateeUid", "==", rateeUid)
        .limit(500)
        .get();
      let sum = 0;
      let count = 0;
      for (const doc of remaining.docs) {
        const r = doc.data();
        if (r.hidden === true) continue;
        if (typeof r.stars === "number") {
          sum += r.stars;
          count++;
        }
      }
      await rateeRef.update({
        ratingAvg: count > 0 ? Math.round((sum / count) * 100) / 100 : 0,
        ratingCount: count,
      });
      await recomputeSellerRankScores(rateeUid);
    } catch (e) {
      logger.warn("deleteAccount: rating recompute failed", {
        rateeUid,
        e: String(e),
      });
    }
  }

  // 9. Storage: avatar, listing media, support media, and the
  //    evidence of disputes the user filed as buyer. Missing files
  //    are fine (user may never have uploaded).
  const storageDeletes: Array<Promise<unknown>> = [
    bucket
      .file(`avatars/${uid}.jpg`)
      .delete()
      .catch(() => undefined),
  ];
  const deletePrefix = async (prefix: string): Promise<void> => {
    const [files] = await bucket.getFiles({ prefix });
    for (const f of files) {
      storageDeletes.push(f.delete().catch(() => undefined));
    }
  };
  for (const listingId of listingIds) {
    await deletePrefix(`listingMedia/${listingId}/`);
  }
  for (const ticketId of ticketIds) {
    await deletePrefix(`supportMedia/${ticketId}/`);
  }
  for (const orderId of buyerDisputeOrderIds) {
    await deletePrefix(`disputeEvidence/${orderId}/`);
  }
  await Promise.all(storageDeletes);

  // 10. The Auth user itself, deleted last so a failure above never
  //     orphans data under a gone account.
  try {
    await admin.auth().deleteUser(uid);
  } catch (e) {
    logger.error("deleteAccount: auth deletion failed", { uid, e });
    throw new HttpsError(
      "internal",
      "Couldn't delete the sign-in account. Please try again."
    );
  }

  logger.info("deleteAccount completed", {
    uid,
    docsDeleted: unique.length,
    docsAnonymized: updates.length,
    listingsDeleted: listingIds.length,
  });
  return { deleted: true };
}
