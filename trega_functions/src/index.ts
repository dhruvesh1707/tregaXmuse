/**
 * Trega marketplace Cloud Functions (Firebase project: tregaxmuse).
 *
 * - KYC: Aadhaar OTP via BulkPe (token from the BULKPE_API_TOKEN secret).
 * - Payments: Cashfree PG (CASHFREE_APP_ID / CASHFREE_SECRET_KEY / CASHFREE_ENV).
 * - Marketplace: listing review queue, structured bids/offers, orders.
 * - No buyer-seller chat anywhere by design.
 *
 * Security layers (see SECURITY.md notes in each module):
 * - `rateLimit.ts`: per-IP + per-account rate limiting with exponential
 *   backoff on every callable + the webhook; thresholds configurable via
 *   the console-only `config/rateLimits` doc (clients can't read it).
 * - `validate.ts`: strict schema validation on every external input.
 * - `storageCheck.ts`: magic-byte content check on uploads (Storage rules
 *   enforce content-type + size at upload time; this closes the
 *   fake-content-type hole).
 */
import * as admin from "firebase-admin";
import { setGlobalOptions } from "firebase-functions/v2";
import { onCall, HttpsError } from "firebase-functions/v2/https";
import { onRequest } from "firebase-functions/v2/https";
import { onDocumentCreated } from "firebase-functions/v2/firestore";
import { onDocumentUpdated } from "firebase-functions/v2/firestore";
import { onDocumentWritten } from "firebase-functions/v2/firestore";
import { onObjectFinalized } from "firebase-functions/v2/storage";
import { onSchedule } from "firebase-functions/v2/scheduler";
import * as logger from "firebase-functions/logger";

import {
  BULKPE_API_TOKEN,
  CASHFREE_APP_ID,
  CASHFREE_ENV,
  CASHFREE_SECRET_KEY,
  KYC_SALT,
  ADMIN_BOOTSTRAP_PHONE,
  SHIPROCKET_API_EMAIL,
  SHIPROCKET_API_PASSWORD,
  SHIPROCKET_WEBHOOK_KEY,
  ZEPTOMAIL_TOKEN,
} from "./config";
import { clientIp, rateLimit } from "./rateLimit";
import { requestAadhaarOtpHandler, verifyAadhaarOtpHandler } from "./kyc";
import {
  createCashfreeOrderHandler,
  handleCashfreeWebhook,
  verifyPaymentHandler,
} from "./payments";
import {
  acceptBidHandler,
  archiveSoldListingsHandler,
  cancelAcceptanceHandler,
  confirmDeliveryHandler,
  deleteListingHandler,
  deleteOwnListingHandler,
  editListingPriceHandler,
  expireAcceptancesHandler,
  onBidCreateHandler,
  onListingCreateHandler,
  onListingPrivateDetailsHandler,
  onListingUpdateHandler,
  onNotificationCreateHandler,
  placeBidHandler,
  recordListingViewHandler,
  rejectBidHandler,
  reviewListingHandler,
  sweepStaleDraftsHandler,
  updateListingPickupHandler,
} from "./marketplace";
import { hideRatingHandler, submitRatingHandler } from "./ratings";
import { blockUserHandler, unblockUserHandler } from "./blocks";
import { deleteSavedSearchHandler, saveSearchHandler } from "./alerts";
import {
  banUserHandler,
  bootstrapAdminHandler,
  cleanupLegacyKycFieldsHandler,
  sendCampaignHandler,
  setUserKycStatusHandler,
  unbanUserHandler,
  updateOrderFulfillmentHandler,
} from "./admin";
import { deleteAccountHandler } from "./account";
import {
  handleShiprocketWebhook,
  onOrderPaidHandler,
  retryShipmentHandler,
  shipAwaitingParcelsHandler,
  submitParcelInfoHandler,
} from "./shiprocket";
import {
  fileDisputeHandler,
  markSettlementPaidHandler,
  releaseSettlementsHandler,
  resolveDisputeHandler,
} from "./disputes";
import {
  listingPageHandler,
  listingsSitemapHandler,
} from "./listingPage";
import {
  closeSupportTicketHandler,
  createSupportTicketHandler,
  markSupportTicketReadHandler,
  replySupportTicketHandler,
} from "./support";
import { ackAdminAlertHandler, opsAlertSweepHandler } from "./opsAlerts";
import { recomputeMetricsHandler } from "./metrics";
import {
  attributeReferralHandler,
  getReferralInfoHandler,
  markReferralPayoutPaidHandler,
  processReferralRewardsHandler,
  rejectReferralPayoutHandler,
  submitPayoutUpiHandler,
} from "./referrals";
import { checkUploadedImage } from "./storageCheck";
import { onMailOutboxCreateHandler } from "./mailer";

