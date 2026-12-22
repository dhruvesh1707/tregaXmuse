/**
 * Shiprocket courier integration (Bigfoot Retail Solutions).
 *
 * Flow: when an order's payment flips to SUCCESS, the `onOrderPaid`
 * trigger holds the order for parcel info (see the parcel hold note
 * below) instead of shipping at once. Once the seller submits parcel
 * info, or the 12 hour hold expires, `createShipmentForOrder` creates
 * the Shiprocket shipment:
 *
 *   1. Ensure a Shiprocket pickup location exists for the seller.
 *      Shiprocket has no API to edit a pickup location's address, so
 *      locations are versioned: `TREGA-<sellerUid>` for the first
 *      address, `TREGA-<sellerUid>-v2`, `-v3`, ... each time the
 *      seller's pickup address changes. A `shiprocketPickups/{uid}`
 *      record tracks the current nickname and an address hash, so an
 *      address change always ships from the new address. Already
 *      created Shiprocket orders are never moved to a new location.
 *   2. Create an adhoc order (Shiprocket `order_id` is the Trega order
 *      doc id, so webhook events map back exactly).
 *   3. Check courier serviceability and pick a courier: Blue Dart for
 *      high-value orders (Rs 10,000+) when available, otherwise the
 *      highest-rated courier with the earliest ETD. Falls back to
 *      Shiprocket's automatic selection when the check fails.
 *   4. Assign an AWB (this debits the Shiprocket wallet) and request
 *      pickup from the seller's address.
 *
 * Express orders (`deliveryType: "express"`) skip this flow entirely:
 * the team books them manually via Shiprocket Quick (same-day
 * hyperlocal), and auto-creating a standard courier shipment as well
 * would ship the order twice. Such orders get
 * `shipmentStatus: "manual"` and no Shiprocket calls are made.
 *
 * Parcel hold: a paid standard order waits in `shipmentStatus:
 * "awaiting_parcel"` with a 12 hour `parcelDeadline` while the seller
 * is asked for the packed weight and box size. `submitParcelInfo`
 * ships the order at once; the hourly `shipAwaitingParcels` sweep
 * ships overdue orders with category defaults. Express orders skip
 * the hold but the seller is still asked for parcel info, since the
 * team needs the weight for the manual Quick booking.
 *
 * Tracking updates arrive on the `courierTracking` webhook (panel
 * configured, `x-api-key` token auth, no HMAC) and move the order
 * forward through pickup_scheduled, picked_up, in_transit,
 * out_for_delivery, delivered. Courier delivery stamps
 * `courierDeliveredAt` only: `deliveredAt` (the 72 hour support
 * window start) is set when the buyer confirms delivery, or by the
 * hourly auto-confirm sweep 48 hours later. See orderHistory.ts
 * for the shared window math.
 * The webhook URL must not contain `shiprocket`, `kartrocket`, `sr`
 * or `kr`, which is why the function is named `courierTracking`.
 *
 * Secrets (set on the deploy machine, never in chat or code):
 *   firebase functions:secrets:set SHIPROCKET_API_EMAIL
 *   firebase functions:secrets:set SHIPROCKET_API_PASSWORD
 *   firebase functions:secrets:set SHIPROCKET_WEBHOOK_KEY
 * The API user is created in the Shiprocket panel (Settings, API, Add
 * New API User) with a distinct email and Buyer Details Access ALLOWED,
 * or PII comes back suppressed. There is NO sandbox: every call is
 * live against the real wallet, and AWB assignment debits it.
 *
 * Failure handling: shipment creation never breaks payment. Any step
 * failing leaves `shipmentStatus: "failed"` plus `shipmentError` on
 * the order doc, the admin retries with the `retryShipment` callable,
 * and the manual fulfillment flow still works. Creation is resumable:
 * stored Shiprocket ids let a retry skip completed steps, and the
 * Shiprocket order_id is unique per account so a duplicate create is
 * rejected rather than double-booked.
 *
 * Weight/dimensions: the order's own parcel fields win (written by
 * `submitParcelInfo` after the sale), then the listing's parcel
 * fields, then category defaults (see FREIGHT_DEFAULTS). Category
 * defaults apply only when neither has usable parcel fields, e.g.
 * orders shipped by the sweep before the seller replied. Wrong
 * weights cause Shiprocket weight discrepancy charges.
 */
import * as admin from "firebase-admin";
import { createHash, timingSafeEqual } from "crypto";
import { HttpsError } from "firebase-functions/v2/https";
import * as logger from "firebase-functions/logger";
import {
  SHIPROCKET_API_EMAIL,
  SHIPROCKET_API_PASSWORD,
  SHIPROCKET_WEBHOOK_KEY,
  SHIPROCKET_BASE,
} from "./config";
import { queueNotification, NotificationType } from "./notify";
import {
  prepareMailSafe,
  queueMail,
  queuePreparedMail,
  type MailTemplate,
  type PreparedMail,
} from "./mailer";
import { queueOrderStatusDelta } from "./metrics";
import {
  appendStatusHistory,
  assertForwardTransition,
  ORDER_STATUS_RANK,
  statusHistoryUpdate,
} from "./orderHistory";
import { assertDocId } from "./validate";

type AddressMap = {
  name?: string;
  phone?: string;
  line1?: string;
  line2?: string;
  city?: string;
  state?: string;
  pincode?: string;
};

/** Steps of the creation state machine, stored as `shipmentStep`. */
type ShipmentStep =
  | "pickup_location"
  | "create_order"
  | "assign_awb"
  | "request_pickup"
  | "done";

class ShiprocketError extends Error {
  status: number;
  constructor(message: string, status = 0) {
    super(message);
    this.status = status;
  }
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// ------------------------------------------------------------------ auth ---

/** API credentials from secrets, or null when Shiprocket is not set up. */
function credentials(): { email: string; password: string } | null {
  try {
    const email = SHIPROCKET_API_EMAIL.value();
    const password = SHIPROCKET_API_PASSWORD.value();
    if (!email || !password) return null;
    return { email, password };
  } catch {
    return null;
  }
}

// Shiprocket JWTs live 10 days; refresh a day early. In-memory cache is
// enough: a cold instance just logs in again, and the password (not the
// token) is what is stored, so there is always a way back.
let tokenCache: { token: string; expiresAt: number } | null = null;

async function login(
  creds: { email: string; password: string }
): Promise<string> {
  const res = await fetch(`${SHIPROCKET_BASE}/auth/login`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ email: creds.email, password: creds.password }),
    signal: AbortSignal.timeout(15000),
  });
  const json = (await parseJson(res)) as Record<string, unknown>;
  const token = json.token;
  if (res.status !== 200 || typeof token !== "string" || !token) {
    throw new ShiprocketError(
      `Shiprocket login failed: ${shiprocketMessage(json, res.status)}`,
      res.status
    );
  }
  tokenCache = { token, expiresAt: Date.now() + 9 * 86400_000 };
  return token;
}

async function getToken(): Promise<string> {
  const creds = credentials();
  if (!creds) {
    throw new ShiprocketError(
      "Shiprocket is not configured (SHIPROCKET_API_EMAIL / SHIPROCKET_API_PASSWORD secrets missing)"
    );
  }
  if (tokenCache && Date.now() < tokenCache.expiresAt) {
    return tokenCache.token;
  }
  return login(creds);
}

// -------------------------------------------------------------- requests ---

async function parseJson(res: Response): Promise<unknown> {
  const text = await res.text();
  if (!text) return {};
  try {
    return JSON.parse(text) as unknown;
  } catch {
    return {};
  }
}

/** Shiprocket error envelopes vary; pull a readable message out of any. */
function shiprocketMessage(json: unknown, status: number): string {
  const body = (json ?? {}) as Record<string, unknown>;
  if (typeof body.message === "string" && body.message) {
    const errors = body.errors as Record<string, unknown> | undefined;
    if (errors && typeof errors === "object") {
      const first = Object.values(errors)[0];
      const detail = Array.isArray(first) ? String(first[0] ?? "") : "";
      return detail ? `${body.message}: ${detail}` : body.message;
    }
    return body.message;
  }
  return `Shiprocket request failed (HTTP ${status})`;
}

/**
 * One Shiprocket API call with auth retry (re-login once on 401) and
 * exponential backoff on 429 / 5xx. Shiprocket publishes no rate
 * limits, so writes stay serial and back off when told to.
 */
