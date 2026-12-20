import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";

/**
 * Deletes a user account and every record tied to it.
 *
 * Guard: deletion is refused while any order is still in progress
 * (payment pending inside its window, paid and not yet delivered,
 * delivered inside the 72 hour support window, settlement pending or
 * held, or a dispute open). The refusal message tells the user the
 * account stays usable until the order, support window, and payout
 * or refund settle. Apple permits this temporary, clearly explained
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
 *   reports filed by the user,
 *   support tickets by the user (+ their messages),
 *   referral attribution where the user is the invitee, referral
 *   payouts for the user (including stored payout UPI IDs), and the
 *   user's referral code claim; referrals where the user is the
 *   referrer are deleted and the invitee's `referredBy` pointer is
 *   cleared,
 *   disputes filed by the user as buyer,
 *   listingViews recorded for the user as viewer,
 *   `kycVerifications/{uid}`,
 *   `aadhaarIndex` docs claimed by the uid (only the one-way
 *   fingerprint is stored, never the number itself).
 * Firestore anonymizes (financial skeleton kept for tax, dispute,
 * and counterparty records, personal details removed),
 *   completed orders: the deleting side's id becomes
 *   `deleted-user`, the buyer's delivery address and the Cashfree
 *   payment session id are removed when the buyer deletes,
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
    if (o.settlementStatus === "pending" || o.settlementStatus === "held") {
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

  // 1. All subcollections under users/{uid} (notifications, private,
  //    wishlist, ...), enumerated generically so nothing is missed.
  const subcollections = await userRef.listCollections();
  for (const col of subcollections) {
    await collect(col);
  }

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
    }
    updates.push({ ref: d.ref, data });
  }

  // 5. Reviews and ratings written by or about the user.
  await collect(db.collection("reviews").where("reviewerId", "==", uid));
  await collect(db.collection("reviews").where("revieweeId", "==", uid));
  await collect(db.collection("ratings").where("raterUid", "==", uid));
  await collect(db.collection("ratings").where("rateeUid", "==", uid));

  // 5b. Saved searches and serial index claims.
  await collect(db.collection("savedSearches").where("uid", "==", uid));
  await collect(db.collection("serialIndex").where("sellerId", "==", uid));

  // 6. Reports filed by the user.
  await collect(db.collection("reports").where("reporterId", "==", uid));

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
    docRefs.push(d.ref);
    const inviteeUid = d.data().inviteeUid as string | undefined;
    if (inviteeUid && inviteeUid !== uid) {
      updates.push({
        ref: db.collection("users").doc(inviteeUid),
        data: { referredBy: admin.firestore.FieldValue.delete() },
      });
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