admin.initializeApp();
setGlobalOptions({ region: "asia-south1", maxInstances: 10 });

// Warm instances (perf fix, 2026-11-13): functions scale to zero by
// default, so the first offer or payment after idle paid a multi-second
// cold start. The six callables a user waits on (createCashfreeOrder,
// verifyPayment, placeBid, acceptBid, rejectBid, cancelAcceptance)
// carry minInstances: 1 + 512MiB, so one instance stays awake and
// answers at once. Billed idle time, roughly $6-10 per function per
// month, approved by the founder. Applied per function, never
// globally: triggers, admin callables, and recordListingView (the app
// never waits on it) still scale to zero.

const secrets = [BULKPE_API_TOKEN, CASHFREE_APP_ID, CASHFREE_SECRET_KEY, CASHFREE_ENV, KYC_SALT];

function requireAuthUid(req: { auth?: { uid: string } | null }): string {
  if (!req.auth?.uid) {
    throw new HttpsError("unauthenticated", "Sign in to continue.");
  }
  return req.auth.uid;
}

const ipOf = (request: { rawRequest?: unknown }) => clientIp(request.rawRequest);

// ---------------------------------------------------------------- KYC ------
export const requestAadhaarOtp = onCall({ secrets }, async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("kycOtp", { uid, ip: ipOf(request) });
  return requestAadhaarOtpHandler(uid, request.data?.aadhaarNumber);
});

export const verifyAadhaarOtp = onCall({ secrets }, async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("kycVerify", { uid, ip: ipOf(request) });
  return verifyAadhaarOtpHandler(uid, request.data?.refId, request.data?.otp);
});

// --------------------------------------------------------- Payments ---------
export const createCashfreeOrder = onCall(
  { secrets, minInstances: 1, memory: "512MiB" },
  async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("payments", { uid, ip: ipOf(request) });
  return createCashfreeOrderHandler(uid, {
    bidId: request.data?.bidId,
    customerPhone: request.data?.customerPhone,
    deliveryAddress: request.data?.deliveryAddress,
    deliveryType: request.data?.deliveryType,
  });
});

/**
 * Server-side payment verification. The app calls this after the Cashfree
 * SDK reports success and treats the order as paid ONLY when this returns
 * `paymentStatus: "SUCCESS"`, the SDK's on-device callback alone is never
 * trusted (it only means the sheet reported success on that phone).
 */
export const verifyPayment = onCall(
  { secrets, minInstances: 1, memory: "512MiB" },
  async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("payments", { uid, ip: ipOf(request) });
  return verifyPaymentHandler(uid, request.data?.orderId);
});

/**
 * Cashfree PG webhook. Register this URL in the Cashfree dashboard:
 * https://asia-south1-tregaxmuse.cloudfunctions.net/cashfreeWebhook
 */
export const cashfreeWebhook = onRequest(
  { secrets: [CASHFREE_SECRET_KEY] },
  async (req, res) => {
    if (req.method !== "POST") {
      res.status(405).send("Method not allowed");
      return;
    }
    try {
      await rateLimit("webhook", { ip: clientIp(req) });
    } catch (e) {
      if (e instanceof HttpsError && e.code === "resource-exhausted") {
        res.status(429).send("Too many requests");
        return;
      }
      throw e;
    }
    // Use the raw body for signature verification (available on the
    // Express request that firebase-functions v2 provides).
    const rawBody: Buffer = (req as unknown as { rawBody?: Buffer }).rawBody
      ?? Buffer.from(JSON.stringify(req.body ?? {}), "utf8");

    const result = await handleCashfreeWebhook(
      rawBody,
      req.header("x-webhook-signature"),
      req.header("x-webhook-timestamp")
    );
    if (!result.ok) {
      logger.warn("cashfreeWebhook rejected", { reason: result.reason });
      res.status(400).send(result.reason ?? "rejected");
      return;
    }
    res.status(200).send("ok");
  }
);

