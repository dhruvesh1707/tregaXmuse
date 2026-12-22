import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { assertDocId, assertText } from "./validate";
import { queueNotification, NotificationType } from "./notify";
import { queueMail } from "./mailer";
import {
  AUTO_CONFIRM_MS,
  statusHistoryUpdate,
  SUPPORT_WINDOW_MS,
  supportWindowDeadlineMs,
  supportWindowStartMs,
} from "./orderHistory";
import { queueMetrics, txMetrics } from "./metrics";

/**
 * Post-delivery support: the 72-hour dispute window and seller payout
 * settlement.
 *
 * Delivery rule: courier delivery stamps `courierDeliveredAt`. The
 * 72 hour window starts at `deliveredAt`, set by buyer confirmation
 * or by the 48 hour auto-confirm sweep in `releaseSettlementsHandler`
 * (`deliveredAt = courierDeliveredAt + 48h`, proof
 * `courier_timeout`). A buyer may file as soon as the courier marks
 * delivered: the filing deadline is
 * `(deliveredAt ?? courierDeliveredAt + 48h) + 72h`. Legacy orders
 * with `deliveredAt` already set behave exactly as before.
 *
 * Disputes: after delivery, the buyer has 72 hours to report a problem
 * from the tracking screen (one report per order, doc id = order id).
 * Filing freezes the seller's settlement (`held`) until the admin
 * resolves the report. Resolution in the buyer's favor records a refund
 * (the money itself is returned through the Cashfree dashboard, the
 * reference is recorded here); resolution in the seller's favor releases
 * the settlement immediately, the window's purpose is served once the
 * single allowed report is resolved.
 *
 * Settlement: the payout amount is computed at checkout (`fees.
 * sellerPayout` on the order doc) and the seller's UPI is snapshotted
 * on the listing's private details. The money moves by a manual UPI
 * transfer from the team; this module is the record of that workflow:
 * `pending` (delivered, inside the window) → `eligible` (window passed
 * with no open report, flipped hourly by `releaseSettlements`) → `paid`
 * (admin marks it with a payment reference). `held` while a report is
 * open, `cancelled` when a report resolves in the buyer's favor.
 * Orders delivered before this shipped have no `settlementStatus`; the
 * admin may mark those paid directly from the panel (the legacy path
 * in `markSettlementPaidHandler`).
 */

/** The buyer has 72 hours after the window starts to report a problem. */
const DISPUTE_WINDOW_MS = SUPPORT_WINDOW_MS;

/** Support-window ending notice fires this long before the deadline. */
const SUPPORT_ENDING_LEAD_MS = 24 * 60 * 60 * 1000;

const DISPUTE_REASONS = [
  "not_as_described",
  "damaged",
  "wrong_item",
  "other",
] as const;

function formatINR(amount: number): string {
  return `₹${Math.round(amount).toLocaleString("en-IN")}`;
}

/** Short IST date and time for notification copy, e.g. "21 Dec, 3:30 PM". */
function formatDateTimeIST(ms: number): string {
  return new Intl.DateTimeFormat("en-IN", {
    timeZone: "Asia/Kolkata",
    day: "numeric",
    month: "short",
    hour: "numeric",
    minute: "2-digit",
    hour12: true,
  }).format(new Date(ms));
}

function orderTitle(order: admin.firestore.DocumentData): string {
  return (order.listingTitle as string | undefined) || "the item";
}

function sellerPayoutOf(order: admin.firestore.DocumentData): number {
  const fees = order.fees as { sellerPayout?: number } | undefined;
  return typeof fees?.sellerPayout === "number"
    ? fees.sellerPayout
    : (order.amount as number);
}

