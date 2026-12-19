import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import { assertDocId } from "./validate";

/**
 * Operational alerts for the admin dashboard. An hourly sweep looks
 * for orders and disputes that are stuck in a state a human should
 * see, and writes one adminAlerts doc per problem.
 *
 * There is no mail path in Cloud Functions (no nodemailer, mailgun,
 * sendgrid or Trigger Email extension anywhere in the backend), so
 * alerts surface in the admin panel only: the Dashboard attention
 * strip and the alerts list. No paid alerting service is used.
 *
 * Dedupe: dedupeKey is `${type}:${refId}`. The sweep queries by
 * dedupeKey (single field) and filters status in code; while an
 * alert with that key is open, later sweeps only refresh its
 * lastSeenAt and message. Acknowledging an alert closes the dedupe
 * window: if the problem is still present on the next sweep, a
 * fresh alert opens, which is the correct signal that the ack did
 * not fix it.
 */

export type OpsAlertType =
  | "shipment_failed"
  | "payment_stuck"
  | "webhook_silent"
  | "dispute_ageing"
  | "referral_fraud";

const HOUR_MS = 60 * 60 * 1000;
const SHIPMENT_FAILED_AFTER_MS = HOUR_MS;
const PAYMENT_STUCK_GRACE_MS = 2 * HOUR_MS;
const WEBHOOK_SILENT_AFTER_MS = HOUR_MS;
const DISPUTE_AGEING_AFTER_MS = 48 * HOUR_MS;

function tsMs(v: unknown): number {
  return (v as admin.firestore.Timestamp | undefined)?.toMillis?.() ?? 0;
}

/** When the shipment last failed, from the order timeline. Falls
 * back to paidAt, then createdAt, for orders whose failure predates
 * statusHistory. Returns 0 when no clock exists. */
function shipmentFailedAtMs(order: admin.firestore.DocumentData): number {
  const history = Array.isArray(order.statusHistory)
    ? (order.statusHistory as Array<Record<string, unknown>>)
    : [];
  let latest = 0;
  for (const entry of history) {
    if (entry.status === "shipment_failed") {
      latest = Math.max(latest, tsMs(entry.at));
    }
  }
  if (latest > 0) return latest;
  return tsMs(order.paidAt) || tsMs(order.createdAt);
}

/** Creates the alert, or refreshes the open one with the same
 * dedupeKey. Returns true when a new alert was created. */
