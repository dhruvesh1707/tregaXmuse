import * as admin from "firebase-admin";
import { createHmac, timingSafeEqual } from "crypto";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import { assertDocId, assertPhone } from "./validate";
import { queueNotification, NotificationType } from "./notify";
import { queueMail } from "./mailer";
import {
  initialStatusHistory,
  statusHistoryUpdate,
} from "./orderHistory";
import { queueMetrics } from "./metrics";
import {
  CASHFREE_API_VERSION,
  CASHFREE_APP_ID,
  CASHFREE_ENV,
  CASHFREE_SECRET_KEY,
  cashfreeBase,
} from "./config";

/** Cashfree wants a plain Indian mobile for `customer_phone`.
 * The stored user phone is E.164 (or a legacy bare 10 digits), so
 * reduce it to the 10-digit form; anything that does not reduce
 * to a valid Indian mobile falls back to a placeholder rather
 * than failing the payment session. */
function cashfreePhone(stored: unknown): string {
  const digits = String(stored ?? "").replace(/\D/g, "");
  const ten =
    digits.length === 12 && digits.startsWith("91")
      ? digits.slice(2)
      : digits.length === 10
        ? digits
        : "";
  return /^[6-9]\d{9}$/.test(ten) ? ten : "9999999999";
}

export type PaymentStatus =
  | "PENDING"
  | "SUCCESS"
  | "FAILED"
  | "USER_DROPPED"
  | "CANCELLED";

/**
 * Public URL of the `cashfreeWebhook` function, Cashfree POSTs payment
 * updates here. NOTE: v2 (Cloud Run) functions live at the REGIONAL
 * cloudfunctions.net host. The old `https://<project>.cloudfunctions.net`
 * pattern does NOT route to them, so webhooks sent there silently never
 * arrive and orders would stay PENDING forever.
 */
const CASHFREE_WEBHOOK_URL =
  "https://asia-south1-tregaxmuse.cloudfunctions.net/cashfreeWebhook";
export type OrderStatus =
  | "placed"
  | "pickup_scheduled"
  | "picked_up"
  | "in_transit"
  | "out_for_delivery"
  | "delivered"
  | "cancelled"
  | "returned";

interface CashfreeOrderResponse {
  cf_order_id: number;
  order_id: string;
  payment_session_id: string;
  order_status: string;
}

// Bundled fallback for the `config/delivery` doc (mirrors the app's
// ExpressDeliveryConfig.defaults). The console-owned `config/delivery` doc
// ({enabled, expressCities[], cutoffHour}) overrides this when present.
const EXPRESS_CITIES_FALLBACK = [
  "mumbai",
  "delhi",
  "new delhi",
  "bengaluru",
  "bangalore",
  "hyderabad",
  "chennai",
  "pune",
  "kolkata",
  "ahmedabad",
];

const normCity = (s?: string) => (s ?? "").trim().toLowerCase();

/**
 * Throws unless Trega Express can actually do next-day for this order:
 * the listing's city must be an express city AND match the buyer's
 * delivery city. The client can never force `express` past this.
 */
async function assertExpressEligible(
  db: admin.firestore.Firestore,
  listingRef: admin.firestore.DocumentReference,
  buyerCity?: string,
  buyerLat?: unknown,
  buyerLng?: unknown
): Promise<void> {
  const fail = () =>
    new HttpsError(
      "failed-precondition",
      "Express delivery is not available for this order."
    );
  const cfgSnap = await db.collection("config").doc("delivery").get();
  const cfg = cfgSnap.data();
  if (cfg?.enabled === false) throw fail();
  const cities: string[] = Array.isArray(cfg?.expressCities)
    ? (cfg.expressCities as string[]).map(normCity)
    : EXPRESS_CITIES_FALLBACK;
  const listingSnap = await listingRef.get();
  const listingData = listingSnap.data();
  const listingCity = normCity(listingData?.city as string | undefined);
  const buyer = normCity(buyerCity);
  if (!listingCity || !buyer || !cities.includes(listingCity)) throw fail();
  if (listingCity === buyer) return;
  // Distance path: when the buyer shared a location and the listing
  // carries pickup coordinates, same-city is not required; the
  // 50 km hyperlocal radius decides. Coordinates on the listing are
  // rounded to about a 1 km grid, fine for a 50 km gate. The exact
  // seller point stays in the private doc and is never needed here.
  const lat = typeof buyerLat === "number" ? buyerLat : NaN;
  const lng = typeof buyerLng === "number" ? buyerLng : NaN;
  const pLat = listingData?.pickupLatApprox as number | undefined;
  const pLng = listingData?.pickupLngApprox as number | undefined;
  if (
    Number.isFinite(lat) &&
    Number.isFinite(lng) &&
    typeof pLat === "number" &&
    typeof pLng === "number" &&
    haversineKm(lat, lng, pLat, pLng) <= 50
  ) {
    return;
  }
  throw fail();
}