// ------------------------------------------------------- Marketplace -------
export const onListingCreate = onDocumentCreated(
  "listings/{listingId}",
  async (event) => {
    await onListingCreateHandler(event.params.listingId, event.data?.data());
  }
);

/**
 * Listing updates drive the publish safety checks (a draft whose
 * media just landed), saved-search matching and category stats when
 * a listing goes live, and stats refreshes when it leaves live or
 * changes price. See safety.ts for the publish sequence.
 */
export const onListingUpdate = onDocumentUpdated(
  "listings/{listingId}",
  async (event) => {
    await onListingUpdateHandler(
      event.params.listingId,
      event.data?.before.data(),
      event.data?.after.data()
    );
  }
);

/**
 * The private details doc (pickup address, serial) lands in parallel
 * with the media update during publish. This trigger re-attempts the
 * safety checks when it arrives second, and rechecks a serial added
 * after the checks already ran.
 */
export const onListingPrivateDetailsWrite = onDocumentWritten(
  "listings/{listingId}/private/details",
  async (event) => {
    await onListingPrivateDetailsHandler(event.params.listingId);
  }
);

/**
 * Hourly: run the publish checks for drafts older than 30 minutes
 * that have photos but never got checked (older app builds, or a
 * publish interrupted after the media step), so nothing hangs in
 * draft forever.
 */
export const sweepStaleDrafts = onSchedule(
  {
    schedule: "every 60 minutes",
    region: "asia-south1",
  },
  async () => {
    const { checked } = await sweepStaleDraftsHandler();
    logger.info("sweepStaleDrafts: checked drafts", { checked });
  }
);

