import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { assertDocId } from "./validate";
import { NotificationType, queueNotification } from "./notify";

/**
 * User blocking (Guideline 1.2). Trega has no buyer-seller chat, so
 * blocking governs the structured offer flow:
 *
 * Data model: users/{blockerUid}/blocked/{blockedUid} with fields
 * blockedUid (same as the doc id, stored so collection group reads
 * and admin tooling never parse paths) and blockedAt. The owner
 * reads their own list in the app; writes go only through the
 * blockUser and unblockUser callables below, so the bid sweep and
 * the counters stay consistent. firestore.rules denies direct
 * client writes to the subcollection.
 *
 * Counters: users.blockedCount (how many users this account
 * blocked) and users.blockedByCount (how many accounts blocked
 * this one) are maintained in the same transaction as the block
 * write. They are server-written only and exist for admin
 * visibility, so the panel never needs a collection group scan.
 *
 * Effects, and the clean rule for open offers:
 * - The blocker's feeds, search, category pages, wishlist, and
 *   recently viewed hide the blocked seller's listings (app side,
 *   the blocked set is small). Opening a blocked seller's listing
 *   shows a blocked state with an unblock action.
 * - placeBid refuses when either side blocked the other.
 * - Blocking ends open offers between the pair: blockUser rejects
 *   every open bid in both directions at block time. acceptBid
 *   re-checks blocks inside its transaction and refuses if either
 *   side blocked the other, so a bid that somehow slipped past the
 *   block-time sweep can never be accepted.
 * - Accepted offers and orders are untouched. A deal already
 *   accepted, paid, or in shipment completes normally; blocking
 *   stops new interaction, it does not strand a paid order.
 * - Ratings still follow completed orders and are not blocked.
 *   Refusing them would let a seller dodge an honest rating by
 *   blocking the buyer after delivery. Rating text passes the
 *   content filter and ratings can be reported and hidden.
 *
 * Privacy: the blocked user is never notified and never told.
 * placeBid and acceptBid refuse with one neutral message that
 * does not reveal who blocked whom, and auto-rejected bids carry
 * no block marker on the bid doc (both parties can read bids).
 * A user also cannot read another user's blocked list, so the
 * seller-blocks-buyer direction stays invisible to the buyer.
 */

/** One neutral refusal for every block guard. It must never say
 * who blocked whom. */
export const BLOCKED_OFFER_MESSAGE = "This offer cannot be placed.";

/** Bounded scan for the block-time bid sweep. One pair rarely
 * holds more than a handful of bids; the cap keeps a pathological
 * account inside one transaction. */
const BID_SWEEP_LIMIT = 100;

function blockedRef(
  db: admin.firestore.Firestore,
  blockerUid: string,
  blockedUid: string
): admin.firestore.DocumentReference {
  return db
    .collection("users")
    .doc(blockerUid)
    .collection("blocked")
    .doc(blockedUid);
}

/**
 * True when either user blocked the other. Plain reads, for
 * handlers outside a transaction (placeBid).
 */
export async function isBlockedEitherWay(
  db: admin.firestore.Firestore,
  uidA: string,
  uidB: string
): Promise<boolean> {
  const [aBlocksB, bBlocksA] = await Promise.all([
    blockedRef(db, uidA, uidB).get(),
    blockedRef(db, uidB, uidA).get(),
  ]);
  return aBlocksB.exists || bBlocksA.exists;
}

/**
 * Transactional variant for acceptBid: both block docs are read
 * inside the caller's transaction, before any writes.
 */
export async function isBlockedEitherWayTx(
  tx: admin.firestore.Transaction,
  db: admin.firestore.Firestore,
  uidA: string,
  uidB: string
): Promise<boolean> {
  const aBlocksB = await tx.get(blockedRef(db, uidA, uidB));
  const bBlocksA = await tx.get(blockedRef(db, uidB, uidA));
  return aBlocksB.exists || bBlocksA.exists;
}

/**
 * Blocks targetUid for the caller. Idempotent: blocking someone
 * already blocked succeeds without double counting.
 *
 * Transaction shape: all reads first (block doc, both user docs,
 * both bid queries), then writes (block doc, counters, bid
 * rejections). Buyer notifications for auto-rejected bids go out
 * after the transaction commits, with neutral wording.
 */
