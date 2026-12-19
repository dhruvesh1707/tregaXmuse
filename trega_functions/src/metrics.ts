import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";

/**
 * Maintained metrics counters for the admin dashboard, one doc:
 * metricsCounters/global.
 *
 * Counters are maintained with FieldValue.increment in the same
 * batches and transactions that flip the underlying state, so the
 * dashboard reads one doc instead of scanning collections:
 *
 * - listingsLive / listingsPending: adjusted on every listing status
 *   transition by onListingUpdateHandler (marketplace.ts), which sees
 *   the before and after status of every flip (publish checks, admin
 *   review, ban takedowns, price-edit routing, payment sold flips,
 *   serial rechecks), and on the delete paths, which no update
 *   trigger can see.
 * - offersTotal: incremented by placeBid when a bid is written.
 * - ordersByStatus: a map keyed by order status. acceptBid counts
 *   the new order as placed; onOrderPaidHandler (the orders
 *   onDocumentUpdated trigger) applies every later status diff, so
 *   courier, admin and sweep transitions all count exactly once.
 * - gmvPaid: sum of order.amount for completed sales, incremented
 *   once in applyPaymentSuccess and guarded by the metricsCounted
 *   marker on the order.
 * - paidOrders: count of those same completed sales (paymentStatus
 *   SUCCESS, excluding late payments awaiting manual refund),
 *   incremented with gmvPaid under the same marker. It is the
 *   dispute-rate denominator. A late payment on a cancelled order is
 *   excluded: that money is pending a manual refund, not a sale.
 * - disputesTotal / disputesOpen: fileDispute and resolveDispute.
 * - settlementsPendingTotal: sum of sellerPayout over orders whose
 *   settlement is eligible and unpaid. Added on every eligible flip
 *   (releaseSettlements, seller-favour dispute resolution), removed
 *   when a dispute holds an eligible settlement, and removed when
 *   the admin marks the payout paid.
 * - settlementsPaidTotal: sum of sellerPayout over paid settlements,
 *   added by markSettlementPaid (including the legacy path for
 *   orders that predate settlement tracking).
 *
 * Counters can drift: account deletion removes listings and orders
 * outside these paths, and a crashed batch can skip an increment.
 * recomputeMetrics (admin) rebuilds every counter from bounded
 * scans and stamps recomputedAt; the dashboard labels the numbers
 * as all-time maintained counters with that recompute time.
 */

export function metricsRef(
  db: admin.firestore.Firestore
): admin.firestore.DocumentReference {
  return db.collection("metricsCounters").doc("global");
}

/** Queues counter increments on a batch. Creates the doc on first
 * use via merge, so no seeding step is needed. */