export const reviewListing = onCall(async (request) => {
  await rateLimit("adminOps", { uid: request.auth?.uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return reviewListingHandler(isAdmin, {
    listingId: request.data?.listingId,
    decision: request.data?.decision,
    reason: request.data?.reason,
  });
});

/**
 * Permanent admin delete of a listing (doc + bids + media). The hard
 * counterpart to reviewListing's reject; sold listings are refused
 * because an order references them.
 */
export const deleteListing = onCall(async (request) => {
  await rateLimit("adminOps", { uid: request.auth?.uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return deleteListingHandler(isAdmin, {
    listingId: request.data?.listingId,
  });
});

/**
 * Seller deletes their own listing (My Listings). Refused when the
 * listing is sold or has an accepted offer; the accepted offer reserves
 * it for the winning buyer until they pay.
 */
export const deleteOwnListing = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("listingDelete", { uid, ip: ipOf(request) });
  return deleteOwnListingHandler(uid, {
    listingId: request.data?.listingId,
  });
});

/**
 * Hourly: archive sold listings older than 48h so they leave the public
 * view (single-doc reads of archived listings are restricted to the
 * seller, the buyer and admins). Runs on the service account, no auth.
 */
export const archiveSoldListings = onSchedule(
  {
    schedule: "every 60 minutes",
    region: "asia-south1",
  },
  async () => {
    const { archived } = await archiveSoldListingsHandler();
    logger.info("archiveSoldListings: archived listings", { archived });
  }
);

/**
 * Hourly: expire accepted offers unpaid for 24 hours, freeing the
 * listing for offers again. Skips bids with a SUCCESS order or a
 * payment in flight (see expireAcceptancesHandler).
 */
export const expireAcceptances = onSchedule(
  {
    schedule: "every 60 minutes",
    region: "asia-south1",
  },
  async () => {
    const { expired } = await expireAcceptancesHandler();
    logger.info("expireAcceptances: expired offers", { expired });
  }
);

export const placeBid = onCall(
  { minInstances: 1, memory: "512MiB" },
  async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("bids", { uid, ip: ipOf(request) });
  return placeBidHandler(uid, {
    listingId: request.data?.listingId,
    amount: request.data?.amount,
  });
});

/**
 * New bid → notifies the seller ("new bid") and the previous highest
 * bidder if outbid. Single-field query inside; no composite index needed.
 */
export const onBidCreate = onDocumentCreated(
  "bids/{bidId}",
  async (event) => {
    await onBidCreateHandler(event.params.bidId, event.data?.data());
  }
);

/**
 * New inbox notification → sends the matching FCM push. Push delivery
 * used to be awaited inside the accept/reject callables, so the seller
 * waited for pushes to other people before Accept confirmed. Now the
 * callables only write the inbox doc and return; this trigger delivers
 * the push asynchronously (perf fix, 2026-11-13). Delivery is claimed
 * in a transaction inside the handler, so a trigger redelivery never
 * double-sends. No warm instance on purpose: a cold start only delays
 * a push by seconds, and the inbox doc itself is immediate.
 */
export const onNotificationCreate = onDocumentCreated(
  "users/{uid}/notifications/{notificationId}",
  async (event) => {
    await onNotificationCreateHandler(
      event.params.uid,
      event.params.notificationId,
      event.data?.data()
    );
  }
);

/**
 * New mail outbox doc, send the transactional email via ZeptoMail.
 * Callers only queue the doc inside their own batch or transaction;
 * this trigger claims it through the mailSent marker and sends, so
 * redelivery never double-sends. The ZeptoMail secret is declared
 * here only, queue-only functions never see it. Region comes from
 * setGlobalOptions (asia-south1), same as the other triggers.
 */
export const onMailOutboxCreate = onDocumentCreated(
  {
    document: "mailOutbox/{mailId}",
    secrets: [ZEPTOMAIL_TOKEN],
  },
  async (event) => {
    await onMailOutboxCreateHandler(event.params.mailId);
  }
);

export const acceptBid = onCall(
  { minInstances: 1, memory: "512MiB" },
  async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("bids", { uid, ip: ipOf(request) });
  return acceptBidHandler(uid, { bidId: request.data?.bidId });
});

export const rejectBid = onCall(
  { minInstances: 1, memory: "512MiB" },
  async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("bids", { uid, ip: ipOf(request) });
  return rejectBidHandler(uid, { bidId: request.data?.bidId });
});

export const cancelAcceptance = onCall(
  { minInstances: 1, memory: "512MiB" },
  async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("bids", { uid, ip: ipOf(request) });
  return cancelAcceptanceHandler(uid, { bidId: request.data?.bidId });
});

/**
 * Instagram-style listing view counter. The app calls this only after the
 * detail screen has been continuously visible for 3 seconds (IG's video-view
 * threshold). Seller self-views never count; replays count after a 1-hour
 * per-viewer cooldown. Replaces the old client-side `viewCount` increment.
 */
export const recordListingView = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("views", { uid, ip: ipOf(request) });
  return recordListingViewHandler(uid, { listingId: request.data?.listingId });
});

/**
 * Seller price edit for a live or in-review listing. The only price
 * path after publish (rules block direct client price writes):
 * records the previous price, re-runs price sanity, and notifies
 * favouriters on a drop.
 */
export const editListingPrice = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("listingEdit", { uid, ip: ipOf(request) });
  return editListingPriceHandler(uid, {
    listingId: request.data?.listingId,
    price: request.data?.price,
  });
});

/**
 * Seller pickup-point edit: private address and coordinates plus the
 * public city and rounded approximate coordinates. Booked shipments
 * keep their original pickup location.
 */
export const updateListingPickup = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("listingEdit", { uid, ip: ipOf(request) });
  return updateListingPickupHandler(uid, {
    listingId: request.data?.listingId,
    pickupAddress: request.data?.pickupAddress,
    pickupLat: request.data?.pickupLat,
    pickupLng: request.data?.pickupLng,
    pickupAccuracyM: request.data?.pickupAccuracyM,
    locationSource: request.data?.locationSource,
  });
});