export async function raiseAlert(
  db: admin.firestore.Firestore,
  alert: {
    type: OpsAlertType;
    severity: "high" | "medium";
    refId: string;
    message: string;
  }
): Promise<boolean> {
  const dedupeKey = `${alert.type}:${alert.refId}`;
  const existing = await db
    .collection("adminAlerts")
    .where("dedupeKey", "==", dedupeKey)
    .limit(5)
    .get();
  const open = existing.docs.find((d) => d.data().status === "open");
  if (open) {
    await open.ref.update({
      message: alert.message,
      lastSeenAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    return false;
  }
  await db.collection("adminAlerts").doc().set({
    type: alert.type,
    severity: alert.severity,
    refId: alert.refId,
    message: alert.message,
    status: "open",
    dedupeKey,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
    lastSeenAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  return true;
}

/**
 * Hourly sweep. Each check uses a single-field query plus in-code
 * filters (no composite indexes) and bounded limits. Returns how
 * many new alerts were raised per type.
 */
export async function opsAlertSweepHandler(): Promise<{
  raised: Record<string, number>;
}> {
  const db = admin.firestore();
  const now = Date.now();
  const raised: Record<string, number> = {};
  const raise = async (
    type: OpsAlertType,
    severity: "high" | "medium",
    refId: string,
    message: string
  ): Promise<void> => {
    if (await raiseAlert(db, { type, severity, refId, message })) {
      raised[type] = (raised[type] ?? 0) + 1;
    }
  };

  // 1. Shipment booking failed more than an hour ago and still not
  // retried successfully (shipmentStatus stays failed until a retry
  // claims it).
  const failedSnap = await db
    .collection("orders")
    .where("shipmentStatus", "==", "failed")
    .limit(100)
    .get();
  for (const doc of failedSnap.docs) {
    const o = doc.data();
    const failedMs = shipmentFailedAtMs(o);
    if (failedMs === 0 || now - failedMs < SHIPMENT_FAILED_AFTER_MS) continue;
    const hours = Math.floor((now - failedMs) / HOUR_MS);
    await raise(
      "shipment_failed",
      "high",
      doc.id,
      `Shipment booking failed ${hours}h ago for order ${doc.id} and has not been retried successfully. The seller is holding the parcel.`
    );
  }

  // 2. Payment window passed more than 2 hours ago but the order is
  // still placed and unpaid. expireAcceptances should have
  // cancelled it; a survivor means the expiry sweep missed it (for
  // example an order whose bid vanished).
  const placedSnap = await db
    .collection("orders")
    .where("status", "==", "placed")
    .limit(200)
    .get();
  for (const doc of placedSnap.docs) {
    const o = doc.data();
    const paymentStatus = o.paymentStatus as string | undefined;
    if (
      paymentStatus !== "PENDING" &&
      paymentStatus !== "FAILED" &&
      paymentStatus !== "USER_DROPPED"
    ) {
      continue;
    }
    const deadlineMs = tsMs(o.paymentDeadline);
    if (deadlineMs === 0 || now < deadlineMs + PAYMENT_STUCK_GRACE_MS) continue;
    const hours = Math.floor((now - deadlineMs) / HOUR_MS);
    await raise(
      "payment_stuck",
      "medium",
      doc.id,
      `Order ${doc.id} is still unpaid (${paymentStatus}) ${hours}h after its payment deadline. The expiry sweep should have cancelled it.`
    );
  }

  // 3. Paid more than an hour ago, still placed, and no shipment
  // state at all: onOrderPaid never ran or never landed, the
  // webhook-silent heuristic. awaiting_parcel and manual count as
  // progress (the paid trigger ran), failed has its own alert.
  const paidSnap = await db
    .collection("orders")
    .where("paymentStatus", "==", "SUCCESS")
    .limit(200)
    .get();
  for (const doc of paidSnap.docs) {
    const o = doc.data();
    if (o.status !== "placed") continue;
    if (o.shipmentStatus) continue;
    const paidMs = tsMs(o.paidAt);
    if (paidMs === 0 || now - paidMs < WEBHOOK_SILENT_AFTER_MS) continue;
    const hours = Math.floor((now - paidMs) / HOUR_MS);
    await raise(
      "webhook_silent",
      "high",
      doc.id,
      `Order ${doc.id} was paid ${hours}h ago but has no shipment state. The paid-order trigger may not have run; check the order and retry the shipment.`
    );
  }

  // 4. Disputes open longer than 48 hours. The seller payout stays
  // held until resolution, so ageing disputes are money waiting.
  const disputesSnap = await db
    .collection("disputes")
    .where("status", "==", "open")
    .limit(100)
    .get();
  for (const doc of disputesSnap.docs) {
    const filedMs = tsMs(doc.data().filedAt);
    if (filedMs === 0 || now - filedMs < DISPUTE_AGEING_AFTER_MS) continue;
    const hours = Math.floor((now - filedMs) / HOUR_MS);
    await raise(
      "dispute_ageing",
      "medium",
      doc.id,
      `The report on order ${doc.id} has been open for ${hours}h. The seller payout is on hold until it is resolved.`
    );
  }

  // 5. Referral payouts held by a fraud flag (duplicate UPI) still
  // waiting for an admin decision.
  const payoutsSnap = await db
    .collection("referralPayouts")
    .where("status", "==", "pending_details")
    .limit(100)
    .get();
  for (const doc of payoutsSnap.docs) {
    const flags = doc.data().fraudFlags;
    if (!Array.isArray(flags) || flags.length === 0) continue;
    await raise(
      "referral_fraud",
      "medium",
      doc.id,
      `Referral payout ${doc.id} is held with fraud flag ${flags.join(", ")}. Review it in the referrals queue before paying.`
    );
  }

  // 6. Blocked referral attempts carrying fraud flags (duplicate
  // identity, self-referral). They never earn and never consume a
  // referrer cap slot; the alert puts the attempt in front of an
  // admin.
  const blockedReferralsSnap = await db
    .collection("referrals")
    .where("status", "==", "blocked")
    .limit(100)
    .get();
  for (const doc of blockedReferralsSnap.docs) {
    const flags = doc.data().fraudFlags;
    if (!Array.isArray(flags) || flags.length === 0) continue;
    await raise(
      "referral_fraud",
      "medium",
      doc.id,
      `Referral for invitee ${doc.id} was blocked with fraud flag ${flags.join(", ")}. Review it in the referrals queue.`
    );
  }

  logger.info("opsAlertSweep finished", { raised });
  return { raised };
}

/** Admin acknowledges an alert. Idempotent: acknowledging an
 * already acknowledged alert returns success without rewriting it. */
export async function ackAdminAlertHandler(
  isAdmin: boolean,
  adminUid: string,
  input: { alertId?: string }
): Promise<{ acknowledged: true }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { alertId } = input;
  assertDocId(alertId, "alertId");

  const db = admin.firestore();
  const ref = db.collection("adminAlerts").doc(alertId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Alert not found.");
  if (snap.data()?.status === "acknowledged") {
    return { acknowledged: true as const };
  }
  await ref.update({
    status: "acknowledged",
    acknowledgedAt: admin.firestore.FieldValue.serverTimestamp(),
    acknowledgedBy: adminUid,
  });
  return { acknowledged: true as const };
}