/** Buyer files a report against a delivered order, inside the window. */
export async function fileDisputeHandler(
  uid: string,
  input: {
    orderId?: string;
    reason?: string;
    description?: string;
    photoUrls?: unknown;
  }
): Promise<{ filed: true }> {
  const { orderId, reason } = input;
  assertDocId(orderId, "orderId");
  if (
    reason === undefined ||
    !(DISPUTE_REASONS as readonly string[]).includes(reason)
  ) {
    throw new HttpsError("invalid-argument", "Choose a valid reason.");
  }
  const description = assertText(input.description, "description", 10, 1000);
  let photoUrls: string[] = [];
  if (input.photoUrls !== undefined && input.photoUrls !== null) {
    if (!Array.isArray(input.photoUrls) || input.photoUrls.length > 4) {
      throw new HttpsError(
        "invalid-argument",
        "Attach at most 4 photos."
      );
    }
    for (const u of input.photoUrls) {
      if (
        typeof u !== "string" ||
        !u.startsWith("https://") ||
        u.length > 1000
      ) {
        throw new HttpsError("invalid-argument", "Invalid photo URL.");
      }
      photoUrls.push(u);
    }
  }

  const db = admin.firestore();
  const orderRef = db.collection("orders").doc(orderId);
  const orderSnap = await orderRef.get();
  const order = orderSnap.data();
  if (!orderSnap.exists || !order) {
    throw new HttpsError("not-found", "Order not found.");
  }
  if (order.buyerId !== uid) {
    throw new HttpsError("permission-denied", "This order is not yours.");
  }
  if (order.status !== "delivered") {
    throw new HttpsError(
      "failed-precondition",
      "Only delivered orders can be reported."
    );
  }
  // Window check under the delivery rule: the deadline runs from
  // deliveredAt when set, else from the auto-confirm moment
  // (courierDeliveredAt + 48h), so a buyer can always report a
  // problem once the courier says delivered, even before confirming.
  const deadlineMs = supportWindowDeadlineMs(order);
  if (deadlineMs === 0) {
    throw new HttpsError(
      "failed-precondition",
      "This order has no delivery record. Write to contact@trega.in and we will help."
    );
  }
  if (Date.now() > deadlineMs) {
    throw new HttpsError(
      "failed-precondition",
      "The 72 hour support window for this order has closed."
    );
  }

  const disputeRef = db.collection("disputes").doc(orderId);
  await db.runTransaction(async (tx) => {
    // All reads first: re-read the order inside the transaction so a
    // concurrent confirm, resolve, or second filing cannot slip past
    // the checks above.
    const existing = await tx.get(disputeRef);
    const freshSnap = await tx.get(orderRef);
    const fresh = freshSnap.data();
    if (!freshSnap.exists || !fresh) {
      throw new HttpsError("not-found", "Order not found.");
    }
    if (existing.exists) {
      throw new HttpsError(
        "failed-precondition",
        "A report already exists for this order."
      );
    }
    if (fresh.buyerId !== uid || fresh.status !== "delivered") {
      throw new HttpsError(
        "failed-precondition",
        "Only delivered orders can be reported."
      );
    }
    const freshDeadlineMs = supportWindowDeadlineMs(fresh);
    if (freshDeadlineMs === 0 || Date.now() > freshDeadlineMs) {
      throw new HttpsError(
        "failed-precondition",
        "The 72 hour support window for this order has closed."
      );
    }
    // Hold the settlement only when it has not already been paid: a
    // payout that already went out is history, the report still opens
    // and the resolution records the refund without rewriting it.
    const settlementStatus = fresh.settlementStatus as string | undefined;
    const holdSettlement =
      settlementStatus === undefined ||
      settlementStatus === "pending" ||
      settlementStatus === "eligible";
    tx.set(disputeRef, {
      orderId,
      listingId: fresh.listingId as string,
      buyerId: uid,
      sellerId: fresh.sellerId as string,
      amount: fresh.amount as number,
      reason,
      description,
      photoUrls,
      status: "open",
      filedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    // Metrics: the new report counts as filed and open. Holding
    // an eligible settlement also removes its payout from the
    // pending-payout total until resolution.
    txMetrics(tx, {
      disputesTotal: admin.firestore.FieldValue.increment(1),
      disputesOpen: admin.firestore.FieldValue.increment(1),
      ...(settlementStatus === "eligible"
        ? {
            settlementsPendingTotal:
              admin.firestore.FieldValue.increment(-sellerPayoutOf(fresh)),
          }
        : {}),
    });
    tx.update(orderRef, {
      disputeStatus: "open",
      ...(holdSettlement ? { settlementStatus: "held" } : {}),
      ...statusHistoryUpdate({
        status: "dispute_filed",
        by: "buyer",
        note: "The buyer reported a problem. The payout is on hold while the Trega team reviews it.",
      }),
    });
    tx.set(
      db
        .collection("users")
        .doc(fresh.sellerId as string)
        .collection("notifications")
        .doc(),
      {
        type: NotificationType.disputeFiled,
        title: "A buyer reported a problem",
        body: `The buyer reported a problem with “${orderTitle(fresh)}”. Your payout for this order is on hold while the Trega team reviews it.`,
        data: { orderId },
        read: false,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      }
    );
    // Confirm receipt to the buyer. Filing used to notify only the
    // seller, so the buyer had no inbox record that the report landed.
    tx.set(
      db.collection("users").doc(uid).collection("notifications").doc(),
      {
        type: NotificationType.disputeFiled,
        title: "Report received",
        body: `Your report for “${orderTitle(fresh)}” is with the Trega team. We will update you here.`,
        data: { orderId },
        read: false,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      }
    );
  });
  return { filed: true as const };
}

/** Admin resolves an open report: buyer favor (refund) or seller favor. */
export async function resolveDisputeHandler(
  isAdmin: boolean,
  input: {
    orderId?: string;
    decision?: string;
    note?: string;
    refundReference?: string;
  }
): Promise<{ resolved: true }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { orderId, decision } = input;
  assertDocId(orderId, "orderId");
  if (decision !== "buyer" && decision !== "seller") {
    throw new HttpsError(
      "invalid-argument",
      "decision must be 'buyer' or 'seller'."
    );
  }
  const note =
    input.note === undefined ||
    input.note === null ||
    (typeof input.note === "string" && input.note.trim() === "")
      ? null
      : assertText(input.note, "note", 1, 500);
  const refundReference =
    input.refundReference === undefined ||
    input.refundReference === null ||
    (typeof input.refundReference === "string" &&
      input.refundReference.trim() === "")
      ? null
      : assertText(input.refundReference, "refundReference", 1, 100);

  const db = admin.firestore();
  const disputeRef = db.collection("disputes").doc(orderId);
  const disputeSnap = await disputeRef.get();
  if (!disputeSnap.exists) {
    throw new HttpsError("not-found", "No report exists for this order.");
  }
  if (disputeSnap.data()?.status !== "open") {
    throw new HttpsError(
      "failed-precondition",
      "This report is already resolved."
    );
  }
  const orderRef = db.collection("orders").doc(orderId);
  const orderSnap = await orderRef.get();
  const order = orderSnap.data();
  if (!orderSnap.exists || !order) {
    throw new HttpsError("not-found", "Order not found.");
  }

  const buyerFavor = decision === "buyer";
  const title = orderTitle(order);
  const buyerTotal =
    typeof order.buyerTotal === "number"
      ? (order.buyerTotal as number)
      : (order.amount as number);
  // A payout already sent stays sent; the refund is recorded alongside.
  const settlementPaid = order.settlementStatus === "paid";

  const batch = db.batch();
  // Metrics: the report closes. A seller-favour resolution flips
  // the held settlement to eligible, so its payout joins the
  // pending-payout total. A buyer-favour resolution cancels the
  // settlement, which was never counted while held. An already
  // paid settlement changes nothing.
  queueMetrics(batch, {
    disputesOpen: admin.firestore.FieldValue.increment(-1),
    ...(!settlementPaid && !buyerFavor
      ? {
          settlementsPendingTotal:
            admin.firestore.FieldValue.increment(sellerPayoutOf(order)),
        }
      : {}),
  });
  batch.update(disputeRef, {
    status: buyerFavor ? "resolved_buyer" : "resolved_seller",
    resolutionNote: note,
    resolvedAt: admin.firestore.FieldValue.serverTimestamp(),
    ...(refundReference ? { refundReference } : {}),
  });
  batch.update(orderRef, {
    disputeStatus: "resolved",
    ...(settlementPaid
      ? {}
      : {
          settlementStatus: buyerFavor ? "cancelled" : "eligible",
        }),
    ...(buyerFavor
      ? {
          refundStatus: "refunded",
          ...(refundReference ? { refundReference } : {}),
        }
      : {}),
    ...statusHistoryUpdate([
      {
        status: "dispute_resolved",
        by: "admin",
        note: buyerFavor
          ? "The report was resolved in the buyer's favor. A refund was issued."
          : "The report was resolved in the seller's favor.",
      },
      // The settlement flip rides the dispute_resolved notifications
      // below, so no separate settlement_eligible notification is
      // sent here. The history entry still records the flip.
      ...(!settlementPaid
        ? [
            {
              status: buyerFavor
                ? "settlement_cancelled"
                : "settlement_eligible",
              by: "admin" as const,
              note: buyerFavor
                ? "No payout will be sent for this order."
                : "The payout is ready to be sent.",
            },
          ]
        : []),
    ]),
  });
  queueNotification(batch, order.buyerId as string, {
    type: NotificationType.disputeResolved,
    data: { orderId },
    title: "Your report was resolved",
    body: buyerFavor
      ? `We found in your favor for “${title}”. A refund of ${formatINR(buyerTotal)} will reach your original payment method within 5 to 7 business days.`
      : `We reviewed your report for “${title}” and found the order was as described. The seller's payout will proceed.`,
  });
  queueNotification(batch, order.sellerId as string, {
    type: NotificationType.disputeResolved,
    data: { orderId },
    title: "A report was resolved",
    body: buyerFavor
      ? `The report on “${title}” was resolved in the buyer's favor. A refund of ${formatINR(buyerTotal)} was issued and no payout will be sent for this order.`
      : `The report on “${title}” was resolved in your favor. Your payout of ${formatINR(sellerPayoutOf(order))} will proceed.`,
  });
  await batch.commit();
  return { resolved: true as const };
}

/**
 * Admin marks a payout as sent (the UPI transfer itself happens outside
 * this system). Requires `eligible`, except for orders delivered before
 * settlement tracking shipped, which carry no `settlementStatus` and
 * may be marked paid directly once the admin has verified delivery.
 */
export async function markSettlementPaidHandler(
  isAdmin: boolean,
  input: { orderId?: string; reference?: string }
): Promise<{ paid: true }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { orderId } = input;
  assertDocId(orderId, "orderId");
  const reference = assertText(input.reference, "reference", 1, 100);

  const db = admin.firestore();
  const orderRef = db.collection("orders").doc(orderId);
  const orderSnap = await orderRef.get();
  const order = orderSnap.data();
  if (!orderSnap.exists || !order) {
    throw new HttpsError("not-found", "Order not found.");
  }
  const settlementStatus = order.settlementStatus as string | undefined;
  const legacy =
    settlementStatus === undefined &&
    order.status === "delivered" &&
    order.disputeStatus !== "open";
  if (settlementStatus !== "eligible" && !legacy) {
    throw new HttpsError(
      "failed-precondition",
      "This order's payout is not ready to be marked paid."
    );
  }

  const batch = db.batch();
  // Metrics: the payout moves from pending to paid. The legacy
  // path (no settlementStatus) was never counted as pending, so
  // it only joins the paid total.
  queueMetrics(batch, {
    settlementsPaidTotal:
      admin.firestore.FieldValue.increment(sellerPayoutOf(order)),
    ...(settlementStatus === "eligible"
      ? {
          settlementsPendingTotal:
            admin.firestore.FieldValue.increment(-sellerPayoutOf(order)),
        }
      : {}),
  });
  batch.update(orderRef, {
    settlementStatus: "paid",
    settlementPaidAt: admin.firestore.FieldValue.serverTimestamp(),
    settlementReference: reference,
    ...statusHistoryUpdate({
      status: "settlement_paid",
      by: "admin",
      note: `Payout sent. Reference: ${reference}.`,
    }),
  });
  queueNotification(batch, order.sellerId as string, {
    type: NotificationType.settlementPaid,
    data: { orderId },
    title: "Payout sent",
    body: `Your payout of ${formatINR(sellerPayoutOf(order))} for “${orderTitle(order)}” was sent to your UPI. Reference: ${reference}.`,
  });
  // Payout sent mail, same batch as the paid flip. queueMail
  // never throws and skips when the seller has no email on file.
  await queueMail(db, batch, {
    key: `payout_sent:${orderId}:seller`,
    toUid: order.sellerId as string,
    template: "payout_sent",
    orderId,
    variables: {
      itemTitle: orderTitle(order),
      itemPhotoUrl:
        typeof order.listingPhotoUrl === "string"
          ? order.listingPhotoUrl
          : undefined,
      amount: typeof order.amount === "number" ? order.amount : undefined,
      sellerPayout: sellerPayoutOf(order),
      settlementReference: reference,
      orderId,
    },
  });
  await batch.commit();
  return { paid: true as const };
}