/**
 * Buyer confirms receipt of a delivered order. Starts the 72-hour
 * support window (deliveredAt); without a confirm, the hourly sweep
 * auto-confirms 48 hours after the courier delivery mark.
 */
export const confirmDelivery = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("deliveryConfirm", { uid, ip: ipOf(request) });
  return confirmDeliveryHandler(uid, { orderId: request.data?.orderId });
});

/** Rate the other party of a delivered order, one rating per side. */
export const submitRating = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("ratings", { uid, ip: ipOf(request) });
  return submitRatingHandler(uid, {
    orderId: request.data?.orderId,
    stars: request.data?.stars,
    text: request.data?.text,
  });
});

/**
 * Block a user (Guideline 1.2): hides their listings from the
 * caller, refuses offers between the pair in both directions, and
 * rejects open offers between the pair at block time. The blocked
 * user is never notified. Unblock restores visibility; rejected
 * offers stay rejected and a fresh offer may be sent.
 */
export const blockUser = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("blocks", { uid, ip: ipOf(request) });
  return blockUserHandler(uid, { targetUid: request.data?.targetUid });
});

export const unblockUser = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("blocks", { uid, ip: ipOf(request) });
  return unblockUserHandler(uid, { targetUid: request.data?.targetUid });
});

/** Save a search (query plus optional category, price cap, city). */
export const saveSearch = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("savedSearches", { uid, ip: ipOf(request) });
  return saveSearchHandler(uid, {
    query: request.data?.query,
    categoryId: request.data?.categoryId,
    maxPrice: request.data?.maxPrice,
    city: request.data?.city,
  });
});

export const deleteSavedSearch = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("savedSearches", { uid, ip: ipOf(request) });
  return deleteSavedSearchHandler(uid, {
    searchId: request.data?.searchId,
  });
});

// ------------------------------------------------------------- Admin ------
// Privileged mutations for the admin panel (admin custom claim required).
// Categories are managed directly through Firestore rules (`isAdmin()`).

/**
 * One-shot self-service admin bootstrap. The founder signs in to the admin
 * panel with their phone number, claims admin access, and this grants the
 * `admin` custom claim, but ONLY when the caller's verified phone number
 * matches the ADMIN_BOOTSTRAP_PHONE secret. Set it with:
 *   firebase functions:secrets:set ADMIN_BOOTSTRAP_PHONE   # e.g. +919876543210
 */
export const bootstrapAdmin = onCall(
  { secrets: [ADMIN_BOOTSTRAP_PHONE] },
  async (request) => {
    const uid = requireAuthUid(request);
    await rateLimit("bootstrap", { uid, ip: ipOf(request) });
    return bootstrapAdminHandler(
      uid,
      request.auth?.token?.phone_number,
      ADMIN_BOOTSTRAP_PHONE.value()
    );
  }
);

export const setUserKycStatus = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return setUserKycStatusHandler(isAdmin, uid, {
    uid: request.data?.uid,
    status: request.data?.status,
    note: request.data?.note,
  });
});

/**
 * Send a custom campaign push (text + optional image + optional
 * listing/category deep link) to users who opted in to marketing
 * pushes.
 * Admin claim required; one `campaigns` doc is kept as history.
 */
export const sendCampaign = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });  const isAdmin = request.auth?.token?.admin === true;
  return sendCampaignHandler(isAdmin, uid, {
    title: request.data?.title,
    body: request.data?.body,
    imageUrl: request.data?.imageUrl,
    linkType: request.data?.linkType,
    listingId: request.data?.listingId,
    categoryId: request.data?.categoryId,
  });
});

/**
 * Admin-only one-time cleanup of pre-minimization KYC fields
 * (see cleanupLegacyKycFieldsHandler). Defaults to a dry run
 * that only reports counts.
 */
export const cleanupLegacyKycFields = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return cleanupLegacyKycFieldsHandler(isAdmin, {
    dryRun: request.data?.dryRun,
  });
});