/** Great-circle distance in kilometres. */
function haversineKm(
  lat1: number,
  lng1: number,
  lat2: number,
  lng2: number
): number {
  const rad = Math.PI / 180;
  const dLat = (lat2 - lat1) * rad;
  const dLng = (lng2 - lng1) * rad;
  const a =
    Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos(lat1 * rad) *
      Math.cos(lat2 * rad) *
      Math.sin(dLng / 2) *
      Math.sin(dLng / 2);
  return 6371 * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

// ── Fee engine ──────────────────────────────────────────────────────────
// The console-owned `config/fees` doc (public read, like `config/delivery`)
// is the single source of truth for marketplace pricing:
//   { promoActive, sellerPct, buyerPct, deliveryFlat, gstPct }
// Launch month ("Zero Fee Launch"): sellerPct = 0, buyerPct = 0, the only
// thing charged is the fixed delivery fee, split 50-50 between buyer and
// seller. Month 2+: sellerPct = 3, buyerPct = 5.
// gstPct is GST on the platform fees (18%). TDS u/s 194O (1% of the gross
// sale amount) always applies on the seller side.
export interface FeeConfig {
  promoActive: boolean;
  sellerPct: number;
  buyerPct: number;
  /** Fixed delivery fee in INR, split 50-50 buyer/seller. */
  deliveryFlat: number;
  gstPct: number;
}

const FEES_FALLBACK: FeeConfig = {
  promoActive: true,
  sellerPct: 0,
  buyerPct: 0,
  deliveryFlat: 99,
  gstPct: 18,
};

const numOr = (v: unknown, fallback: number): number =>
  typeof v === "number" && Number.isFinite(v) && v >= 0 ? v : fallback;

export async function readFeeConfig(
  db: admin.firestore.Firestore
): Promise<FeeConfig> {
  const snap = await db.collection("config").doc("fees").get();
  const d = snap.data();
  if (!d) return FEES_FALLBACK;
  return {
    promoActive: d.promoActive === true,
    sellerPct: numOr(d.sellerPct, FEES_FALLBACK.sellerPct),
    buyerPct: numOr(d.buyerPct, FEES_FALLBACK.buyerPct),
    deliveryFlat: numOr(d.deliveryFlat, FEES_FALLBACK.deliveryFlat),
    gstPct: numOr(d.gstPct, FEES_FALLBACK.gstPct),
  };
}

export interface FeeBreakdown {
  promoActive: boolean;
  sellerPct: number;
  buyerPct: number;
  gstPct: number;
  sellerCommission: number;
  sellerCommissionGst: number;
  buyerFee: number;
  buyerFeeGst: number;
  deliveryFlat: number;
  deliveryBuyerShare: number;
  deliverySellerShare: number;
  /** 1% TDS u/s 194O on the gross sale amount. */
  tds: number;
  /** What the seller receives. */
  sellerPayout: number;
  /** What the buyer pays, the Cashfree order_amount. */
  buyerTotal: number;
}

/**
 * Pure fee math. The app mirrors this for display only; the server is the
 * authority, the client can never set or alter a fee.
 */
export function quoteFees(price: number, cfg: FeeConfig): FeeBreakdown {
  const sellerCommission = Math.round((price * cfg.sellerPct) / 100);
  const sellerCommissionGst = Math.round(
    (sellerCommission * cfg.gstPct) / 100
  );
  const buyerFee = Math.round((price * cfg.buyerPct) / 100);
  const buyerFeeGst = Math.round((buyerFee * cfg.gstPct) / 100);
  const deliveryFlat = cfg.deliveryFlat;
  // Split the flat delivery fee 50-50; any odd paise goes to the buyer.
  const deliveryBuyerShare = Math.ceil(deliveryFlat * 50) / 100;
  const deliverySellerShare =
    Math.round((deliveryFlat - deliveryBuyerShare) * 100) / 100;
  const tds = Math.round(price / 100);
  const buyerTotal =
    Math.round((price + buyerFee + buyerFeeGst + deliveryBuyerShare) * 100) /
    100;
  const sellerPayout =
    Math.round(
      (price -
        sellerCommission -
        sellerCommissionGst -
        deliverySellerShare -
        tds) *
        100
    ) / 100;
  return {
    promoActive: cfg.promoActive,
    sellerPct: cfg.sellerPct,
    buyerPct: cfg.buyerPct,
    gstPct: cfg.gstPct,
    sellerCommission,
    sellerCommissionGst,
    buyerFee,
    buyerFeeGst,
    deliveryFlat,
    deliveryBuyerShare,
    deliverySellerShare,
    tds,
    sellerPayout,
    buyerTotal,
  };
}

/**
 * Smallest whole-rupee listing price with a positive seller payout.
 * The app mirrors this in `FeeConfig.minListPrice` for the sell-flow
 * price floor; the server enforces it in `onListingCreate`.
 */
export function minListPrice(cfg: FeeConfig): number {
  let p = 1;
  while (p < 1000000 && quoteFees(p, cfg).sellerPayout <= 0) p++;
  return p;
}

function cashfreeHeaders(): Record<string, string> {
  const appId = CASHFREE_APP_ID.value();
  const secret = CASHFREE_SECRET_KEY.value();
  if (!appId || !secret) {
    throw new HttpsError("failed-precondition", "Payments are not configured.");
  }
  return {
    "Content-Type": "application/json",
    "x-api-version": CASHFREE_API_VERSION,
    "x-client-id": appId,
    "x-client-secret": secret,
  };
}

/**
 * Creates a Cashfree order for an accepted bid, the ONLY way to buy on
 * Trega. There is no direct purchase: the buyer makes an offer, the seller
 * accepts, and only the winning buyer can check out (at the accepted
 * price). The amount is ALWAYS read from Firestore, the client-supplied
 * value, if any, is ignored.
 */
/** Delivery address collected at checkout (buyer-side). */
export type DeliveryAddress = Record<string, string>;

/**
 * Strict delivery-address schema: every field type/length/format checked,
 * and the result is reduced to the KNOWN fields only, stray client keys
 * are dropped, never stored on the order.
 */
function sanitizeDeliveryAddress(addr: unknown): DeliveryAddress {
  const a = (addr ?? {}) as Record<string, unknown>;
  const s = (v: unknown, max: number, field: string) => {
    const t = typeof v === "string" ? v.trim() : "";
    if (t.length > max) {
      throw new HttpsError("invalid-argument", `${field} is too long.`);
    }
    return t;
  };
  const name = s(a.name, 100, "Name");
  if (name.length < 2) {
    throw new HttpsError("invalid-argument", "Enter the receiver's name.");
  }
  const phone = s(a.phone, 20, "Phone");
  if (!/^[6-9]\d{9}$/.test(phone)) {
    throw new HttpsError("invalid-argument", "Enter a valid 10-digit mobile number.");
  }
  const line1 = s(a.line1, 200, "Address");
  if (line1.length < 6) {
    throw new HttpsError("invalid-argument", "Enter your house/flat and street.");
  }
  const line2 = s(a.line2, 200, "Address");
  const city = s(a.city, 100, "City");
  if (!city) throw new HttpsError("invalid-argument", "Enter your city.");
  const state = s(a.state, 100, "State");
  if (!state) throw new HttpsError("invalid-argument", "Enter your state.");
  const pincode = s(a.pincode, 10, "PIN code");
  if (!/^[1-9][0-9]{5}$/.test(pincode)) {
    throw new HttpsError("invalid-argument", "Enter a valid 6-digit PIN code.");
  }
  return { name, phone, line1, ...(line2 ? { line2 } : {}), city, state, pincode };
}

export async function createCashfreeOrderHandler(
  uid: string,
  input: {
    bidId?: string;
    customerPhone?: string;
    deliveryAddress?: Record<string, string>;
    deliveryType?: string;
  buyerLat?: number;
  buyerLng?: number;
  }
): Promise<{
  paymentSessionId: string;
  orderId: string;
  cfOrderId: number;
  cfOrderRef: string;
  buyerTotal: number;
  fees: FeeBreakdown;
}> {
  const db = admin.firestore();
  const { bidId } = input;
  const customerPhoneRaw = input.customerPhone;
  const customerPhone =
    typeof customerPhoneRaw === "string" && customerPhoneRaw.trim() !== ""
      ? assertPhone(customerPhoneRaw, "mobile number")
      : undefined;
  // Bid-only checkout: no direct purchase exists. The bid must belong
  // to the caller and be accepted by the seller.
  if (typeof bidId !== "string" || bidId === "") {
    throw new HttpsError("invalid-argument", "bidId is required.");
  }
  assertDocId(bidId, "bidId");

  const bidSnap = await db.collection("bids").doc(bidId).get();
  const bid = bidSnap.data();
  if (!bidSnap.exists || !bid) throw new HttpsError("not-found", "Bid not found.");
  if (bid.buyerId !== uid) {
    throw new HttpsError("permission-denied", "This bid is not yours.");
  }
  if (bid.status !== "accepted") {
    throw new HttpsError("failed-precondition", "Bid is not accepted yet.");
  }
  // The buyer has 24 hours from acceptance to pay. After that the
  // acceptance expires and the order is cancelled, so checkout is
  // refused here even if the hourly sweep has not run yet. Bids
  // accepted before acceptedAt existed skip the guard, their age
  // cannot be proven.
  const acceptedMs =
    (bid.acceptedAt as admin.firestore.Timestamp | undefined)?.toMillis?.() ?? 0;
  if (acceptedMs > 0 && acceptedMs < Date.now() - 24 * 60 * 60 * 1000) {
    throw new HttpsError(
      "failed-precondition",
      "The 24 hour payment window for this offer has ended. Send a new offer to buy this item."
    );
  }
  const listingRef = db.collection("listings").doc(bid.listingId as string);
  const amount = bid.amount as number;
  const sellerId = bid.sellerId as string;

  if (typeof amount !== "number" || amount <= 0) {
    throw new HttpsError("failed-precondition", "Invalid order amount.");
  }

  // Delivery address is required for accepted-offer checkout (the buyer
  // pays the accepted price and the item ships to this address).
  const deliveryAddress =
    input.deliveryAddress !== undefined
      ? sanitizeDeliveryAddress(input.deliveryAddress)
      : undefined;
  if (bidId && !deliveryAddress) {
    throw new HttpsError("invalid-argument", "Delivery address is required.");
  }

  // Delivery speed. `express` is only honored when the courier network can
  // actually do next-day, validated server-side; anything else (or a
  // missing/invalid value) falls back to `standard`.
  let deliveryType: "standard" | "express" = "standard";
  if (input.deliveryType === "express") {
    await assertExpressEligible(db, listingRef, deliveryAddress?.city, input.buyerLat, input.buyerLng);
    deliveryType = "express";
  }

  // ── Fee engine: the buyer pays price + protection fee (+GST) + half the
  // fixed delivery fee; the seller nets price − commission (−GST) − half the
  // delivery fee − 1% TDS. All of it is computed here, the client-supplied
  // numbers, if any, are ignored.
  const fees = quoteFees(amount, await readFeeConfig(db));
  if (!(fees.buyerTotal > 0) || !(fees.sellerPayout > 0)) {
    // Honest, specific message: with the flat delivery fee split 50-50,
    // an item this cheap cannot cover the seller's delivery share, the
    // seller would lose money on the order. The fee model is working as
    // designed; the listing price is simply below the economic floor.
    // The app surfaces this string verbatim via functionsErrorMessage.
    throw new HttpsError(
      "failed-precondition",
      `This order can't be placed: at ₹${amount} the seller's ₹${fees.deliverySellerShare} delivery share is more than the sale price.`
    );
  }

  // The listing must still exist: a seller cannot delete a listing with
  // an accepted offer, but if it vanished anyway, fail here rather than
  // taking money for an item that is gone. Its title and first photo are
  // snapshotted onto the order doc so the buyer's order card keeps
  // showing what was bought even after the listing is later deleted.
  const listingSnap = await listingRef.get();
  const listing = listingSnap.data();
  if (!listingSnap.exists || !listing) {
    throw new HttpsError("not-found", "This listing is no longer available.");
  }
  // The listing must still be live. The bid stays `accepted` after a
  // successful payment, so without this check a second checkout on the
  // same bid would create a second order and charge again for an item
  // that is already sold. The app hides the Pay button once paid, but
  // the server is the guard that cannot be bypassed.
  if (listing.status !== "live") {
    throw new HttpsError(
      "failed-precondition",
      "This listing is no longer available."
    );
  }
  const listingPhotos = Array.isArray(listing.photos) ? listing.photos : [];
  const listingPhotoUrl =
    typeof listingPhotos[0] === "string" ? listingPhotos[0] : undefined;

  // 1. Reuse the unpaid order created at acceptance, so the admin
  // panel and the buyer see one order for the whole window. It gets
  // the fees, total, address and delivery type filled in here, and
  // paymentStatus goes back to PENDING after a failed or dropped
  // attempt. Single-field query, status filters in code. Accepted
  // bids from before orders existed at acceptance have no doc yet,
  // those get one created exactly as before.
  const existingSnap = await db
    .collection("orders")
    .where("bidId", "==", bidId)
    .limit(10)
    .get();
  const existing = existingSnap.docs.find((d) => {
    const od = d.data();
    return (
      od.status === "placed" &&
      (od.paymentStatus === "PENDING" ||
        od.paymentStatus === "FAILED" ||
        od.paymentStatus === "USER_DROPPED")
    );
  });
  const orderRef = existing ? existing.ref : db.collection("orders").doc();
  const orderId = orderRef.id;
  const cfOrderIdStr = `trega_${orderId}`;
  if (existing) {
    // A retry after FAILED or USER_DROPPED is a paymentStatus
    // transition back to PENDING; record it so the timeline can show
    // the failed attempt and the retry as separate moments.
    const prevPaymentStatus = existing.data().paymentStatus as
      | string
      | undefined;
    const retryBatch = db.batch();
    retryBatch.update(orderRef, {
      fees: { ...fees },
      buyerTotal: fees.buyerTotal,
      ...(deliveryAddress ? { deliveryAddress } : {}),
      deliveryType,
      paymentStatus: "PENDING" satisfies PaymentStatus,
      ...(prevPaymentStatus && prevPaymentStatus !== "PENDING"
        ? statusHistoryUpdate({
            status: "payment_pending",
            by: "buyer",
            note: "Checkout restarted after an earlier payment attempt.",
          })
        : {}),
    });
    await retryBatch.commit();
  } else {
    await orderRef.set({
      listingId: listingRef.id,
      listingTitle: (listing.title as string | undefined) ?? "",
      ...(listingPhotoUrl ? { listingPhotoUrl } : {}),
      ...(bidId ? { bidId } : {}),
      ...(deliveryAddress ? { deliveryAddress } : {}),
      buyerId: uid,
      sellerId,
      amount,
      buyerTotal: fees.buyerTotal,
      fees: { ...fees },
      currency: "INR",
      deliveryType,
      paymentStatus: "PENDING" satisfies PaymentStatus,
      status: "placed" satisfies OrderStatus,
      // Legacy path: this order is created at checkout, not at
      // acceptance, so its history starts here.
      statusHistory: initialStatusHistory([
        { status: "placed", by: "system", note: "Order created at checkout." },
        { status: "payment_pending", by: "buyer" },
      ]),
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  }

  // 2. Create the Cashfree order.
  // NOTE: when CASHFREE_ENV is unset this silently targets SANDBOX, a
  // classic cause of "production keys don't work". The env is echoed in
  // the client error below so a mismatch is visible without console access.
  const cfEnv = CASHFREE_ENV.value() || "sandbox";
  const base = cashfreeBase(cfEnv);
  const res = await fetch(`${base}/orders`, {
    method: "POST",
    headers: cashfreeHeaders(),
    body: JSON.stringify({
      order_id: cfOrderIdStr,
      order_amount: fees.buyerTotal,
      order_currency: "INR",
      customer_details: {
        customer_id: uid,
        // Cashfree requires a phone; fall back to the user's stored phone.
        customer_phone:
          customerPhone ??
          cashfreePhone(
            (await db.collection("users").doc(uid).get()).data()?.phone
          ),
      },
      order_meta: {
        notify_url: CASHFREE_WEBHOOK_URL,
      },
    }),
  });
  if (!res.ok) {
    const text = await res.text();
    // The raw provider response is logged server-side; the client gets a
    // generic message, never raw provider internals.
    logger.error("createCashfreeOrder: Cashfree order creation failed", {
      orderId,
      status: res.status,
      body: text.slice(0, 500),
    });
    // paymentStatus stays PENDING on purpose: no payment was attempted
    // yet, and the buyer can retry checkout on the same order inside
    // the 24 hour window. FAILED is only for a payment attempt that
    // Cashfree reports as failed.
    // Include the provider's HTTP status (not its body): 401 = wrong or
    // revoked key, 400 = malformed request, 403 = account not activated.
    // The env is included too: if it says "sandbox" while you test with
    // production keys, CASHFREE_ENV was never set. The app shows this
    // string verbatim, so a failed payment stays diagnosable without
    // Firebase console access.
    throw new HttpsError(
      "unavailable",
      `Payment provider error (status ${res.status}, env ${cfEnv}). Please try again.`
    );
  }
  const cf = (await res.json()) as CashfreeOrderResponse;

  await orderRef.update({
    cfOrderId: cf.cf_order_id,
    cfOrderRef: cfOrderIdStr,
    paymentSessionId: cf.payment_session_id,
  });

  return {
    paymentSessionId: cf.payment_session_id,
    orderId,
    cfOrderId: cf.cf_order_id,
    // Merchant order id the SDK needs (echoed so the app never hardcodes
    // the `trega_` prefix itself).
    cfOrderRef: cfOrderIdStr,
    // Authoritative totals, the app displays these, never its own math.
    buyerTotal: fees.buyerTotal,
    fees,
  };
}

/**
 * Verifies a Cashfree PG webhook signature.
 *
 * Cashfree's current scheme signs the concatenation of the
 * `x-webhook-timestamp` header and the raw body:
 * base64(HMAC_SHA256(secretKey, timestamp + rawBody)). The original
 * implementation verified the raw body only, which rejects every real
 * event Cashfree sends today, found 2026-11-05 during webhook
 * registration. Both schemes are accepted (current first, legacy
 * fallback) so the check does not depend on the dashboard's selected
 * webhook version.
 */
export function verifyWebhookSignature(
  rawBody: Buffer,
  signatureHeader: string | undefined,
  timestampHeader?: string | undefined
): boolean {
  const secret = CASHFREE_SECRET_KEY.value();
  if (!secret || !signatureHeader) return false;
  const given = Buffer.from(signatureHeader);
  const matches = (signed: Buffer): boolean => {
    const expected = Buffer.from(
      createHmac("sha256", secret).update(signed).digest("base64")
    );
    return expected.length === given.length && timingSafeEqual(expected, given);
  };
  if (
    timestampHeader &&
    matches(Buffer.concat([Buffer.from(timestampHeader, "utf8"), rawBody]))
  ) {
    return true;
  }
  return matches(rawBody);
}

interface CashfreeWebhookPayload {
  data?: {
    order?: { order_id?: string; order_amount?: number };
    payment?: { payment_status?: string; cf_payment_id?: number };
  };
  type?: string;
}

export async function handleCashfreeWebhook(
  rawBody: Buffer,
  signatureHeader: string | undefined,
  timestampHeader?: string | undefined
): Promise<{ ok: boolean; reason?: string }> {
  if (!verifyWebhookSignature(rawBody, signatureHeader, timestampHeader)) {
    return { ok: false, reason: "bad_signature" };
  }
  const payload = JSON.parse(rawBody.toString("utf8")) as CashfreeWebhookPayload;
  const cfOrderRef = payload.data?.order?.order_id;
  const paymentStatus = payload.data?.payment?.payment_status;
  if (!cfOrderRef) return { ok: false, reason: "missing_order" };

  const db = admin.firestore();
  const q = await db
    .collection("orders")
    .where("cfOrderRef", "==", cfOrderRef)
    .limit(1)
    .get();
  if (q.empty) return { ok: false, reason: "unknown_order" };
  const orderRef = q.docs[0].ref;
  const order = q.docs[0].data();

  if (paymentStatus === "SUCCESS") {
    await applyPaymentSuccess(orderRef, order);
  } else if (paymentStatus === "FAILED" || paymentStatus === "USER_DROPPED") {
    // Only record a real transition: Cashfree may repeat a webhook,
    // and a repeat must not append a duplicate history entry.
    if (order.paymentStatus !== paymentStatus) {
      const failBatch = db.batch();
      failBatch.update(orderRef, {
        paymentStatus: paymentStatus as PaymentStatus,
        ...statusHistoryUpdate({
          status:
            paymentStatus === "FAILED"
              ? "payment_failed"
              : "payment_user_dropped",
          by: "system",
          note:
            paymentStatus === "FAILED"
              ? "The payment did not go through."
              : "The buyer left the payment sheet before paying.",
        }),
      });
      await failBatch.commit();
    }
  }
  return { ok: true };
}

/**
 * Marks an order paid and applies the sale side-effects: order → SUCCESS +
 * paidAt, listing → sold, every other open bid on the listing → rejected.
 *
 * Idempotent: if the order is already SUCCESS this is a no-op, so the
 * webhook and `verifyPayment` can safely race, whichever arrives first
 * wins.
 *
 * The open-bids lookup uses a single-field query + in-code status filter.
 * There is no (listingId, status) composite index, and a two-where query
 * would throw inside the webhook (same lesson as the acceptBid fix).
 */
async function applyPaymentSuccess(
  orderRef: admin.firestore.DocumentReference,
  order: admin.firestore.DocumentData
): Promise<void> {
  const fresh = await orderRef.get();
  if (fresh.data()?.paymentStatus === "SUCCESS") return;

  // Late payment on a cancelled order: the money arrived after the
  // payment window ended or the seller cancelled, and the listing may
  // already be open for offers again or sold to someone else. Record
  // the payment for a manual refund, but apply no sale side effects:
  // no listing sold, no bid rejection, no sold notifications.
  if (fresh.data()?.status === "cancelled") {
    const lateBatch = admin.firestore().batch();
    lateBatch.update(orderRef, {
      paymentStatus: "SUCCESS" satisfies PaymentStatus,
      paidAt: admin.firestore.FieldValue.serverTimestamp(),
      latePaymentAfterCancel: true,
      ...statusHistoryUpdate({
        status: "payment_success",
        by: "system",
        note: "Payment arrived after cancellation. A manual refund is needed.",
      }),
    });
    await lateBatch.commit();
    logger.error(
      "applyPaymentSuccess: payment received for a cancelled order, manual refund needed",
      { orderId: orderRef.id, listingId: order.listingId, buyerId: order.buyerId }
    );
    return;
  }

  const db = admin.firestore();
  const batch = db.batch();
  // Metrics: count this sale into gmvPaid and paidOrders exactly
  // once. The
  // metricsCounted marker rides the same batch as the increment,
  // and the SUCCESS guard above already returns early on repeats,
  // so the webhook and verifyPayment racing cannot double-count.
  // The late-payment branch above deliberately does not count:
  // that money is pending a manual refund, not a sale.
  const countGmv =
    fresh.data()?.metricsCounted !== true &&
    typeof order.amount === "number";
  batch.update(orderRef, {
    paymentStatus: "SUCCESS" satisfies PaymentStatus,
    paidAt: admin.firestore.FieldValue.serverTimestamp(),
    ...(countGmv ? { metricsCounted: true } : {}),
    ...statusHistoryUpdate({
      status: "payment_success",
      by: "system",
      note: "Payment received.",
    }),
  });
  if (countGmv) {
    queueMetrics(batch, {
      gmvPaid: admin.firestore.FieldValue.increment(order.amount as number),
      paidOrders: admin.firestore.FieldValue.increment(1),
    });
  }
  batch.update(db.collection("listings").doc(order.listingId as string), {
    status: "sold",
    soldAt: admin.firestore.FieldValue.serverTimestamp(),
    soldTo: order.buyerId as string,
  });
  // Reject any other open bids on the listing.
  const bidsSnap = await db
    .collection("bids")
    .where("listingId", "==", order.listingId)
    .get();
  for (const b of bidsSnap.docs) {
    if (b.data()?.status === "open") {
      batch.update(b.ref, { status: "rejected" });
    }
  }
  // Tell both parties the money moved. Before this, the seller learned
  // of a sale only by opening the app and the buyer got only the
  // on-screen celebration; the first notification arrived at pickup.
  const title = (order.listingTitle as string | undefined) || "the item";
  const amount = order.amount as number;
  const total =
    typeof order.buyerTotal === "number"
      ? (order.buyerTotal as number)
      : amount;
  const inr = (n: number) => `₹${Math.round(n).toLocaleString("en-IN")}`;
  queueNotification(batch, order.buyerId as string, {
    type: NotificationType.paymentReceived,
    data: { orderId: orderRef.id, listingId: order.listingId as string },
    title: "Order confirmed",
    body: `Payment of ${inr(total)} received for “${title}”. Pickup will be scheduled from the seller.`,
  });
  queueNotification(batch, order.sellerId as string, {
    type: NotificationType.paymentReceived,
    data: { orderId: orderRef.id, listingId: order.listingId as string },
    title: "Your item sold",
    body: `Payment of ${inr(amount)} received for “${title}”. Keep it packed, pickup will be scheduled.`,
  });
  // Order confirmation mail to both sides, queued in the same
  // batch as the SUCCESS flip. The SUCCESS guard above means a
  // webhook and verifyPayment race queues at most one set, and
  // the deterministic mail keys collapse any repeat. The late
  // payment branch above queues nothing. queueMail never throws.
  const fees = order.fees as { sellerPayout?: number } | undefined;
  const deliveryAddress = order.deliveryAddress as
    | Record<string, unknown>
    | undefined;
  let sellerCity: string | undefined;
  try {
    const listingSnap = await db
      .collection("listings")
      .doc(order.listingId as string)
      .get();
    const city = listingSnap.data()?.city;
    if (typeof city === "string" && city) sellerCity = city;
  } catch {
    sellerCity = undefined;
  }
  const mailVariables = {
    itemTitle: title,
    itemPhotoUrl:
      typeof order.listingPhotoUrl === "string"
        ? order.listingPhotoUrl
        : undefined,
    amount,
    buyerTotal: total,
    sellerPayout:
      typeof fees?.sellerPayout === "number" ? fees.sellerPayout : undefined,
    cfOrderRef:
      typeof order.cfOrderRef === "string" ? order.cfOrderRef : undefined,
    sellerCity,
    buyerCity:
      typeof deliveryAddress?.city === "string"
        ? (deliveryAddress.city as string)
        : undefined,
    orderId: orderRef.id,
  };
  await queueMail(db, batch, {
    key: `order_confirmed:${orderRef.id}:buyer`,
    toUid: order.buyerId as string,
    template: "order_confirmed_buyer",
    orderId: orderRef.id,
    variables: mailVariables,
  });
  await queueMail(db, batch, {
    key: `order_confirmed:${orderRef.id}:seller`,
    toUid: order.sellerId as string,
    template: "order_confirmed_seller",
    orderId: orderRef.id,
    variables: mailVariables,
  });
  await batch.commit();
}

interface CashfreeOrderStatusResponse {
  order_id: string;
  /** ACTIVE (payment pending) | PAID (money received) | EXPIRED | ... */
  order_status: string;
  order_amount?: number;
}

/**
 * Server-side payment verification, the ONLY thing the app trusts before
 * treating an order as paid.
 *
 * Why this exists: the Cashfree SDK's on-device success callback only means
 * "the payment sheet reported success on this phone". It is not proof that
 * money moved, and a tampered client could claim it without paying. This
 * callable asks Cashfree's Orders API directly (secret key, server-side) for
 * the authoritative order status, then applies the same SUCCESS side-effects
 * as the webhook (idempotent, whichever arrives first wins).
 *
 * The buyer calls this right after the SDK reports success; the app shows
 * its success UI only when this returns paymentStatus === "SUCCESS".
 */
export async function verifyPaymentHandler(
  uid: string,
  orderId: unknown
): Promise<{ paymentStatus: PaymentStatus; orderId: string }> {
  if (typeof orderId !== "string" || !orderId) {
    throw new HttpsError("invalid-argument", "orderId is required.");
  }
  const db = admin.firestore();
  const orderRef = db.collection("orders").doc(orderId);
  const snap = await orderRef.get();
  const order = snap.data();
  if (!snap.exists || !order) {
    throw new HttpsError("not-found", "Order not found.");
  }
  if (order.buyerId !== uid) {
    throw new HttpsError("permission-denied", "This order is not yours.");
  }

  // A terminal status written by the webhook (or an earlier verify) is
  // authoritative, never downgrade it from a later poll.
  const current = order.paymentStatus as PaymentStatus | undefined;
  if (current === "SUCCESS" || current === "FAILED" || current === "USER_DROPPED") {
    return { paymentStatus: current, orderId };
  }

  const cfOrderRef = order.cfOrderRef as string | undefined;
  if (!cfOrderRef) {
    throw new HttpsError(
      "failed-precondition",
      "This order has no payment session yet."
    );
  }

  // Ask Cashfree directly, the authoritative source of truth.
  const base = cashfreeBase(CASHFREE_ENV.value() || "sandbox");
  const res = await fetch(`${base}/orders/${encodeURIComponent(cfOrderRef)}`, {
    method: "GET",
    headers: cashfreeHeaders(),
  }).catch(() => {
    throw new HttpsError(
      "unavailable",
      "Could not reach the payment provider."
    );
  });
  if (!res.ok) {
    throw new HttpsError(
      "unavailable",
      `Payment status check failed (${res.status}).`
    );
  }
  const cf = (await res.json()) as CashfreeOrderStatusResponse;

  if (cf.order_status === "PAID") {
    await applyPaymentSuccess(orderRef, order);
    return { paymentStatus: "SUCCESS", orderId };
  }
  if (cf.order_status === "EXPIRED") {
    const expiredBatch = db.batch();
    expiredBatch.update(orderRef, {
      paymentStatus: "FAILED" satisfies PaymentStatus,
      ...statusHistoryUpdate({
        status: "payment_failed",
        by: "system",
        note: "The payment session expired before payment completed.",
      }),
    });
    await expiredBatch.commit();
    return { paymentStatus: "FAILED", orderId };
  }
  // ACTIVE or anything else: the payment hasn't completed. Don't guess,
  // the webhook may still deliver, or the buyer can retry.
  return { paymentStatus: "PENDING", orderId };
}