/**
 * Hourly order sweep, three jobs in one pass over delivered orders
 * whose settlement is still `pending` (single-field query, in-code
 * filters, no composite index needed). The pending set is
 * self-cleaning: orders leave it when released, held, or paid, so
 * the bounded query cannot starve on old delivered orders.
 *
 * 1. Auto-confirm: `courierDeliveredAt` older than 48 hours with no
 *    `deliveredAt` gets `deliveredAt = courierDeliveredAt + 48h` and
 *    `deliveryProof: "courier_timeout"`, starting the support window
 *    at the auto-confirm moment even when this sweep runs late.
 * 2. Support-window ending: once `deliveredAt + 48h` is reached (24
 *    hours left in the window), notify the buyer once, guarded by
 *    `supportEndingNotifiedAt`. Skipped when a report is open or
 *    resolved, and when the window has already closed.
 * 3. Settlement release: flip `pending` to `eligible` once the 72
 *    hour window has passed with no open report, and tell the seller
 *    the payout is ready.
 *
 * Legacy orders without `deliveredAt` and without
 * `courierDeliveredAt` (delivered before delivery timestamps
 * shipped) are skipped, as before: the admin pays those via the
 * legacy path in `markSettlementPaidHandler`. Batch writes are
 * counted and the run stops before 450 writes; the next hourly run
 * catches the rest.
 */