export const updateOrderFulfillment = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return updateOrderFulfillmentHandler(isAdmin, {
    orderId: request.data?.orderId,
    status: request.data?.status,
    trackingNote: request.data?.trackingNote,
  });
});

/**
 * Ban a user: blocks the account, records the phone and Aadhaar
 * identity so they cannot return on a fresh account, rejects their
 * listings and cancels their open bids.
 */
export const banUser = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return banUserHandler(isAdmin, uid, {
    uid: request.data?.uid,
    reason: request.data?.reason,
  });
});

export const unbanUser = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return unbanUserHandler(isAdmin, uid, {
    uid: request.data?.uid,
  });
});

/** Hide or unhide a rating; aggregates recompute over visible ones. */
export const hideRating = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return hideRatingHandler(isAdmin, {
    ratingId: request.data?.ratingId,
    hidden: request.data?.hidden,
  });
});

// ---------------------------------------------------------- Shiprocket ---
// Courier integration (see shiprocket.ts). When an order's payment flips
// to SUCCESS, onOrderPaid holds the standard order for parcel info
// (12 hours) and asks the seller for the packed weight and box size.
// The seller's reply ships it at once, otherwise the hourly
// shipAwaitingParcels sweep ships it with category defaults when the
// hold expires. Express orders stay manual for Quick booking. Tracking
// updates arrive on the courierTracking webhook and move the order
// forward. The webhook function is deliberately NOT named *shiprocket*:
// Shiprocket rejects callback URLs containing `shiprocket`,
// `kartrocket`, `sr` or `kr`.

/**
 * Paid order: hold a standard order for parcel info (12 hours) or mark
 * an express order manual, and ask the seller for the packed parcel
 * size in both cases. No-ops on every update except the payment flip,
 * and never throws.
 */
export const onOrderPaid = onDocumentUpdated(
  {
    document: "orders/{orderId}",
    secrets: [SHIPROCKET_API_EMAIL, SHIPROCKET_API_PASSWORD],
  },
  async (event) => {
    await onOrderPaidHandler(
      event.params.orderId,
      event.data?.before.data() as Record<string, unknown> | undefined,
      event.data?.after.data() as Record<string, unknown> | undefined
    );
  }
);

/** Admin retry for a failed shipment, or force-book an order awaiting parcel info. */
export const retryShipment = onCall(
  { secrets: [SHIPROCKET_API_EMAIL, SHIPROCKET_API_PASSWORD] },
  async (request) => {
    const uid = requireAuthUid(request);
    await rateLimit("shipmentRetry", { uid, ip: ipOf(request) });
    const isAdmin = request.auth?.token?.admin === true;
    return retryShipmentHandler(isAdmin, request.data?.orderId);
  }
);

/**
 * Seller submits the packed parcel size after a sale. A standard order
 * still awaiting parcel info ships at once; express orders only record
 * the fields for the manual Quick booking. Shiprocket secrets are
 * declared because a submission can trigger shipment creation.
 */
export const submitParcelInfo = onCall(
  { secrets: [SHIPROCKET_API_EMAIL, SHIPROCKET_API_PASSWORD] },
  async (request) => {
    const uid = requireAuthUid(request);
    await rateLimit("parcelInfo", { uid, ip: ipOf(request) });
    return submitParcelInfoHandler(uid, {
      orderId: request.data?.orderId,
      weightKg: request.data?.weightKg,
      lengthCm: request.data?.lengthCm,
      breadthCm: request.data?.breadthCm,
      heightCm: request.data?.heightCm,
    });
  }
);

/**
 * Hourly: ship paid orders whose 12 hour parcel hold expired without
 * a seller reply, using category defaults. Shiprocket secrets are
 * declared because the sweep creates shipments.
 */
export const shipAwaitingParcels = onSchedule(
  {
    schedule: "every 60 minutes",
    region: "asia-south1",
    secrets: [SHIPROCKET_API_EMAIL, SHIPROCKET_API_PASSWORD],
  },
  async () => {
    const { shipped } = await shipAwaitingParcelsHandler();
    logger.info("shipAwaitingParcels: shipped orders", { shipped });
  }
);

