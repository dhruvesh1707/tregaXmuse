import * as admin from "firebase-admin";

/**
 * Shared inbox-notification plumbing, used by every module that tells a
 * user something happened (marketplace, payments, admin, Shiprocket,
 * disputes). It lives in its own module because `payments.ts` needs to
 * queue payment notifications and `marketplace.ts` imports fee helpers
 * from `payments.ts`: defining the notifier in `marketplace.ts` would
 * make the two modules import each other.
 *
 * Delivery is async: callables only write the inbox doc and return; the
 * `onNotificationCreate` trigger fires on the new doc and sends the
 * matching FCM push, claimed via `pushSent` (see marketplace.ts).
 */

/** Notification kinds written to `users/{uid}/notifications`. */
export const NotificationType = {
  bidReceived: "bid_received",
  outbid: "outbid",
  bidAccepted: "bid_accepted",
  bidRejected: "bid_rejected",
  listingFlagged: "listing_flagged",
  shipmentUpdate: "shipment_update",
  parcelInfoNeeded: "parcel_info_needed",
  paymentReceived: "payment_received",
  fulfillmentUpdate: "fulfillment_update",
  disputeFiled: "dispute_filed",
  disputeResolved: "dispute_resolved",
  settlementPaid: "settlement_paid",
  acceptanceExpired: "acceptance_expired",
  // Feature build 2026-12-19: price drops, saved searches, ratings,
  // delivery confirmation, and the order-workflow additions.
  priceDrop: "price_drop",
  savedSearchMatch: "saved_search_match",
  ratingReceived: "rating_received",
  deliveryConfirmed: "delivery_confirmed",
  deliveryConfirmNeeded: "delivery_confirm_needed",
  parcelInfoReceived: "parcel_info_received",
  shipmentBooked: "shipment_booked",
  pickedUp: "picked_up",
  outForDelivery: "out_for_delivery",
  supportWindowEnding: "support_window_ending",
  settlementEligible: "settlement_eligible",
  // Commit 2 (2026-12-19): support tickets and the referral UPI
  // program. Deep links: support_reply carries data.ticketId, the
  // referral types carry data.payoutId.
  supportReply: "support_reply",
  referralRewardReady: "referral_reward_ready",
  referralPayoutPaid: "referral_payout_paid",
  referralPayoutRejected: "referral_payout_rejected",
} as const;

/** Queues one inbox notification on a write batch. The matching FCM
 * push is delivered asynchronously by the `onNotificationCreate`
 * trigger firing on this doc, never awaited by the caller, so
 * accept/reject/payment return the moment the batch commits. */
/**
 * Push consent, read from `users/{uid}.settings` (App Store
 * guideline 4.5.4). Two independent choices:
 *
 * - Transactional ("Order and offer updates" in Settings): bids,
 *   offers, orders, delivery, payments, support replies and other
 *   activity the user caused or is part of. Price-drop and
 *   saved-search alerts count as activity here because the user
 *   asked for them by wishlisting an item or saving a search.
 *   Default ON for users who granted the OS permission, because
 *   the Settings toggle promises exactly this coverage. The
 *   legacy `settings.notifications` key (the single toggle older
 *   app builds wrote) is read as this choice when the new key is
 *   absent, so an old "off" keeps being honored.
 * - Marketing ("Offers and promotions" in Settings): campaign
 *   pushes from `sendCampaign`. One unified permission covers
 *   everything: granting the system notification permission
 *   turns both choices on together, and the app records that
 *   as `settings.pushMarketing === true`. Users who granted
 *   permission before the toggle existed have no stored
 *   choice; they count as on while they hold a live FCM
 *   token, because the permission they granted is the same
 *   unified one. An explicit `pushMarketing === false` in
 *   Settings always wins and is never overridden.
 *
 * Turning push off never hides anything: every transactional
 * event still lands in the in-app inbox
 * (`users/{uid}/notifications`); only the FCM tray push is
 * skipped.
 */
export interface PushConsent {
  transactional: boolean;
  marketing: boolean;
}

export function pushConsentFor(
  userData: admin.firestore.DocumentData | undefined
): PushConsent {
  const settings = (userData?.settings ?? {}) as Record<string, unknown>;
  const transactional =
    typeof settings.pushTransactional === "boolean"
      ? settings.pushTransactional
      : typeof settings.notifications === "boolean"
        ? settings.notifications
        : true;
  const tokens = userData?.fcmTokens;
  const hasLiveToken = Array.isArray(tokens) && tokens.length > 0;
  const marketing =
    typeof settings.pushMarketing === "boolean"
      ? settings.pushMarketing
      : hasLiveToken;
  return {
    transactional,
    marketing,
  };
}

export function queueNotification(
  batch: admin.firestore.WriteBatch,
  uid: string,
  n: {
    type: string;
    title: string;
    body: string;
    /** Deep-link payload, the app opens the matching screen on tap. */
    data?: {
      listingId?: string;
      bidId?: string;
      orderId?: string;
      ticketId?: string;
      payoutId?: string;
    };
  }
): void {
  batch.set(
    admin
      .firestore()
      .collection("users")
      .doc(uid)
      .collection("notifications")
      .doc(),
    {
      ...n,
      read: false,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    }
  );
}