export async function blockUserHandler(
  uid: string,
  input: { targetUid?: string }
): Promise<{ blocked: true; rejectedBids: number }> {
  const { targetUid } = input;
  assertDocId(targetUid, "targetUid");
  if (targetUid === uid) {
    throw new HttpsError(
      "failed-precondition",
      "You cannot block yourself."
    );
  }

  const db = admin.firestore();
  const rejected: Array<{ buyerId: string; amount: number; listingId: string }> =
    [];

  await db.runTransaction(async (tx) => {
    // All reads before all writes.
    const blockDocRef = blockedRef(db, uid, targetUid);
    const blockSnap = await tx.get(blockDocRef);
    const blockerRef = db.collection("users").doc(uid);
    const blockedUserRef = db.collection("users").doc(targetUid);
    const blockerSnap = await tx.get(blockerRef);
    const blockedSnap = await tx.get(blockedUserRef);
    if (!blockedSnap.exists) {
      throw new HttpsError("not-found", "User not found.");
    }
    if (blockSnap.exists) return; // Already blocked, nothing to do.

    // Open bids between the pair, both directions. Single-field
    // queries on buyerId with the seller and status filter in
    // code, so no composite index is needed.
    const asBuyer = await tx.get(
      db.collection("bids").where("buyerId", "==", uid).limit(BID_SWEEP_LIMIT)
    );
    const asSeller = await tx.get(
      db
        .collection("bids")
        .where("buyerId", "==", targetUid)
        .limit(BID_SWEEP_LIMIT)
    );
    const openBetween = [
      ...asBuyer.docs.filter(
        (d) => d.data().sellerId === targetUid && d.data().status === "open"
      ),
      ...asSeller.docs.filter(
        (d) => d.data().sellerId === uid && d.data().status === "open"
      ),
    ];

    // Writes.
    tx.set(blockDocRef, {
      blockedUid: targetUid,
      blockedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    const blocker = blockerSnap.data() ?? {};
    const blockedUser = blockedSnap.data() ?? {};
    tx.update(blockerRef, {
      blockedCount:
        (typeof blocker.blockedCount === "number" ? blocker.blockedCount : 0) +
        1,
    });
    tx.update(blockedUserRef, {
      blockedByCount:
        (typeof blockedUser.blockedByCount === "number"
          ? blockedUser.blockedByCount
          : 0) + 1,
    });
    for (const doc of openBetween) {
      // Status only, no block marker: both parties can read the
      // bid, and the rejection must not reveal the block.
      tx.update(doc.ref, { status: "rejected" });
      rejected.push({
        buyerId: doc.data().buyerId as string,
        amount: doc.data().amount as number,
        listingId: doc.data().listingId as string,
      });
    }
  });

  // Neutral rejection notices, same wording as a seller reject.
  if (rejected.length > 0) {
    const batch = db.batch();
    for (const r of rejected) {
      queueNotification(batch, r.buyerId, {
        type: NotificationType.bidRejected,
        data: { listingId: r.listingId },
        title: "Bid not accepted",
        body: "Your offer was not accepted. The item went to someone else.",
      });
    }
    await batch.commit();
  }

  return { blocked: true as const, rejectedBids: rejected.length };
}

/**
 * Removes a block. Idempotent: unblocking someone who is not
 * blocked succeeds. Offers rejected at block time stay rejected;
 * the buyer may send a fresh offer after unblocking.
 */
export async function unblockUserHandler(
  uid: string,
  input: { targetUid?: string }
): Promise<{ blocked: false }> {
  const { targetUid } = input;
  assertDocId(targetUid, "targetUid");

  const db = admin.firestore();
  await db.runTransaction(async (tx) => {
    // All reads before all writes.
    const blockDocRef = blockedRef(db, uid, targetUid);
    const blockSnap = await tx.get(blockDocRef);
    if (!blockSnap.exists) return;
    const blockerRef = db.collection("users").doc(uid);
    const blockedUserRef = db.collection("users").doc(targetUid);
    const blockerSnap = await tx.get(blockerRef);
    const blockedSnap = await tx.get(blockedUserRef);

    // Writes. Counters floor at zero so historic drift can never
    // push them negative.
    tx.delete(blockDocRef);
    if (blockerSnap.exists) {
      const current = blockerSnap.data()?.blockedCount;
      tx.update(blockerRef, {
        blockedCount: Math.max(
          0,
          (typeof current === "number" ? current : 0) - 1
        ),
      });
    }
    if (blockedSnap.exists) {
      const current = blockedSnap.data()?.blockedByCount;
      tx.update(blockedUserRef, {
        blockedByCount: Math.max(
          0,
          (typeof current === "number" ? current : 0) - 1
        ),
      });
    }
  });

  return { blocked: false as const };
}