/**
 * Shiprocket tracking webhook. Register this URL in the Shiprocket
 * panel (Settings, API, Webhooks) with the SHIPROCKET_WEBHOOK_KEY
 * security token. Always answers 200 for validly authenticated calls.
 */
export const courierTracking = onRequest(
  { secrets: [SHIPROCKET_WEBHOOK_KEY] },
  async (req, res) => {
    if (req.method !== "POST") {
      res.status(405).send("Method not allowed");
      return;
    }
    try {
      await rateLimit("webhook", { ip: clientIp(req) });
    } catch (e) {
      if (e instanceof HttpsError && e.code === "resource-exhausted") {
        res.status(429).send("Too many requests");
        return;
      }
      throw e;
    }
    const result = await handleShiprocketWebhook(
      req.header("x-api-key"),
      req.body
    );
    res.status(result.status).send(result.ok ? "ok" : "unauthorized");
  }
);

// ------------------------------------------------- Disputes + settlement -
// Post-delivery support (see disputes.ts): the buyer has 72 hours after
// delivery to report a problem; filing freezes the seller's settlement
// until the admin resolves it. Payouts move by manual UPI transfer;
// `markSettlementPaid` is the record, and `releaseSettlements` flips
// delivered orders to payout-eligible once the window passes.

/** Buyer reports a problem with a delivered order, inside 72 hours. */
export const fileDispute = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("disputes", { uid, ip: ipOf(request) });
  return fileDisputeHandler(uid, {
    orderId: request.data?.orderId,
    reason: request.data?.reason,
    description: request.data?.description,
    photoUrls: request.data?.photoUrls,
  });
});

/** Admin resolves an open report, buyer favor (refund) or seller favor. */
export const resolveDispute = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return resolveDisputeHandler(isAdmin, {
    orderId: request.data?.orderId,
    decision: request.data?.decision,
    note: request.data?.note,
    refundReference: request.data?.refundReference,
  });
});

/** Admin marks a payout as sent, with the payment reference. */
export const markSettlementPaid = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return markSettlementPaidHandler(isAdmin, {
    orderId: request.data?.orderId,
    reference: request.data?.reference,
  });
});

/**
 * Hourly: flip delivered orders whose 72-hour window passed with no
 * open report from `pending` to `eligible`, so the admin can pay them.
 */
export const releaseSettlements = onSchedule(
  {
    schedule: "every 60 minutes",
    region: "asia-south1",
  },
  async () => {
    const { released } = await releaseSettlementsHandler();
    logger.info("releaseSettlements: released payouts", { released });
  }
);

// ---------------------------------------------------------- Account --------
/**
 * Deletes the caller's account and EVERY record tied to it (listings,
 * bids, orders, reviews, reports, notifications, KYC, media, the Auth
 * user itself). No undo, the app gates this behind an explicit
 * confirmation dialog.
 */
export const deleteAccount = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("deleteAccount", { uid, ip: ipOf(request) });
  return deleteAccountHandler(uid);
});

// ------------------------------------------------------------ Uploads ------
// Content-level upload validation: deletes any new object under
// `listingMedia/` or `avatars/` whose magic bytes aren't a real image.
// (Storage rules enforce `image/*` content-type + 10 MB at upload time;
// this closes the fake-content-type hole. See storageCheck.ts.)
export const validateUpload = onObjectFinalized(
  {
    // The Storage bucket lives in us-east1, Eventarc requires the
    // trigger in the same region as the bucket. (The global default
    // stays asia-south1 for everything else.)
    region: "us-east1",
  },
  async (event) => {
    await checkUploadedImage(event.data.name, event.data.bucket);
  },
);

// ------------------------------------------------- Public listing pages --
// SEO Phase 3: server-rendered listing pages + dynamic listings sitemap.
// Public GET endpoints (NOT callables, so no callable rate limiter); all
// canonical / sitemap URLs are built on https://trega.in inside
// listingPage.ts (PUBLIC_BASE_URL), tregaxmuse.web.app stays internal.
export const listingPage = onRequest(async (req, res) => {
  await listingPageHandler(req, res);
});

