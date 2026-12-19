import * as admin from "firebase-admin";

/**
 * Order status history and forward-transition guards.
 *
 * Every order status or paymentStatus transition appends one entry to
 * `orders/{id}.statusHistory`, an array of
 * `{status, at, by, note?}`. The app timeline reads this array and
 * falls back to the older single fields (createdAt, paidAt,
 * deliveredAt, parcelDeadline) for orders created before history
 * existed. Orders have few transitions, so the array stays small and
 * the Firestore 1 MB document limit is not a concern here.
 *
 * Entry times use `admin.firestore.Timestamp.now()` instead of
 * `FieldValue.serverTimestamp()`: server timestamps cannot be used
 * reliably inside `arrayUnion` object values, while a client-side
 * Timestamp computed on the server at write time is stored as a real
 * timestamp value inside the array element. The clock is the Cloud
 * Functions server clock, so entries stay ordered with the writes
 * that produced them.
 */

export type StatusHistoryBy =
  | "system"
  | "buyer"
  | "seller"
  | "admin"
  | "courier";

export interface StatusHistoryEntryInput {
  status: string;
  by: StatusHistoryBy;
  note?: string;
  /** Optional explicit entry time. Callers that already hold a
   * Timestamp (marketplace.ts, admin.ts) may pass it; otherwise the
   * entry is stamped at write time. */
  at?: admin.firestore.Timestamp;
}

/** One stored history element, ready for `arrayUnion` or a doc set. */
export function statusHistoryEntry(
  entry: StatusHistoryEntryInput,
  at?: admin.firestore.Timestamp
): Record<string, unknown> {
  return {
    status: entry.status,
    at: at ?? entry.at ?? admin.firestore.Timestamp.now(),
    by: entry.by,
    ...(entry.note ? { note: entry.note.slice(0, 500) } : {}),
  };
}

/**
 * Update fragment that appends one or more entries. Spread it into a
 * batch, transaction, or direct update that already writes the order
 * doc, so the transition and its history land in the same write.
 */
export function statusHistoryUpdate(
  entries: StatusHistoryEntryInput | StatusHistoryEntryInput[]
): Record<string, unknown> {
  const list = Array.isArray(entries) ? entries : [entries];
  return {
    statusHistory: admin.firestore.FieldValue.arrayUnion(
      ...list.map((e) => statusHistoryEntry(e))
    ),
  };
}

/** Initial `statusHistory` array value for a newly created order doc. */
export function initialStatusHistory(
  entries: StatusHistoryEntryInput | StatusHistoryEntryInput[]
): Record<string, unknown>[] {
  const list = Array.isArray(entries) ? entries : [entries];
  const at = admin.firestore.Timestamp.now();
  return list.map((e) => statusHistoryEntry(e, at));
}

/**
 * Appends one history entry on a write batch or transaction. The
 * contract signature takes a WriteBatch; marketplace.ts also calls
 * it with a transaction (buyer delivery confirm), so the writer
 * parameter accepts either. Both expose the same update shape.
 */
export function appendStatusHistory(
  batch: admin.firestore.WriteBatch | admin.firestore.Transaction,
  ref: admin.firestore.DocumentReference,
  entry: {
    status: string;
    by: StatusHistoryBy;
    note?: string;
    at?: admin.firestore.Timestamp;
  }
): void {
  (batch as admin.firestore.WriteBatch).update(
    ref,
    statusHistoryUpdate(entry) as admin.firestore.UpdateData<admin.firestore.DocumentData>
  );
}

/** Transaction variant of `appendStatusHistory`. */
export function appendStatusHistoryTx(
  tx: admin.firestore.Transaction,
  ref: admin.firestore.DocumentReference,
  entry: {
    status: string;
    by: StatusHistoryBy;
    note?: string;
    at?: admin.firestore.Timestamp;
  }
): void {
  tx.update(
    ref,
    statusHistoryUpdate(
      entry
    ) as admin.firestore.UpdateData<admin.firestore.DocumentData>
  );
}

/** Forward-only rank for order `status` values. Terminal states rank
 * highest so a late courier scan can still close an order, but a
 * terminal current status never moves again (see the guard below). */
export const ORDER_STATUS_RANK: Record<string, number> = {
  placed: 0,
  pickup_scheduled: 1,
  picked_up: 2,
  in_transit: 3,
  out_for_delivery: 4,
  delivered: 5,
  cancelled: 99,
  returned: 99,
};

/** Forward-only rank for `shipmentStatus` booking states. `failed`
 * and `manual` share the booking rank: a retry moves `failed` back
 * to `creating` through the claim transactions, never through this
 * guard, which is for courier-driven progress. */
export const SHIPMENT_STATUS_RANK: Record<string, number> = {
  awaiting_parcel: 0,
  creating: 1,
  failed: 1,
  manual: 1,
  pickup_scheduled: 2,
  picked_up: 3,
  in_transit: 4,
  out_for_delivery: 5,
  delivered: 6,
};

const TERMINAL_ORDER_STATUSES = new Set([
  "delivered",
  "cancelled",
  "returned",
]);

/**
 * True when `next` is a legal forward move from `current` under the
 * given rank map. Same-status repeats are not transitions. A
 * terminal current status (delivered, cancelled, returned) never
 * moves. Terminal next states (rank 99, courier cancel or return)
 * are allowed from any non-terminal current status.
 */
export function isForwardTransition(
  current: string,
  next: string,
  ranks: Record<string, number> = ORDER_STATUS_RANK
): boolean {
  if (!next || next === current) return false;
  if (TERMINAL_ORDER_STATUSES.has(current)) return false;
  const curRank = ranks[current] ?? 0;
  const newRank = ranks[next] ?? 0;
  return newRank > curRank || newRank === 99;
}

/**
 * Guard form of `isForwardTransition`, named by the feature
 * contract. It returns the verdict instead of throwing: webhook
 * handlers must answer 200 and simply ignore stale scans, never
 * fail the delivery.
 */
export function assertForwardTransition(
  current: string,
  next: string,
  ranks: Record<string, number> = ORDER_STATUS_RANK
): boolean {
  return isForwardTransition(current, next, ranks);
}

/** Buyer confirmation window after the courier marks delivered. */
export const AUTO_CONFIRM_MS = 48 * 60 * 60 * 1000;

/** Support (dispute) window length, unchanged by the delivery rule. */
export const SUPPORT_WINDOW_MS = 72 * 60 * 60 * 1000;

function timestampMs(value: unknown): number {
  const ts = value as admin.firestore.Timestamp | undefined;
  return ts?.toMillis?.() ?? 0;
}

/**
 * When the 72 hour support window starts for an order, in epoch ms,
 * or 0 when delivery has not happened yet. Buyer confirm sets
 * `deliveredAt` at confirm time; without a confirm, the window
 * starts at courier delivery plus 48 hours (the auto-confirm rule).
 * Legacy orders carry only `deliveredAt` and behave as before.
 */
export function supportWindowStartMs(
  order: admin.firestore.DocumentData
): number {
  const deliveredMs = timestampMs(order.deliveredAt);
  if (deliveredMs > 0) return deliveredMs;
  const courierMs = timestampMs(order.courierDeliveredAt);
  return courierMs > 0 ? courierMs + AUTO_CONFIRM_MS : 0;
}

/** Support window deadline in epoch ms, or 0 before delivery. */
export function supportWindowDeadlineMs(
  order: admin.firestore.DocumentData
): number {
  const start = supportWindowStartMs(order);
  return start > 0 ? start + SUPPORT_WINDOW_MS : 0;
}