async function srRequest<T>(
  path: string,
  init: { method?: string; body?: unknown },
  attempt = 0
): Promise<T> {
  const token = await getToken();
  const res = await fetch(`${SHIPROCKET_BASE}${path}`, {
    method: init.method ?? "GET",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${token}`,
    },
    body: init.body === undefined ? undefined : JSON.stringify(init.body),
    signal: AbortSignal.timeout(15000),
  });
  if (res.status === 401 && attempt === 0) {
    tokenCache = null;
    return srRequest<T>(path, init, 1);
  }
  const json = await parseJson(res);
  if (res.status === 429 || (res.status >= 500 && res.status <= 504)) {
    if (attempt < 2) {
      await sleep(600 * (attempt + 1));
      return srRequest<T>(path, init, attempt + 1);
    }
  }
  if (!res.ok) {
    throw new ShiprocketError(shiprocketMessage(json, res.status), res.status);
  }
  return json as T;
}

// -------------------------------------------------------- pickup points ---

let pickupCache: { at: number; names: Set<string> } | null = null;
const PICKUP_CACHE_TTL_MS = 10 * 60_000;

async function listPickupNames(): Promise<Set<string>> {
  if (pickupCache && Date.now() - pickupCache.at < PICKUP_CACHE_TTL_MS) {
    return pickupCache.names;
  }
  const json = (await srRequest("/settings/company/pickup", {})) as Record<
    string,
    unknown
  >;
  const data = json.data as Record<string, unknown> | unknown[] | undefined;
  const rows: unknown[] = Array.isArray(data)
    ? data
    : Array.isArray((data as Record<string, unknown>)?.shipping_address)
      ? ((data as Record<string, unknown>).shipping_address as unknown[])
      : [];
  const names = new Set<string>();
  for (const row of rows) {
    const name = (row as Record<string, unknown>)?.pickup_location;
    if (typeof name === "string" && name) names.add(name);
  }
  pickupCache = { at: Date.now(), names };
  return names;
}

/**
 * SHA-256 hex of the normalized pickup address. Normalization trims
 * and lowercases each line, so cosmetic edits (case, extra spaces) do
 * not mint a new pickup location; a real address change does.
 */
function addressHash(addr: AddressMap): string {
  const parts = [addr.line1, addr.line2, addr.city, addr.state, addr.pincode]
    .map((p) => (p ?? "").trim().toLowerCase())
    .join("|");
  return createHash("sha256").update(parts).digest("hex");
}

/**
 * Creates one pickup location. A duplicate-name failure means the
 * location already exists (a retried attempt whose record write never
 * landed), so it is treated as success and the nickname is reused;
 * every other failure is rethrown.
 */
async function createPickupLocation(
  nickname: string,
  sellerName: string,
  sellerPhone: string,
  sellerEmail: string | undefined,
  addr: AddressMap
): Promise<void> {
  try {
    await srRequest("/settings/company/addpickup", {
      method: "POST",
      body: {
        pickup_location: nickname,
        name: sellerName,
        email: sellerEmail ?? "contact@trega.in",
        phone: sellerPhone,
        address: addr.line1,
        address_2: addr.line2 ?? "",
        city: addr.city,
        state: addr.state,
        country: "India",
        pin_code: addr.pincode,
      },
    });
  } catch (e) {
    const message = e instanceof Error ? e.message.toLowerCase() : "";
    const duplicate =
      /already exists|duplicate|already added|already present/.test(message);
    if (!duplicate) throw e;
    logger.warn("Shiprocket pickup location already exists, reusing it", {
      nickname,
    });
  }
  pickupCache?.names.add(nickname);
}

/**
 * The pickup location nickname for a seller, creating it on first use
 * and minting a versioned nickname whenever the pickup address
 * changes. Shiprocket offers no edit endpoint for pickup locations,
 * so the current nickname and address hash live in
 * `shiprocketPickups/{sellerUid}` (Admin SDK only, see
 * FIRESTORE_MODEL.md). A seller with no record but a pre-existing
 * `TREGA-<uid>` location gets `-v2`: the unknown v1 address is never
 * trusted.
 */
async function ensurePickupLocation(
  sellerUid: string,
  sellerName: string,
  sellerPhone: string,
  sellerEmail: string | undefined,
  addr: AddressMap
): Promise<string> {
  const db = admin.firestore();
  const recRef = db.collection("shiprocketPickups").doc(sellerUid);
  const hash = addressHash(addr);
  const rec = await recRef.get();
  if (rec.exists) {
    const data = rec.data() as Record<string, unknown>;
    const nickname = data.nickname;
    if (data.addressHash === hash && typeof nickname === "string" && nickname) {
      return nickname;
    }
    const version =
      (typeof data.version === "number" ? data.version : 1) + 1;
    const next = `TREGA-${sellerUid}-v${version}`;
    await createPickupLocation(next, sellerName, sellerPhone, sellerEmail, addr);
    await recRef.set({
      nickname: next,
      version,
      addressHash: hash,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    return next;
  }
  const names = await listPickupNames();
  const base = `TREGA-${sellerUid}`;
  if (names.has(base)) {
    const next = `${base}-v2`;
    await createPickupLocation(next, sellerName, sellerPhone, sellerEmail, addr);
    await recRef.set({
      nickname: next,
      version: 2,
      addressHash: hash,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    return next;
  }
  await createPickupLocation(base, sellerName, sellerPhone, sellerEmail, addr);
  await recRef.set({
    nickname: base,
    version: 1,
    addressHash: hash,
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  return base;
}

// ------------------------------------------------------------- helpers ---

/** E.164 / formatted phone numbers down to the 10 digits Shiprocket wants. */
function toTenDigit(phone: unknown): string {
  const digits = String(phone ?? "").replace(/\D/g, "");
  return digits.length > 10 ? digits.slice(-10) : digits;
}

function asAddressMap(v: unknown): AddressMap | null {
  if (!v || typeof v !== "object") return null;
  const m = v as Record<string, unknown>;
  const s = (k: string) =>
    typeof m[k] === "string" ? (m[k] as string).trim() : "";
  const addr: AddressMap = {
    name: s("name"),
    phone: s("phone"),
    line1: s("line1"),
    line2: s("line2"),
    city: s("city"),
    state: s("state"),
    pincode: s("pincode"),
  };
  if (!addr.line1 || !addr.city || !addr.state || !addr.pincode) return null;
  return addr;
}

function splitName(full: string): { first: string; last: string } {
  const parts = full.trim().split(/\s+/).filter(Boolean);
  return { first: parts[0] ?? "", last: parts.slice(1).join(" ") };
}

/** `YYYY-MM-DD HH:mm` in IST, the format Shiprocket order creation wants. */
function shiprocketOrderDate(d: Date): string {
  const parts = new Intl.DateTimeFormat("en-CA", {
    timeZone: "Asia/Kolkata",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    hour12: false,
  }).formatToParts(d);
  const get = (t: Intl.DateTimeFormatPartTypes) =>
    parts.find((p) => p.type === t)?.value ?? "";
  return `${get("year")}-${get("month")}-${get("day")} ${get("hour")}:${get("minute")}`;
}

/**
 * Default parcel weight (kg) and box dimensions (cm) per category.
 * Used only when neither the order nor the listing has usable parcel
 * fields. Charge weight minimum is 0.5 kg.
 */
const FREIGHT_DEFAULTS: Record<
  string,
  { weight: number; length: number; breadth: number; height: number }
> = {
  mobiles: { weight: 0.5, length: 20, breadth: 12, height: 8 },
  laptops: { weight: 2.5, length: 45, breadth: 32, height: 8 },
  cameras: { weight: 1.5, length: 30, breadth: 22, height: 15 },
  gaming: { weight: 2, length: 35, breadth: 28, height: 12 },
  music: { weight: 3, length: 40, breadth: 30, height: 15 },
  fashion: { weight: 0.5, length: 30, breadth: 22, height: 5 },
  furniture: { weight: 10, length: 60, breadth: 50, height: 40 },
  homeappliances: { weight: 8, length: 55, breadth: 45, height: 40 },
  appliances: { weight: 8, length: 55, breadth: 45, height: 40 },
  cycles: { weight: 12, length: 120, breadth: 25, height: 70 },
  watches: { weight: 0.5, length: 18, breadth: 12, height: 8 },
  collectibles: { weight: 1, length: 30, breadth: 22, height: 12 },
  books: { weight: 1, length: 30, breadth: 22, height: 8 },
  others: { weight: 1, length: 30, breadth: 22, height: 12 },
};

/** Parcel caps enforced by `submitParcelInfo` and the app parcel prompt. */
const PARCEL_MIN_WEIGHT_KG = 0.1;
const PARCEL_MAX_WEIGHT_KG = 50;
const PARCEL_MIN_DIM_CM = 1;
const PARCEL_MAX_DIM_CM = 200;

/** How long a paid standard order waits for parcel info before the sweep ships it. */
const PARCEL_HOLD_MS = 12 * 60 * 60 * 1000;

/**
 * Parcel reminder cadence: a seller who has not added parcel details
 * is pinged again every 2 hours, at most 5 reminders, so the 12 hour
 * hold carries up to 6 notifications in total (the first one at
 * payment time). Reminders stop the moment parcel fields exist.
 */
const PARCEL_REMINDER_INTERVAL_MS = 2 * 60 * 60 * 1000;
const PARCEL_MAX_REMINDERS = 5;
const PARCEL_EXPRESS_REMINDER_WINDOW_MS = 24 * 60 * 60 * 1000;

function clampParcel(value: number, min: number, max: number): number {
  return Math.min(max, Math.max(min, value));
}

function parcelNumber(value: unknown): number | null {
  const n = Number(value);
  return Number.isFinite(n) ? n : null;
}

/** One parcel value from client input, rejected when outside the caps. */
function assertParcelValue(
  value: unknown,
  name: string,
  min: number,
  max: number,
  unit: string
): number {
  if (
    typeof value !== "number" ||
    !Number.isFinite(value) ||
    value < min ||
    value > max
  ) {
    throw new HttpsError(
      "invalid-argument",
      `${name} must be between ${min} and ${max} ${unit}.`
    );
  }
  return value;
}

/**
 * The parcel fields of one doc (order or listing), clamped into the
 * caps. Null unless all four fields are present and numeric, so a
 * half-filled record never ships on guessed dimensions.
 */
function parcelFrom(
  record: Record<string, unknown> | undefined
): {
  weight: number;
  length: number;
  breadth: number;
  height: number;
} | null {
  if (!record) return null;
  const weight = parcelNumber(record.weightKg);
  const length = parcelNumber(record.lengthCm);
  const breadth = parcelNumber(record.breadthCm);
  const height = parcelNumber(record.heightCm);
  if (weight === null || length === null || breadth === null || height === null) {
    return null;
  }
  return {
    weight: clampParcel(weight, PARCEL_MIN_WEIGHT_KG, PARCEL_MAX_WEIGHT_KG),
    length: clampParcel(length, PARCEL_MIN_DIM_CM, PARCEL_MAX_DIM_CM),
    breadth: clampParcel(breadth, PARCEL_MIN_DIM_CM, PARCEL_MAX_DIM_CM),
    height: clampParcel(height, PARCEL_MIN_DIM_CM, PARCEL_MAX_DIM_CM),
  };
}

/**
 * Parcel weight and dimensions for a shipment. The order's own parcel
 * fields win when all four are present and numeric, then the listing's
 * parcel fields, then the category default. Values outside the caps
 * are clamped into range. Never throws: a bad parcel must never block
 * shipping.
 */
function freightFor(
  order: Record<string, unknown> | undefined,
  listing: Record<string, unknown> | undefined
): {
  weight: number;
  length: number;
  breadth: number;
  height: number;
} {
  const key = String(listing?.categoryId ?? "")
    .toLowerCase()
    .replace(/[^a-z0-9]/g, "");
  const fallback = FREIGHT_DEFAULTS[key] ?? FREIGHT_DEFAULTS.others;
  return parcelFrom(order) ?? parcelFrom(listing) ?? fallback;
}

// ------------------------------------------------------ courier choice ---

/**
 * Pick a courier from the serviceability response. High-value orders
 * (Rs 10,000+) prefer Blue Dart when it serves the route; otherwise the
 * highest-rated courier with the earliest ETD wins. Returns nulls to
 * let Shiprocket choose automatically when the check fails or finds
 * nothing usable, so a serviceability hiccup never blocks shipping.
 */
async function chooseCourier(
  pickupPincode: string,
  deliveryPincode: string,
  weight: number,
  amount: number
): Promise<{ courierId: number | null; etd: string | null }> {
  try {
    const q = new URLSearchParams({
      pickup_postcode: pickupPincode,
      delivery_postcode: deliveryPincode,
      cod: "0",
      weight: String(weight),
    });
    const json = (await srRequest(`/courier/serviceability/?${q}`, {})) as Record<
      string,
      unknown
    >;
    const data = json.data as Record<string, unknown> | undefined;
    const list = (data?.available_courier_companies ?? []) as unknown[];
    const usable = list.filter((c) => {
      const row = c as Record<string, unknown>;
      return row && !row.blocked && !row.odablock;
    }) as Record<string, unknown>[];
    if (usable.length === 0) return { courierId: null, etd: null };
    if (amount >= 10000) {
      const premium = usable
        .filter((c) => /blue\s*dart/i.test(String(c.courier_name ?? "")))
        .sort(
          (a, b) =>
            Number(a.etd_hours ?? 1e9) - Number(b.etd_hours ?? 1e9)
        );
      if (premium[0]) {
        return {
          courierId: Number(premium[0].courier_company_id),
          etd: String(premium[0].etd ?? "") || null,
        };
      }
    }
    const sorted = [...usable].sort(
      (a, b) =>
        Number(b.rating ?? 0) - Number(a.rating ?? 0) ||
        Number(a.etd_hours ?? 1e9) - Number(b.etd_hours ?? 1e9)
    );
    const pick = sorted[0];
    return {
      courierId: Number(pick.courier_company_id),
      etd: String(pick.etd ?? "") || null,
    };
  } catch (e) {
    logger.warn("Shiprocket serviceability check failed, auto-selecting courier", {
      error: e instanceof Error ? e.message : String(e),
    });
    return { courierId: null, etd: null };
  }
}

// ------------------------------------------------------- shipment steps ---

/**
 * Runs the creation steps for one paid order, resuming from whatever
 * the order doc already stores (Shiprocket ids, AWB). The caller owns
 * the `creating` claim; this function only moves forward and throws
 * ShiprocketError on the first failing step.
 */
async function runShipmentSteps(orderId: string): Promise<void> {
  const db = admin.firestore();
  const orderRef = db.collection("orders").doc(orderId);
  const snap = await orderRef.get();
  if (!snap.exists) throw new ShiprocketError("Order not found.");
  const order = snap.data() as Record<string, unknown>;
  const listingId = String(order.listingId ?? "");
  const buyerId = String(order.buyerId ?? "");
  const sellerId = String(order.sellerId ?? "");
  const amount = Number(order.amount ?? 0);

  const [listingSnap, detailsSnap, sellerSnap, buyerSnap] = await Promise.all([
    listingId ? db.collection("listings").doc(listingId).get() : null,
    listingId
      ? db.collection("listings").doc(listingId).collection("private").doc("details").get()
      : null,
    sellerId ? db.collection("users").doc(sellerId).get() : null,
    buyerId ? db.collection("users").doc(buyerId).get() : null,
  ]);
  const listing = listingSnap?.data() as Record<string, unknown> | undefined;
  const pickup = asAddressMap(detailsSnap?.data()?.pickupAddress);
  if (!pickup) {
    throw new ShiprocketError(
      "Seller pickup address is missing or unstructured; the seller must re-save it in Settings."
    );
  }
  const seller = sellerSnap?.data() as Record<string, unknown> | undefined;
  const sellerName = String(seller?.name ?? "").trim() || "Trega seller";
  const sellerPhone = toTenDigit(seller?.phone);
  if (sellerPhone.length !== 10) {
    throw new ShiprocketError("Seller phone number is missing or invalid.");
  }
  const sellerEmail =
    typeof seller?.email === "string" && seller.email ? seller.email : undefined;
  const buyerAddr = asAddressMap(order.deliveryAddress);
  if (!buyerAddr || !buyerAddr.name) {
    throw new ShiprocketError("Buyer delivery address is missing.");
  }
  const buyerPhone = toTenDigit(buyerAddr.phone);
  if (buyerPhone.length !== 10) {
    throw new ShiprocketError("Buyer phone number is missing or invalid.");
  }
  const buyer = buyerSnap?.data() as Record<string, unknown> | undefined;
  const buyerEmail =
    typeof buyer?.email === "string" && buyer.email ? buyer.email : undefined;
  const freight = freightFor(order, listing);
  const title = String(
    listing?.title ?? order.listingTitle ?? "Trega order"
  ).slice(0, 100);

  const setStep = async (step: ShipmentStep) =>
    orderRef.update({ shipmentStep: step });

  // Step 1: pickup location (idempotent by nickname lookup).
  await setStep("pickup_location");
  const pickupLocation = await ensurePickupLocation(
    sellerId,
    sellerName,
    sellerPhone,
    sellerEmail,
    pickup
  );

  // Step 2: Shiprocket order (skip when a previous attempt stored one).
  let srShipmentId = Number(order.srShipmentId ?? 0) || undefined;
  let srOrderId = Number(order.srOrderId ?? 0) || undefined;
  if (!srShipmentId) {
    await setStep("create_order");
    const buyerName = splitName(buyerAddr.name);
    const created = (await srRequest("/orders/create/adhoc", {
      method: "POST",
      body: {
        order_id: orderId,
        order_date: shiprocketOrderDate(new Date()),
        pickup_location: pickupLocation,
        channel_id: "",
        billing_customer_name: buyerName.first,
        billing_last_name: buyerName.last,
        billing_address: buyerAddr.line1,
        billing_address_2: buyerAddr.line2 ?? "",
        billing_city: buyerAddr.city,
        billing_pincode: buyerAddr.pincode,
        billing_state: buyerAddr.state,
        billing_country: "India",
        ...(buyerEmail ? { billing_email: buyerEmail } : {}),
        billing_phone: buyerPhone,
        shipping_is_billing: true,
        order_items: [
          {
            name: title,
            sku: listingId,
            units: 1,
            selling_price: String(amount),
            discount: "",
            tax: "",
            hsn: "",
          },
        ],
        payment_method: "Prepaid",
        sub_total: amount,
        total_discount: 0,
        length: freight.length,
        breadth: freight.breadth,
        height: freight.height,
        weight: freight.weight,
        order_type: "",
      },
    })) as Record<string, unknown>;
    srOrderId = Number(created.order_id ?? 0) || undefined;
    srShipmentId = Number(created.shipment_id ?? 0) || undefined;
    if (!srShipmentId) {
      throw new ShiprocketError(
        "Shiprocket order creation returned no shipment id."
      );
    }
    await orderRef.update({ srOrderId, srShipmentId, shipmentStep: "assign_awb" });
  }

  // Step 3: AWB assignment (this debits the wallet; skip if stored).
  let awbCode = typeof order.awbCode === "string" ? order.awbCode : undefined;
  let courierName =
    typeof order.courierName === "string" ? order.courierName : undefined;
  let etd = typeof order.etd === "string" ? order.etd : undefined;
  if (!awbCode) {
    const choice = await chooseCourier(
      pickup.pincode as string,
      buyerAddr.pincode as string,
      freight.weight,
      amount
    );
    const assigned = (await srRequest("/courier/assign/awb", {
      method: "POST",
      body: choice.courierId
        ? { shipment_id: srShipmentId, courier_id: choice.courierId }
        : { shipment_id: srShipmentId },
    })) as Record<string, unknown>;
    if (assigned.awb_assign_status !== 1) {
      throw new ShiprocketError(
        `Shiprocket AWB assignment failed: ${shiprocketMessage(assigned, 200)}`
      );
    }
    const data = (assigned.response as Record<string, unknown> | undefined)
      ?.data as Record<string, unknown> | undefined;
    awbCode = String(data?.awb_code ?? "");
    courierName = String(data?.courier_name ?? "");
    if (!awbCode) {
      throw new ShiprocketError("Shiprocket AWB assignment returned no AWB code.");
    }
    if (choice.etd) etd = choice.etd;
    await orderRef.update({
      awbCode,
      courierName,
      ...(etd ? { etd } : {}),
      shipmentStep: "request_pickup",
    });
  }

  // Step 4: request pickup from the seller's address.
  await setStep("request_pickup");
  const picked = (await srRequest("/courier/generate/pickup", {
    method: "POST",
    body: { shipment_id: [srShipmentId] },
  })) as Record<string, unknown>;
  if (picked.pickup_status !== 1) {
    throw new ShiprocketError(
      `Shiprocket pickup request failed: ${shiprocketMessage(picked, 200)}`
    );
  }
  const response = picked.response as Record<string, unknown> | undefined;
  const pickupDate = String(response?.pickup_scheduled_date ?? "");

  // Commit: shipment fields, fulfillment status (only when the order is
  // still `placed`, never overwrite a manual admin move), and a pickup
  // notification for both parties. The FCM push goes out via the
  // onNotificationCreate trigger, never awaited here.
  const fresh = await orderRef.get();
  const currentStatus = String(
    (fresh.data() as Record<string, unknown> | undefined)?.status ?? "placed"
  );
  const update: Record<string, unknown> = {
    shipmentStatus: "pickup_scheduled",
    shipmentStep: "done",
    shipmentError: admin.firestore.FieldValue.delete(),
    ...(pickupDate ? { pickupScheduledDate: pickupDate } : {}),
    trackingNote: `Pickup scheduled with ${courierName}, AWB ${awbCode}`,
    ...statusHistoryUpdate([
      {
        status: "shipment_booked",
        by: "system",
        note: `Shipment booked with ${courierName}. AWB ${awbCode}.`,
      },
      ...(currentStatus === "placed"
        ? [
            {
              status: "pickup_scheduled",
              by: "system" as const,
              note: pickupDate
                ? `Pickup scheduled for ${pickupDate}.`
                : "Pickup scheduled with the seller.",
            },
          ]
        : []),
    ]),
  };
  if (currentStatus === "placed") update.status = "pickup_scheduled";
  const batch = db.batch();
  batch.update(orderRef, update);
  queueNotification(batch, buyerId, {
    type: NotificationType.shipmentBooked,
    title: "Shipment booked",
    body: `Your order is booked for pickup. AWB ${awbCode}.`,
    data: { orderId },
  });
  queueNotification(batch, sellerId, {
    type: NotificationType.shipmentBooked,
    title: "Courier pickup scheduled",
    body: `Keep "${title}" packed and ready. AWB ${awbCode}.`,
    data: { orderId },
  });
  // Pickup scheduled mail to both sides, same batch as the
  // booking commit. queueMail never throws and skips a side
  // with no email on file.
  const pickupMailVariables = {
    itemTitle: title,
    itemPhotoUrl:
      typeof order.listingPhotoUrl === "string"
        ? order.listingPhotoUrl
        : undefined,
    amount,
    sellerCity:
      typeof listing?.city === "string" && listing.city
        ? (listing.city as string)
        : undefined,
    courierName: courierName || undefined,
    awbCode: awbCode || undefined,
    pickupDate: pickupDate || undefined,
    etd: etd || undefined,
    orderId,
  };
  await queueMail(db, batch, {
    key: `pickup_scheduled:${orderId}:buyer`,
    toUid: buyerId,
    template: "pickup_scheduled_buyer",
    orderId,
    variables: pickupMailVariables,
  });
  await queueMail(db, batch, {
    key: `pickup_scheduled:${orderId}:seller`,
    toUid: sellerId,
    template: "pickup_scheduled_seller",
    orderId,
    variables: pickupMailVariables,
  });
  await batch.commit();
  logger.info("Shiprocket shipment created", {
    orderId,
    awbCode,
    courierName,
  });
}

/**
 * Claims and creates a shipment for one order. Returns a reason instead
 * of throwing for the expected no-op cases (not paid, already handled,
 * Shiprocket not configured); unexpected failures land on the order doc
 * as `shipmentStatus: "failed"` for the admin to retry.
 */
export async function createShipmentForOrder(
  orderId: string
): Promise<{ created: boolean; reason?: string }> {
  const db = admin.firestore();
  const orderRef = db.collection("orders").doc(orderId);
  const claim = await db.runTransaction(async (tx) => {
    const snap = await tx.get(orderRef);
    if (!snap.exists) return "missing";
    const d = snap.data() as Record<string, unknown>;
    if (d.paymentStatus !== "SUCCESS") return "not_paid";
    // A cancelled or returned order must never book a courier or debit
    // the wallet, whatever path asks (sweep, seller submit, admin
    // retry).
    if (d.status === "cancelled" || d.status === "returned") {
      return "cancelled";
    }
    const st = d.shipmentStatus as string | undefined;
    if (st === "creating" || st === "pickup_scheduled") return "already";
    // Explicit AWB guard: an order that already carries an AWB has a
    // booked shipment. Booking again would debit the wallet twice
    // for one parcel, so this is a hard skip, independent of the
    // shipmentStatus checks above.
    if (typeof d.awbCode === "string" && d.awbCode.trim() !== "") {
      return "already";
    }
    if (d.deliveryType === "express") {
      // Express orders are fulfilled manually via Shiprocket Quick.
      // Mark manual so the admin panel shows the Quick instruction;
      // never auto-create a standard shipment for them.
      tx.update(orderRef, {
        shipmentStatus: "manual",
        shipmentError: admin.firestore.FieldValue.delete(),
        ...statusHistoryUpdate({
          status: "shipment_manual",
          by: "system",
          note: "Express order. The Trega team books the courier manually.",
        }),
      });
      return "manual_express";
    }
    if (st === "failed") return "failed_awaiting_retry";
    if (!credentials()) return "not_configured";
    tx.update(orderRef, {
      shipmentStatus: "creating",
      shipmentStep: "pickup_location",
      shipmentError: admin.firestore.FieldValue.delete(),
    });
    return "claimed";
  });
  if (claim !== "claimed") {
    logger.info("Shiprocket shipment skipped", { orderId, reason: claim });
    return { created: false, reason: claim };
  }
  try {
    await runShipmentSteps(orderId);
    return { created: true };
  } catch (e) {
    const message = e instanceof Error ? e.message : "Unknown shipment error";
    logger.error("Shiprocket shipment failed", { orderId, message });
    const failBatch = db.batch();
    failBatch.update(orderRef, {
      shipmentStatus: "failed",
      shipmentError: message.slice(0, 500),
      ...statusHistoryUpdate({
        status: "shipment_failed",
        by: "system",
        // Generic note only: raw provider errors stay in
        // shipmentError for the admin, never in party-visible history.
        note: "Shipment booking failed. Support will retry the booking.",
      }),
    });
    // Tell the seller once per failed attempt: they are holding the
    // parcel. The buyer sees "Shipment is being arranged" on the
    // tracking screen instead of a worrying push.
    const failedSnap = await orderRef.get();
    const failedSellerId = failedSnap.data()?.sellerId as string | undefined;
    if (failedSellerId) {
      queueNotification(failBatch, failedSellerId, {
        type: NotificationType.shipmentUpdate,
        title: "Shipment booking needs support",
        body: "Courier booking for your order did not go through. Keep the parcel packed, support will retry the booking.",
        data: { orderId },
      });
    }
    await failBatch.commit();
    return { created: false, reason: message };
  }
}

/**
 * Trigger entry: fires on every order update, acts only on the payment
 * flip. A paid standard order is held for parcel info
 * (`shipmentStatus: "awaiting_parcel"` with a 12 hour `parcelDeadline`)
 * and the seller is asked for the packed weight and box size; the
 * shipment is created when the seller replies (`submitParcelInfo`) or
 * when the hourly sweep fires after the deadline. A paid express order
 * is marked `manual` as before (no Shiprocket calls), and the seller
 * is still asked for parcel info, since the team needs the weight for
 * the manual Quick booking. Never throws.
 */
export async function onOrderPaidHandler(
  orderId: string,
  before: Record<string, unknown> | undefined,
  after: Record<string, unknown> | undefined
): Promise<void> {
  if (!after) return;
  // Metrics: this trigger fires on every order update, so it is
  // the single place ordersByStatus diffs are counted (courier,
  // admin, sweep and cancellation transitions alike). Order
  // creation is counted in acceptBid, since update triggers never
  // fire for creates. Best-effort: a metrics failure must never
  // break shipment handling, and recomputeMetrics is the backstop.
  if (before?.status !== after.status) {
    try {
      const metricsDb = admin.firestore();
      const metricsBatch = metricsDb.batch();
      queueOrderStatusDelta(
        metricsBatch,
        before?.status as string | undefined,
        after.status as string | undefined
      );
      await metricsBatch.commit();
    } catch (e) {
      logger.warn("onOrderPaid: order status metrics failed", {
        orderId,
        error: String(e),
      });
    }
  }
  if (before?.paymentStatus === "SUCCESS") return;
  if (after.paymentStatus !== "SUCCESS") return;
  // A late payment on a cancelled order is recorded for manual
  // refund only. Never book a shipment for it.
  if (after.status === "cancelled") return;
  if (after.shipmentStatus) return;
  const db = admin.firestore();
  const orderRef = db.collection("orders").doc(orderId);
  const sellerId = typeof after.sellerId === "string" ? after.sellerId : "";
  const isExpress = after.deliveryType === "express";
  const listingTitle =
    typeof after.listingTitle === "string" && after.listingTitle.trim()
      ? after.listingTitle.trim()
      : null;
  const itemRef = listingTitle ? `"${listingTitle}"` : "your order";
  try {
    const batch = db.batch();
    if (isExpress) {
      batch.update(orderRef, {
        shipmentStatus: "manual",
        shipmentError: admin.firestore.FieldValue.delete(),
        ...statusHistoryUpdate({
          status: "shipment_manual",
          by: "system",
          note: "Express order. The Trega team books the courier manually.",
        }),
      });
    } else {
      batch.update(orderRef, {
        shipmentStatus: "awaiting_parcel",
        parcelDeadline: admin.firestore.Timestamp.fromMillis(
          Date.now() + PARCEL_HOLD_MS
        ),
        ...statusHistoryUpdate({
          status: "awaiting_parcel",
          by: "system",
          note: "Waiting for the seller to add parcel details.",
        }),
      });
    }
    if (sellerId) {
      queueNotification(batch, sellerId, {
        type: NotificationType.parcelInfoNeeded,
        title: isExpress
          ? "Add parcel details for quick delivery"
          : "Add parcel details to ship your order",
        body: isExpress
          ? `Payment received for ${itemRef}. Add the packed weight and box size so the team can book the quick delivery.`
          : `Payment received for ${itemRef}. Add the packed weight and box size so the courier can be booked. If you do not add them within 12 hours, the order ships with standard parcel sizes.`,
        data: { orderId },
      });
      // Pack order mail to the seller, beside the parcel ask.
      // queueMail never throws and skips when no email is on file.
      const fees = after.fees as { sellerPayout?: number } | undefined;
      await queueMail(db, batch, {
        key: `pack_order:${orderId}:seller`,
        toUid: sellerId,
        template: "pack_order",
        orderId,
        variables: {
          itemTitle: listingTitle ?? "your item",
          itemPhotoUrl:
            typeof after.listingPhotoUrl === "string"
              ? after.listingPhotoUrl
              : undefined,
          amount: typeof after.amount === "number" ? after.amount : undefined,
          sellerPayout:
            typeof fees?.sellerPayout === "number"
              ? fees.sellerPayout
              : undefined,
          orderId,
        },
      });
    }
    await batch.commit();
  } catch (e) {
    logger.error("Shiprocket onOrderPaid failed", {
      orderId,
      error: e instanceof Error ? e.message : String(e),
    });
  }
}

/**
 * Seller submits the packed parcel size after a sale. The caller must
 * own the order's listing (checked against both the order and the
 * listing docs). The four fields are written on the order doc; a
 * standard order still awaiting parcel info ships at once, in this
 * same process. Express orders only record the fields, the team books
 * those manually via Quick and needs the weight for the booking.
 */
export async function submitParcelInfoHandler(
  uid: string,
  input: {
    orderId?: string;
    weightKg?: unknown;
    lengthCm?: unknown;
    breadthCm?: unknown;
    heightCm?: unknown;
  }
): Promise<{ submitted: true; shipmentCreated: boolean }> {
  const { orderId } = input;
  assertDocId(orderId, "orderId");
  const weightKg = assertParcelValue(
    input.weightKg,
    "Weight",
    PARCEL_MIN_WEIGHT_KG,
    PARCEL_MAX_WEIGHT_KG,
    "kg"
  );
  const lengthCm = assertParcelValue(
    input.lengthCm,
    "Length",
    PARCEL_MIN_DIM_CM,
    PARCEL_MAX_DIM_CM,
    "cm"
  );
  const breadthCm = assertParcelValue(
    input.breadthCm,
    "Breadth",
    PARCEL_MIN_DIM_CM,
    PARCEL_MAX_DIM_CM,
    "cm"
  );
  const heightCm = assertParcelValue(
    input.heightCm,
    "Height",
    PARCEL_MIN_DIM_CM,
    PARCEL_MAX_DIM_CM,
    "cm"
  );

  const db = admin.firestore();
  const orderRef = db.collection("orders").doc(orderId);
  const orderSnap = await orderRef.get();
  const order = orderSnap.data();
  if (!orderSnap.exists || !order) {
    throw new HttpsError("not-found", "Order not found.");
  }
  const listingId = typeof order.listingId === "string" ? order.listingId : "";
  if (!listingId) {
    throw new HttpsError("not-found", "Listing not found.");
  }
  const listingSnap = await db.collection("listings").doc(listingId).get();
  const listing = listingSnap.data();
  if (!listingSnap.exists || !listing) {
    throw new HttpsError("not-found", "Listing not found.");
  }
  if (listing.sellerId !== uid || order.sellerId !== uid) {
    throw new HttpsError(
      "permission-denied",
      "Only the seller can add parcel details."
    );
  }

  // Idempotent resubmit: the same four values again (double tap,
  // retried call) must not duplicate the confirmation or history.
  const unchanged =
    order.weightKg === weightKg &&
    order.lengthCm === lengthCm &&
    order.breadthCm === breadthCm &&
    order.heightCm === heightCm;
  if (!unchanged) {
    const parcelBatch = db.batch();
    parcelBatch.update(orderRef, {
      weightKg,
      lengthCm,
      breadthCm,
      heightCm,
      ...statusHistoryUpdate({
        status: "parcel_info_received",
        by: "seller",
        note: `Parcel details received: ${weightKg} kg, ${lengthCm} x ${breadthCm} x ${heightCm} cm.`,
      }),
    });
    // Confirm receipt to the seller. Before this, submitting parcel
    // details was silent until the shipment booked, so a seller who
    // closed the app had no record that the answer landed.
    queueNotification(parcelBatch, uid, {
      type: NotificationType.parcelInfoReceived,
      title: "Parcel details received",
      body:
        order.deliveryType === "express"
          ? "Thanks, your parcel details are saved. The team will book the quick delivery."
          : "Thanks, your parcel details are saved. Courier booking will proceed now.",
      data: { orderId },
    });
    await parcelBatch.commit();
  }

  let shipmentCreated = false;
  if (
    order.deliveryType !== "express" &&
    order.shipmentStatus === "awaiting_parcel"
  ) {
    const result = await createShipmentForOrder(orderId);
    shipmentCreated = result.created;
  }
  return { submitted: true as const, shipmentCreated };
}

/**
 * Sends the next parcel reminder when one is due. The expected
 * reminder count grows by one every PARCEL_REMINDER_INTERVAL_MS since
 * the hold started (standard orders) or since payment (express
 * orders), capped at PARCEL_MAX_REMINDERS. The count is stored on the
 * order as parcelRemindersSent so hourly runs never double-send.
 * Returns true when a reminder went out. Never throws on a single
 * order: a reminder failure must not block the shipping sweep.
 */
async function maybeSendParcelReminder(
  doc: admin.firestore.QueryDocumentSnapshot,
  startedAtMs: number,
  deadlineMs: number | null,
  now: number
): Promise<boolean> {
  try {
    const data = doc.data();
    if (parcelFrom(data) !== null) return false;
    // Reminders only make sense while the order still waits for its
    // first booking step. Once the status moves past placed (pickup
    // scheduled, delivered, returned, cancelled), the parcel ask is
    // moot: an express order the team already booked and delivered
    // must not keep pinging the seller for parcel details. A missing
    // status on a legacy order still counts as waiting.
    const orderStatus = typeof data.status === "string" ? data.status : "";
    if (orderStatus !== "" && orderStatus !== "placed") return false;
    const sellerId = typeof data.sellerId === "string" ? data.sellerId : "";
    if (!sellerId) return false;
    const elapsed = now - startedAtMs;
    if (elapsed < PARCEL_REMINDER_INTERVAL_MS) return false;
    const expected = Math.min(
      PARCEL_MAX_REMINDERS,
      Math.floor(elapsed / PARCEL_REMINDER_INTERVAL_MS)
    );
    const sent =
      typeof data.parcelRemindersSent === "number"
        ? data.parcelRemindersSent
        : 0;
    if (expected <= sent) return false;
    const listingTitle =
      typeof data.listingTitle === "string" && data.listingTitle.trim()
        ? data.listingTitle.trim()
        : null;
    const itemRef = listingTitle ? `"${listingTitle}"` : "your order";
    const db = admin.firestore();
    const batch = db.batch();
    if (deadlineMs !== null) {
      const hoursLeft = Math.max(
        1,
        Math.round((deadlineMs - now) / (60 * 60 * 1000))
      );
      queueNotification(batch, sellerId, {
        type: NotificationType.parcelInfoNeeded,
        title: "Parcel details still needed",
        body: `Your order for ${itemRef} is waiting. Add the packed weight and box size so the courier can be booked. About ${hoursLeft} hour${hoursLeft === 1 ? "" : "s"} left before it ships with standard parcel sizes.`,
        data: { orderId: doc.id },
      });
    } else {
      queueNotification(batch, sellerId, {
        type: NotificationType.parcelInfoNeeded,
        title: "Parcel details still needed for quick delivery",
        body: `Your order for ${itemRef} is waiting. Add the packed weight and box size so the team can book the quick delivery.`,
        data: { orderId: doc.id },
      });
    }
    batch.update(doc.ref, {
      parcelRemindersSent: expected,
      parcelLastReminderAt: admin.firestore.Timestamp.fromMillis(now),
    });
    await batch.commit();
    return true;
  } catch (e) {
    logger.warn("shipAwaitingParcels: parcel reminder failed", {
      orderId: doc.id,
      error: String(e),
    });
    return false;
  }
}

/**
 * Express orders carry no parcel deadline, so their reminders run
 * from the payment time for one day. Single-field query on
 * shipmentStatus, filters in code, no composite index needed.
 */
async function sendExpressParcelReminders(now: number): Promise<void> {
  const db = admin.firestore();
  const snap = await db
    .collection("orders")
    .where("shipmentStatus", "==", "manual")
    .limit(200)
    .get();
  for (const doc of snap.docs) {
    const data = doc.data();
    if (data.paymentStatus !== "SUCCESS") continue;
    if (data.status === "cancelled") continue;
    const paidAtMs =
      (data.paidAt as admin.firestore.Timestamp | undefined)?.toMillis?.() ??
      0;
    if (paidAtMs === 0) continue;
    if (now - paidAtMs > PARCEL_EXPRESS_REMINDER_WINDOW_MS) continue;
    await maybeSendParcelReminder(doc, paidAtMs, null, now);
  }
}

/**
 * Hourly: ship paid orders whose 12 hour parcel hold expired without
 * a seller reply. Category defaults apply when no parcel fields exist
 * (see `freightFor`). Single-field query on `shipmentStatus` plus an
 * in-code deadline filter, no composite index needed. At most 100
 * orders attempted per run; the next run catches the rest. Orders
 * with no `parcelDeadline` are skipped, their hold cannot be proven.
 */
export async function shipAwaitingParcelsHandler(): Promise<{
  shipped: number;
}> {
  const db = admin.firestore();
  const now = Date.now();
  const snap = await db
    .collection("orders")
    .where("shipmentStatus", "==", "awaiting_parcel")
    .limit(200)
    .get();
  let attempted = 0;
  let shipped = 0;
  for (const doc of snap.docs) {
    // A cancelled or returned order must never be reminded or booked,
    // even when an admin cancelled it inside the parcel hold.
    const sweepStatus = doc.data().status;
    if (sweepStatus === "cancelled" || sweepStatus === "returned") continue;
    const deadlineMs =
      (
        doc.data().parcelDeadline as
          | admin.firestore.Timestamp
          | undefined
      )?.toMillis?.() ?? 0;
    if (deadlineMs === 0) continue;
    if (deadlineMs > now) {
      // Still inside the hold: ping the seller again on the reminder
      // cadence until parcel details arrive or the deadline passes.
      await maybeSendParcelReminder(
        doc,
        deadlineMs - PARCEL_HOLD_MS,
        deadlineMs,
        now
      );
      continue;
    }
    if (attempted >= 100) break;
    attempted++;
    // Record the fallback before booking, so the timeline explains
    // why standard parcel sizes were used even if booking then
    // fails and support retries it. Guarded so an order stuck in
    // awaiting_parcel (for example Shiprocket unconfigured) does
    // not collect one entry per hourly run.
    const existingHistory = doc.data().statusHistory as
      | Array<{ status?: string }>
      | undefined;
    const alreadyRecorded = (existingHistory ?? []).some(
      (entry) => entry.status === "parcel_deadline_passed"
    );
    if (!alreadyRecorded) {
      const deadlineBatch = db.batch();
      appendStatusHistory(deadlineBatch, doc.ref, {
        status: "parcel_deadline_passed",
        by: "system",
        note: "The parcel deadline passed. Booking proceeds with standard parcel sizes for the category.",
      });
      await deadlineBatch.commit();
    }
    const result = await createShipmentForOrder(doc.id);
    if (result.created) shipped++;
  }
  await sendExpressParcelReminders(now);
  return { shipped };
}

/**
 * Admin retry for a failed shipment, or force-book an order still
 * awaiting parcel info (ships with category defaults when the seller
 * never replied). Resumes from the stored step.
 */
export async function retryShipmentHandler(
  isAdmin: boolean,
  orderId: unknown
): Promise<{ ok: boolean }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin only.");
  }
  if (typeof orderId !== "string" || !orderId) {
    throw new HttpsError("invalid-argument", "orderId is required.");
  }
  const db = admin.firestore();
  const ref = db.collection("orders").doc(orderId);
  const claim = await db.runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) return "missing";
    const d = snap.data() as Record<string, unknown>;
    if (d.paymentStatus !== "SUCCESS") return "not_paid";
    // A cancelled or returned order is never force-booked.
    if (d.status === "cancelled" || d.status === "returned") {
      return "cancelled";
    }
    const st = d.shipmentStatus as string | undefined;
    if (st !== "failed" && st !== "awaiting_parcel") return "not_failed";
    // A completed booking (AWB assigned and pickup requested) is
    // never rebooked. A partial booking with an AWB but a failed
    // pickup request resumes at the pickup step inside
    // runShipmentSteps, which skips the stored AWB, so the wallet
    // is never debited twice.
    if (
      typeof d.awbCode === "string" &&
      d.awbCode.trim() !== "" &&
      d.shipmentStep === "done"
    ) {
      return "not_failed";
    }
    if (!credentials()) return "not_configured";
    tx.update(ref, {
      shipmentStatus: "creating",
      shipmentError: admin.firestore.FieldValue.delete(),
    });
    return "claimed";
  });
  if (claim === "missing") throw new HttpsError("not-found", "Order not found.");
  if (claim === "not_paid") {
    throw new HttpsError("failed-precondition", "Order is not paid.");
  }
  if (claim === "cancelled") {
    throw new HttpsError(
      "failed-precondition",
      "Order is cancelled or returned."
    );
  }
  if (claim === "not_failed") {
    throw new HttpsError(
      "failed-precondition",
      "Shipment is not in a failed or awaiting-parcel state."
    );
  }
  if (claim === "not_configured") {
    throw new HttpsError(
      "failed-precondition",
      "Shiprocket is not configured (secrets missing)."
    );
  }
  try {
    await runShipmentSteps(orderId);
    return { ok: true };
  } catch (e) {
    const message = e instanceof Error ? e.message : "Unknown shipment error";
    const retryFailBatch = db.batch();
    retryFailBatch.update(ref, {
      shipmentStatus: "failed",
      shipmentError: message.slice(0, 500),
      ...statusHistoryUpdate({
        status: "shipment_failed",
        by: "admin",
        note: "Shipment booking failed again. Support will retry the booking.",
      }),
    });
    const retrySnap = await ref.get();
    const retrySellerId = retrySnap.data()?.sellerId as string | undefined;
    if (retrySellerId) {
      queueNotification(retryFailBatch, retrySellerId, {
        type: NotificationType.shipmentUpdate,
        title: "Shipment booking needs support",
        body: "Courier booking for your order did not go through again. Keep the parcel packed, support will retry the booking.",
        data: { orderId },
      });
    }
    await retryFailBatch.commit();
    throw new HttpsError("internal", `Shipment retry failed: ${message}`);
  }
}

// ------------------------------------------------------------- webhook ---

/** Forward-only rank for order statuses, shared with the app-facing
 * history helpers in orderHistory.ts. Terminal states rank highest. */
const STATUS_RANK: Record<string, number> = ORDER_STATUS_RANK;

/** Shiprocket order status_code to Trega order status. */
const SR_STATUS_MAP: Record<number, string> = {
  4: "pickup_scheduled",
  12: "pickup_scheduled",
  13: "pickup_scheduled",
  6: "picked_up",
  20: "in_transit",
  19: "out_for_delivery",
  7: "delivered",
  5: "cancelled",
  9: "returned",
  15: "returned",
  16: "returned",
  17: "returned",
};

function notificationDoc(
  type: string,
  title: string,
  body: string,
  orderId: string
): Record<string, unknown> {
  return {
    type,
    title,
    body,
    data: { orderId },
    read: false,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
  };
}

/**
 * Shiprocket tracking webhook. Auth is the panel-configured security
 * token in the `x-api-key` header compared in constant time; there is
 * no HMAC signature. Returns 200 for every validly authenticated call
 * (Shiprocket wants only 200s), including unknown orders.
 */
export async function handleShiprocketWebhook(
  apiKeyHeader: string | string[] | undefined,
  body: unknown
): Promise<{ ok: boolean; status: number }> {
  let expected = "";
  try {
    expected = SHIPROCKET_WEBHOOK_KEY.value();
  } catch {
    expected = "";
  }
  const provided = Array.isArray(apiKeyHeader) ? apiKeyHeader[0] : apiKeyHeader;
  if (
    !expected ||
    !provided ||
    provided.length !== expected.length ||
    !timingSafeEqual(Buffer.from(provided), Buffer.from(expected))
  ) {
    return { ok: false, status: 401 };
  }
  const payload = (body ?? {}) as Record<string, unknown>;
  const awb = String(payload.awb ?? "");
  const orderId = String(payload.order_id ?? "");
  const db = admin.firestore();
  let ref: admin.firestore.DocumentReference | null = null;
  let preData: Record<string, unknown> | undefined;
  if (orderId) {
    const snap = await db.collection("orders").doc(orderId).get();
    if (snap.exists) {
      ref = snap.ref;
      preData = snap.data() as Record<string, unknown>;
    }
  }
  if (!ref && awb) {
    const q = await db
      .collection("orders")
      .where("awbCode", "==", awb)
      .limit(1)
      .get();
    if (!q.empty) {
      ref = q.docs[0].ref;
      preData = q.docs[0].data() as Record<string, unknown>;
    }
  }
  if (!ref) {
    logger.warn("Shiprocket webhook for unknown order", { orderId, awb });
    return { ok: true, status: 200 };
  }
  const orderRef = ref;
  const statusId = Number(payload.current_status_id ?? 0);
  const mapped = SR_STATUS_MAP[statusId];
  const scans = Array.isArray(payload.scans) ? payload.scans : [];
  const latest = scans[scans.length - 1] as Record<string, unknown> | undefined;
  const note = latest
    ? `${String(latest.activity ?? "")}${latest.location ? `, ${String(latest.location)}` : ""}`.trim()
    : String(payload.current_status ?? "");
  const etd = String(payload.etd ?? "");
  const courierName = String(payload.courier_name ?? "");

  // Shipping mail, prepared before the transaction (email lookup
  // is a read) and queued inside it only when the forward status
  // move actually lands. The pre-read forward check keeps a late
  // or repeated scan from preparing mail for a move that will
  // not happen; deterministic keys collapse any race that slips
  // through. prepareMailSafe never throws.
  const preparedMails: PreparedMail[] = [];
  const mailSides: Record<
    string,
    Array<{ side: string; template: MailTemplate; uid: string }>
  > = {
    pickup_scheduled: [
      {
        side: "buyer",
        template: "pickup_scheduled_buyer",
        uid: String(preData?.buyerId ?? ""),
      },
      {
        side: "seller",
        template: "pickup_scheduled_seller",
        uid: String(preData?.sellerId ?? ""),
      },
    ],
    picked_up: [
      {
        side: "buyer",
        template: "picked_up_buyer",
        uid: String(preData?.buyerId ?? ""),
      },
      {
        side: "seller",
        template: "picked_up_seller",
        uid: String(preData?.sellerId ?? ""),
      },
    ],
    in_transit: [
      {
        side: "buyer",
        template: "in_transit_buyer",
        uid: String(preData?.buyerId ?? ""),
      },
    ],
    out_for_delivery: [
      {
        side: "buyer",
        template: "out_for_delivery_buyer",
        uid: String(preData?.buyerId ?? ""),
      },
    ],
    delivered: [
      {
        side: "buyer",
        template: "delivered_buyer",
        uid: String(preData?.buyerId ?? ""),
      },
      {
        side: "seller",
        template: "delivered_seller",
        uid: String(preData?.sellerId ?? ""),
      },
    ],
  };
  const currentPreStatus = String(preData?.status ?? "placed");
  if (
    mapped &&
    mailSides[mapped] &&
    assertForwardTransition(currentPreStatus, mapped, STATUS_RANK) &&
    !(mapped === "delivered" && preData?.deliveredAt)
  ) {
    let sellerCity: string | undefined;
    if (mapped === "pickup_scheduled" && preData?.listingId) {
      try {
        const listingSnap = await db
          .collection("listings")
          .doc(String(preData.listingId))
          .get();
        const city = listingSnap.data()?.city;
        if (typeof city === "string" && city) sellerCity = city;
      } catch {
        sellerCity = undefined;
      }
    }
    const fees = preData?.fees as { sellerPayout?: number } | undefined;
    const shippingVariables = {
      itemTitle:
        typeof preData?.listingTitle === "string" && preData.listingTitle
          ? preData.listingTitle
          : "your item",
      itemPhotoUrl:
        typeof preData?.listingPhotoUrl === "string"
          ? preData.listingPhotoUrl
          : undefined,
      amount:
        typeof preData?.amount === "number" ? preData.amount : undefined,
      sellerPayout:
        typeof fees?.sellerPayout === "number" ? fees.sellerPayout : undefined,
      sellerCity,
      courierName:
        courierName ||
        (typeof preData?.courierName === "string"
          ? preData.courierName
          : undefined),
      awbCode:
        awb ||
        (typeof preData?.awbCode === "string" ? preData.awbCode : undefined),
      pickupDate:
        typeof preData?.pickupScheduledDate === "string"
          ? preData.pickupScheduledDate
          : undefined,
      etd:
        etd || (typeof preData?.etd === "string" ? preData.etd : undefined),
      orderId: orderRef.id,
    };
    for (const side of mailSides[mapped]) {
      if (!side.uid) continue;
      const prepared = await prepareMailSafe(db, {
        key: `${mapped}:${orderRef.id}:${side.side}`,
        toUid: side.uid,
        template: side.template,
        orderId: orderRef.id,
        variables: shippingVariables,
      });
      if (prepared) preparedMails.push(prepared);
    }
  }

  await db.runTransaction(async (tx) => {
    const snap = await tx.get(orderRef);
    if (!snap.exists) return;
    const d = snap.data() as Record<string, unknown>;
    const current = String(d.status ?? "placed");
    const update: Record<string, unknown> = {};
    const history: Array<{
      status: string;
      by: "courier";
      note?: string;
    }> = [];
    if (note) update.trackingNote = note.slice(0, 500);
    if (etd) update.etd = etd;
    if (courierName && !d.courierName) update.courierName = courierName;

    const buyerId = String(d.buyerId ?? "");
    const sellerId = String(d.sellerId ?? "");
    const notify = (
      uid: string,
      type: string,
      title: string,
      body: string
    ): void => {
      if (!uid) return;
      tx.set(
        db.collection("users").doc(uid).collection("notifications").doc(),
        notificationDoc(type, title, body, orderRef.id)
      );
    };

    // Pickup error (Shiprocket status 14) is not a status move. Record
    // and tell the seller once per distinct error state: repeat scans
    // with the same error must not re-notify.
    const pickupError =
      "Pickup error reported by the courier, check the Shiprocket panel.";
    if (statusId === 14 && d.shipmentError !== pickupError) {
      update.shipmentError = pickupError;
      history.push({
        status: "pickup_error",
        by: "courier",
        note: "The courier reported a pickup problem. Support is on it.",
      });
      notify(
        sellerId,
        NotificationType.shipmentUpdate,
        "Courier pickup issue",
        "The courier reported a pickup problem for your order. Keep the parcel packed, support is on it."
      );
    }

    // Forward-only: stale or repeated scans never move the order
    // backward, and a terminal order (delivered, cancelled, returned)
    // never moves again. assertForwardTransition encodes both rules.
    if (mapped && assertForwardTransition(current, mapped, STATUS_RANK)) {
      update.status = mapped;
      history.push({
        status: mapped,
        by: "courier",
        ...(note ? { note: note.slice(0, 500) } : {}),
      });
    }

    if (update.status === "pickup_scheduled") {
      // Booking normally sets this state and notifies with the AWB.
      // This path covers orders moved here by the courier alone, so
      // it uses the generic update type and never duplicates the
      // shipment_booked notification.
      notify(
        buyerId,
        NotificationType.shipmentUpdate,
        "Pickup scheduled",
        "Pickup is scheduled for your order."
      );
      notify(
        sellerId,
        NotificationType.shipmentUpdate,
        "Courier pickup scheduled",
        "Keep the parcel packed and ready for pickup."
      );
    }
    if (update.status === "picked_up") {
      notify(
        buyerId,
        NotificationType.pickedUp,
        "Order picked up",
        "Your order was picked up from the seller and is on its way."
      );
      notify(
        sellerId,
        NotificationType.pickedUp,
        "Parcel picked up",
        "The courier picked up your parcel. We will update you as it moves."
      );
    }
    if (update.status === "in_transit") {
      notify(
        buyerId,
        NotificationType.shipmentUpdate,
        "Order in transit",
        "Your order is in transit to your city."
      );
    }
    if (update.status === "out_for_delivery") {
      notify(
        buyerId,
        NotificationType.outForDelivery,
        "Out for delivery",
        "Your order is out for delivery. Please keep your phone reachable."
      );
    }
    if (update.status === "delivered") {
      // Delivery rule: courier delivery stamps courierDeliveredAt
      // only. deliveredAt stays unset until the buyer confirms (or
      // the 48 hour auto-confirm sweep fires), because deliveredAt
      // starts the 72 hour support window. The settlement record
      // opens as pending now so the hourly sweep can find the order.
      // Legacy guard: an order that already carries deliveredAt
      // (delivered under the old rule, or stamped by an admin) keeps
      // it untouched and gets no confirm prompt.
      if (!d.courierDeliveredAt && !d.deliveredAt) {
        update.courierDeliveredAt =
          admin.firestore.FieldValue.serverTimestamp();
      }
      if (!d.settlementStatus) {
        update.settlementStatus = "pending";
      }
      if (!d.deliveredAt) {
        notify(
          buyerId,
          NotificationType.deliveryConfirmNeeded,
          "Confirm your delivery",
          "The courier marked your order delivered. Open the order and confirm you received it. If you do not confirm within 48 hours, delivery confirms automatically. You can report a problem from the tracking screen."
        );
        notify(
          sellerId,
          NotificationType.shipmentUpdate,
          "Order delivered",
          "The courier marked your order delivered. We are waiting for the buyer to confirm receipt."
        );
      }
    }
    if (update.status === "returned") {
      for (const uid of [buyerId, sellerId]) {
        notify(
          uid,
          NotificationType.shipmentUpdate,
          "Order returned",
          "The shipment is on its way back to the seller."
        );
      }
    }
    if (update.status === "cancelled") {
      for (const uid of [buyerId, sellerId]) {
        notify(
          uid,
          NotificationType.shipmentUpdate,
          "Order cancelled",
          "The courier cancelled this shipment. Open the order for details, or write to contact@trega.in."
        );
      }
    }

    // Queue the prepared shipping mail in the same transaction,
    // only when the forward move landed. All reads are done, so
    // these writes keep the reads-before-writes rule.
    if (mapped && update.status === mapped) {
      for (const prepared of preparedMails) {
        queuePreparedMail(tx, prepared);
      }
    }

    if (history.length > 0) {
      Object.assign(update, statusHistoryUpdate(history));
    }
    if (Object.keys(update).length > 0) tx.update(orderRef, update);
  });
  return { ok: true, status: 200 };
}