export const listingsSitemap = onRequest(async (_req, res) => {
  await listingsSitemapHandler(res);
});

// ------------------------------------------------------- Support -------
// In-app support tickets (commit 2): users talk to the Trega team,
// never to each other. Photos upload to supportMedia/{ticketId}/
// after creation and attach through a reply.

export const createSupportTicket = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("support", { uid, ip: ipOf(request) });
  return createSupportTicketHandler(uid, {
    category: request.data?.category,
    subject: request.data?.subject,
    text: request.data?.text,
    orderId: request.data?.orderId,
    listingId: request.data?.listingId,
  });
});

export const replySupportTicket = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("support", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return replySupportTicketHandler(uid, isAdmin, {
    ticketId: request.data?.ticketId,
    text: request.data?.text,
    photoUrl: request.data?.photoUrl,
  });
});

export const closeSupportTicket = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("support", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return closeSupportTicketHandler(uid, isAdmin, {
    ticketId: request.data?.ticketId,
  });
});

export const markSupportTicketRead = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("supportRead", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return markSupportTicketReadHandler(uid, isAdmin, {
    ticketId: request.data?.ticketId,
  });
});

// ------------------------------------------------------- Ops alerts ----
// Hourly sweep for stuck orders, ageing disputes and flagged
// referral payouts. Alerts land in adminAlerts for the admin
// panel; there is no mail path in Cloud Functions.

export const opsAlertSweep = onSchedule(
  {
    schedule: "every 60 minutes",
    region: "asia-south1",
  },
  async () => {
    const { raised } = await opsAlertSweepHandler();
    logger.info("opsAlertSweep: raised alerts", { raised });
  }
);

export const ackAdminAlert = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return ackAdminAlertHandler(isAdmin, uid, {
    alertId: request.data?.alertId,
  });
});

// ------------------------------------------------------- Metrics -------
// Maintained counters live in metricsCounters/global; this admin
// callable rebuilds them from bounded scans when they drift.

export const recomputeMetrics = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return recomputeMetricsHandler(isAdmin);
});

// ------------------------------------------------------- Referrals -----
// Rs 100 UPI rewards for referrer and invitee after the invitee's
// first qualifying order clears (see referrals.ts). The referrer
// side is capped by flags.referralRewardCap (default 10).

export const getReferralInfo = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("referrals", { uid, ip: ipOf(request) });
  return getReferralInfoHandler(uid);
});

export const attributeReferral = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("referrals", { uid, ip: ipOf(request) });
  return attributeReferralHandler(uid, { code: request.data?.code });
});

export const submitPayoutUpi = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("referrals", { uid, ip: ipOf(request) });
  return submitPayoutUpiHandler(uid, {
    payoutId: request.data?.payoutId,
    upiId: request.data?.upiId,
    saveForReuse: request.data?.saveForReuse,
  });
});

export const markReferralPayoutPaid = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return markReferralPayoutPaidHandler(isAdmin, uid, {
    payoutId: request.data?.payoutId,
    utr: request.data?.utr,
  });
});

export const rejectReferralPayout = onCall(async (request) => {
  const uid = requireAuthUid(request);
  await rateLimit("adminOps", { uid, ip: ipOf(request) });
  const isAdmin = request.auth?.token?.admin === true;
  return rejectReferralPayoutHandler(isAdmin, uid, {
    payoutId: request.data?.payoutId,
    reason: request.data?.reason,
  });
});

/**
 * Hourly: reward referrals whose invitee completed a qualifying
 * first order (settlement eligible or paid, Rs 500 or more, not
 * dispute-refunded). Creates the UPI payout records; the transfers
 * themselves are manual admin payments.
 */
export const processReferralRewards = onSchedule(
  {
    schedule: "every 60 minutes",
    region: "asia-south1",
  },
  async () => {
    const result = await processReferralRewardsHandler();
    logger.info("processReferralRewards: sweep finished", result);
  }
);