export async function releaseSettlementsHandler(): Promise<{
  released: number;
  autoConfirmed: number;
  supportEndingNotified: number;
}> {
  const db = admin.firestore();
  const now = Date.now();
  const snap = await db
    .collection("orders")
    .where("settlementStatus", "==", "pending")
    .limit(200)
    .get();
  let released = 0;
  let releasedPayoutTotal = 0;
  let autoConfirmed = 0;
  let supportEndingNotified = 0;
  let writes = 0;
  const batch = db.batch();
  // Auto-confirm also counts the completed order into the buyer and
  // seller aggregates (same marker confirmDelivery uses). User docs
  // are read up front because a batch update on a deleted user doc
  // would fail the whole batch.
  const aggregateUserIds = new Set<string>();
  for (const doc of snap.docs) {
    const o = doc.data();
    if (o.status !== "delivered" || o.aggregatesCounted === true) continue;
    const deliveredMs =
      (o.deliveredAt as admin.firestore.Timestamp | undefined)?.toMillis?.() ??
      0;
    const courierMs =
      (o.courierDeliveredAt as admin.firestore.Timestamp | undefined)
        ?.toMillis?.() ?? 0;
    if (deliveredMs === 0 && courierMs > 0 && now >= courierMs + AUTO_CONFIRM_MS) {
      if (typeof o.sellerId === "string") aggregateUserIds.add(o.sellerId);
      if (typeof o.buyerId === "string") aggregateUserIds.add(o.buyerId);
    }
  }
  const existingUsers = new Set<string>();
  if (aggregateUserIds.size > 0) {
    const userSnaps = await db.getAll(
      ...[...aggregateUserIds].map((id) => db.collection("users").doc(id))
    );
    for (const u of userSnaps) if (u.exists) existingUsers.add(u.id);
  }
  const countAggregates = (
    o: admin.firestore.DocumentData,
    update: Record<string, unknown>
  ): number => {
    if (o.aggregatesCounted === true) return 0;
    update.aggregatesCounted = true;
    let n = 0;
    if (existingUsers.has(o.sellerId as string)) {
      batch.update(db.collection("users").doc(o.sellerId as string), {
        completedSales: admin.firestore.FieldValue.increment(1),
      });
      n++;
    }
    if (existingUsers.has(o.buyerId as string)) {
      batch.update(db.collection("users").doc(o.buyerId as string), {
        completedPurchases: admin.firestore.FieldValue.increment(1),
      });
      n++;
    }
    return n;
  };
  for (const doc of snap.docs) {
    if (writes > 430) break;
    const o = doc.data();
    if (o.status !== "delivered") continue;
    const title = orderTitle(o);
    const buyerId = o.buyerId as string;
    const sellerId = o.sellerId as string;
    const update: Record<string, unknown> = {};
    const history: Array<{
      status: string;
      by: "system";
      note?: string;
    }> = [];

    // Job 1: auto-confirm. Effective window start for the jobs below
    // is computed in memory, so an order auto-confirmed in this run
    // can also release in the same run when the sweep ran very late.
    let windowStartMs = supportWindowStartMs(o);
    const deliveredMs =
      (o.deliveredAt as admin.firestore.Timestamp | undefined)?.toMillis?.() ??
      0;
    const courierMs =
      (o.courierDeliveredAt as admin.firestore.Timestamp | undefined)
        ?.toMillis?.() ?? 0;
    if (deliveredMs === 0 && courierMs > 0 && now >= courierMs + AUTO_CONFIRM_MS) {
      windowStartMs = courierMs + AUTO_CONFIRM_MS;
      update.deliveredAt =
        admin.firestore.Timestamp.fromMillis(windowStartMs);
      update.deliveryProof = "courier_timeout";
      writes += countAggregates(o, update);
      history.push({
        status: "delivery_auto_confirmed",
        by: "system",
        note: "Delivery confirmed automatically 48 hours after courier delivery.",
      });
      const deadlineText = formatDateTimeIST(
        windowStartMs + DISPUTE_WINDOW_MS
      );
      queueNotification(batch, buyerId, {
        type: NotificationType.deliveryConfirmed,
        data: { orderId: doc.id },
        title: "Delivery confirmed",
        body: `Your order for “${title}” was confirmed automatically. You can report a problem until ${deadlineText}.`,
      });
      queueNotification(batch, sellerId, {
        type: NotificationType.deliveryConfirmed,
        data: { orderId: doc.id },
        title: "Delivery confirmed",
        body: `Delivery for “${title}” was confirmed. The 72 hour support window ends ${deadlineText}, after which your payout is released.`,
      });
      writes += 2;
      autoConfirmed++;
    }
    if (windowStartMs === 0) continue;
    const deadlineMs = windowStartMs + DISPUTE_WINDOW_MS;
    const disputeOpen = o.disputeStatus === "open";
    const disputeResolved = o.disputeStatus === "resolved";

    // Job 2: support-window ending notice, once, in the last 24 hours.
    if (
      !disputeOpen &&
      !disputeResolved &&
      !o.supportEndingNotifiedAt &&
      now >= deadlineMs - SUPPORT_ENDING_LEAD_MS &&
      now < deadlineMs
    ) {
      update.supportEndingNotifiedAt =
        admin.firestore.FieldValue.serverTimestamp();
      queueNotification(batch, buyerId, {
        type: NotificationType.supportWindowEnding,
        data: { orderId: doc.id },
        title: "Support window ending soon",
        body: `You can report a problem with “${title}” until ${formatDateTimeIST(deadlineMs)}. After that, the seller payout is released.`,
      });
      writes++;
      supportEndingNotified++;
    }

    // Job 3: settlement release after the window, no open report.
    if (!disputeOpen && now >= deadlineMs) {
      update.settlementStatus = "eligible";
      history.push({
        status: "settlement_eligible",
        by: "system",
        note: "The support window ended with no open report. The payout is ready.",
      });
      queueNotification(batch, sellerId, {
        type: NotificationType.settlementEligible,
        data: { orderId: doc.id },
        title: "Payout ready",
        body: `Your payout of ${formatINR(sellerPayoutOf(o))} for “${title}” is ready. The Trega team will send it to your UPI.`,
      });
      writes++;
      // Payout scheduled mail, same batch as the eligible flip.
      // queueMail never throws and skips when no email is on file.
      const payoutMailQueued = await queueMail(db, batch, {
        key: `payout_scheduled:${doc.id}:seller`,
        toUid: sellerId,
        template: "payout_scheduled",
        orderId: doc.id,
        variables: {
          itemTitle: title,
          itemPhotoUrl:
            typeof o.listingPhotoUrl === "string"
              ? o.listingPhotoUrl
              : undefined,
          amount: typeof o.amount === "number" ? o.amount : undefined,
          sellerPayout: sellerPayoutOf(o),
          orderId: doc.id,
        },
      });
      if (payoutMailQueued) writes++;
      released++;
      releasedPayoutTotal += sellerPayoutOf(o);
    }

    if (history.length > 0) {
      Object.assign(update, statusHistoryUpdate(history));
    }
    if (Object.keys(update).length > 0) {
      batch.update(
        doc.ref,
        update as admin.firestore.UpdateData<admin.firestore.DocumentData>
      );
      writes++;
    }
  }
  // Held orders (an open report froze the payout) sit outside the
  // pending query above, but the auto-confirm rule still applies to
  // them: a buyer who reports a problem before confirming must not
  // leave deliveredAt unset forever. Confirm the delivery clock
  // only; the payout stays held until the report resolves.
  if (writes <= 430) {
    const heldSnap = await db
      .collection("orders")
      .where("settlementStatus", "==", "held")
      .limit(100)
      .get();
    // Held auto-confirm candidates need the same user-existence
    // pre-read before their aggregate increments join the batch.
    const heldUserIds = new Set<string>();
    for (const doc of heldSnap.docs) {
      const o = doc.data();
      if (o.status !== "delivered" || o.aggregatesCounted === true) continue;
      const deliveredMs =
        (o.deliveredAt as admin.firestore.Timestamp | undefined)
          ?.toMillis?.() ?? 0;
      const courierMs =
        (o.courierDeliveredAt as admin.firestore.Timestamp | undefined)
          ?.toMillis?.() ?? 0;
      if (deliveredMs === 0 && courierMs > 0 && now >= courierMs + AUTO_CONFIRM_MS) {
        if (typeof o.sellerId === "string") heldUserIds.add(o.sellerId);
        if (typeof o.buyerId === "string") heldUserIds.add(o.buyerId);
      }
    }
    const unknownHeldUsers = [...heldUserIds].filter(
      (id) => !existingUsers.has(id)
    );
    if (unknownHeldUsers.length > 0) {
      const heldUserSnaps = await db.getAll(
        ...unknownHeldUsers.map((id) => db.collection("users").doc(id))
      );
      for (const u of heldUserSnaps) if (u.exists) existingUsers.add(u.id);
    }
    for (const doc of heldSnap.docs) {
      if (writes > 430) break;
      const o = doc.data();
      if (o.status !== "delivered") continue;
      const deliveredMs =
        (o.deliveredAt as admin.firestore.Timestamp | undefined)
          ?.toMillis?.() ?? 0;
      const courierMs =
        (o.courierDeliveredAt as admin.firestore.Timestamp | undefined)
          ?.toMillis?.() ?? 0;
      if (deliveredMs > 0 || courierMs === 0) continue;
      if (now < courierMs + AUTO_CONFIRM_MS) continue;
      const windowStartMs = courierMs + AUTO_CONFIRM_MS;
      const heldUpdate: Record<string, unknown> = {};
      writes += countAggregates(o, heldUpdate);
      batch.update(doc.ref, {
        ...heldUpdate,
        deliveredAt: admin.firestore.Timestamp.fromMillis(windowStartMs),
        deliveryProof: "courier_timeout",
        ...statusHistoryUpdate({
          status: "delivery_auto_confirmed",
          by: "system",
          note: "Delivery confirmed automatically 48 hours after courier delivery. The payout stays on hold while the report is reviewed.",
        }),
      });
      queueNotification(batch, o.buyerId as string, {
        type: NotificationType.deliveryConfirmed,
        data: { orderId: doc.id },
        title: "Delivery confirmed",
        body: `Delivery for “${orderTitle(o)}” was confirmed automatically. Your report stays under review.`,
      });
      queueNotification(batch, o.sellerId as string, {
        type: NotificationType.deliveryConfirmed,
        data: { orderId: doc.id },
        title: "Delivery confirmed",
        body: `Delivery for “${orderTitle(o)}” was confirmed automatically. Your payout stays on hold while the report is reviewed.`,
      });
      writes += 3;
      autoConfirmed++;
    }
  }
  // Metrics: every payout released in this run joins the
  // pending-payout total in one increment.
  if (releasedPayoutTotal > 0) {
    queueMetrics(batch, {
      settlementsPendingTotal:
        admin.firestore.FieldValue.increment(releasedPayoutTotal),
    });
    writes++;
  }
  if (writes > 0) await batch.commit();
  return { released, autoConfirmed, supportEndingNotified };
}