export function queueMetrics(
  batch: admin.firestore.WriteBatch,
  fields: Record<string, admin.firestore.FieldValue>
): void {
  batch.set(
    metricsRef(admin.firestore()),
    {
      ...fields,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );
}

/** Same as queueMetrics, for use inside a transaction. */
export function txMetrics(
  tx: admin.firestore.Transaction,
  fields: Record<string, admin.firestore.FieldValue>
): void {
  tx.set(
    metricsRef(admin.firestore()),
    {
      ...fields,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );
}

const inc = (n: number) => admin.firestore.FieldValue.increment(n);

/** Adjusts listingsLive / listingsPending for one status transition.
 * No-ops when neither side is live or pending. */
export function queueListingStatusDelta(
  batch: admin.firestore.WriteBatch,
  from: string | undefined,
  to: string | undefined
): void {
  const fields: Record<string, admin.firestore.FieldValue> = {};
  if (from === "live" && to !== "live") fields.listingsLive = inc(-1);
  if (to === "live" && from !== "live") fields.listingsLive = inc(1);
  if (from === "pending" && to !== "pending") fields.listingsPending = inc(-1);
  if (to === "pending" && from !== "pending") fields.listingsPending = inc(1);
  if (Object.keys(fields).length > 0) queueMetrics(batch, fields);
}

/** Adjusts ordersByStatus for one transition. Pass from = null for
 * a newly created order. */
export function queueOrderStatusDelta(
  batch: admin.firestore.WriteBatch,
  from: string | null | undefined,
  to: string | undefined
): void {
  if (!to || from === to) return;
  const byStatus: Record<string, admin.firestore.FieldValue> = {};
  if (from) byStatus[from] = inc(-1);
  byStatus[to] = inc(1);
  batch.set(
    metricsRef(admin.firestore()),
    {
      ordersByStatus: byStatus,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );
}

/** Same as queueOrderStatusDelta, for use inside a transaction. */
export function txOrderStatusDelta(
  tx: admin.firestore.Transaction,
  from: string | null | undefined,
  to: string | undefined
): void {
  if (!to || from === to) return;
  const byStatus: Record<string, admin.firestore.FieldValue> = {};
  if (from) byStatus[from] = inc(-1);
  byStatus[to] = inc(1);
  tx.set(
    metricsRef(admin.firestore()),
    {
      ordersByStatus: byStatus,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );
}

/** The seller payout recorded on an order (fees.sellerPayout, with
 * the agreed amount as the legacy fallback). Mirrors sellerPayoutOf
 * in disputes.ts. */
export function payoutAmountOf(order: admin.firestore.DocumentData): number {
  const fees = order.fees as { sellerPayout?: number } | undefined;
  if (typeof fees?.sellerPayout === "number") return fees.sellerPayout;
  return typeof order.amount === "number" ? order.amount : 0;
}

const RECOMPUTE_SCAN_LIMIT = 2000;

/**
 * Admin: rebuilds metricsCounters/global from bounded scans. The
 * scans are capped (2000 docs per collection) and the result
 * reports whether a cap was hit, so a truncated rebuild is never
 * mistaken for an exact one. offersTotal uses the count()
 * aggregation when the Admin SDK supports it, with a bounded scan
 * as fallback. The metricsCounted markers on orders are left
 * alone: recompute sets absolute values, and the markers only
 * guard future increments.
 */
export async function recomputeMetricsHandler(
  isAdmin: boolean
): Promise<Record<string, unknown>> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const db = admin.firestore();

  const listingsSnap = await db
    .collection("listings")
    .limit(RECOMPUTE_SCAN_LIMIT)
    .get();
  let listingsLive = 0;
  let listingsPending = 0;
  for (const doc of listingsSnap.docs) {
    const s = doc.data().status;
    if (s === "live") listingsLive++;
    else if (s === "pending") listingsPending++;
  }

  const ordersSnap = await db
    .collection("orders")
    .limit(RECOMPUTE_SCAN_LIMIT)
    .get();
  const ordersByStatus: Record<string, number> = {};
  let gmvPaid = 0;
  let paidOrders = 0;
  let settlementsPendingTotal = 0;
  let settlementsPaidTotal = 0;
  for (const doc of ordersSnap.docs) {
    const o = doc.data();
    const status = typeof o.status === "string" ? o.status : "unknown";
    ordersByStatus[status] = (ordersByStatus[status] ?? 0) + 1;
    // Same gmv definition as applyPaymentSuccess: a completed sale,
    // not a late payment awaiting manual refund.
    if (
      o.paymentStatus === "SUCCESS" &&
      o.latePaymentAfterCancel !== true &&
      typeof o.amount === "number"
    ) {
      gmvPaid += o.amount;
      paidOrders++;
    }
    if (o.settlementStatus === "eligible") {
      settlementsPendingTotal += payoutAmountOf(o);
    } else if (o.settlementStatus === "paid") {
      settlementsPaidTotal += payoutAmountOf(o);
    }
  }

  const disputesSnap = await db
    .collection("disputes")
    .limit(RECOMPUTE_SCAN_LIMIT)
    .get();
  let disputesOpen = 0;
  for (const doc of disputesSnap.docs) {
    if (doc.data().status === "open") disputesOpen++;
  }

  let offersTotal = 0;
  let offersTruncated = false;
  try {
    const countSnap = await db.collection("bids").count().get();
    offersTotal = countSnap.data().count;
  } catch (e) {
    logger.warn("recomputeMetrics: bids count() failed, bounded scan", {
      error: String(e),
    });
    const bidsSnap = await db
      .collection("bids")
      .limit(RECOMPUTE_SCAN_LIMIT)
      .get();
    offersTotal = bidsSnap.size;
    offersTruncated = bidsSnap.size >= RECOMPUTE_SCAN_LIMIT;
  }

  const truncated =
    listingsSnap.size >= RECOMPUTE_SCAN_LIMIT ||
    ordersSnap.size >= RECOMPUTE_SCAN_LIMIT ||
    disputesSnap.size >= RECOMPUTE_SCAN_LIMIT ||
    offersTruncated;

  const counters = {
    listingsLive,
    listingsPending,
    offersTotal,
    ordersByStatus,
    gmvPaid,
    paidOrders,
    disputesTotal: disputesSnap.size,
    disputesOpen,
    settlementsPendingTotal,
    settlementsPaidTotal,
  };
  await metricsRef(db).set({
    ...counters,
    recomputedAt: admin.firestore.FieldValue.serverTimestamp(),
    recomputeTruncated: truncated,
    recomputeScanned: {
      listings: listingsSnap.size,
      orders: ordersSnap.size,
      disputes: disputesSnap.size,
    },
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  logger.info("recomputeMetrics finished", { ...counters, truncated });
  return { ...counters, truncated };
}
