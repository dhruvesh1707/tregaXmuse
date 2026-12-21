import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { assertDocId, assertText } from "./validate";
import { pushConsentFor, queueNotification, NotificationType } from "./notify";
import { phoneHashFor } from "./safety";
import { appendStatusHistory } from "./orderHistory";

/**
 * Admin-only operations for the Trega admin panel.
 *
 * The Firestore rules intentionally block clients from writing server-managed
 * fields (kycStatus, order status, …), so the admin panel performs these
 * privileged mutations through callables guarded by the `admin` custom claim.
 *
 * The very first admin bootstraps their own claim via `bootstrapAdmin`,
 * which only succeeds when the caller's verified phone number matches the
 * ADMIN_BOOTSTRAP_PHONE secret.
 */

export type AdminKycStatus = "verified" | "rejected";

const ORDER_STATUSES = [
  "placed",
  "pickup_scheduled",
  "picked_up",
  "in_transit",
  "out_for_delivery",
  "delivered",
  "cancelled",
  "returned",
] as const;

/** Human line per fulfillment status, for the update notification. */
const STATUS_LINES: Record<string, string> = {
  placed: "Your order was placed.",
  pickup_scheduled: "Pickup has been scheduled with the seller.",
  picked_up: "The item was picked up from the seller.",
  in_transit: "Your order is in transit.",
  out_for_delivery: "Your order is out for delivery.",
  delivered: "Your order has been delivered.",
  cancelled: "Your order was cancelled.",
  returned: "The shipment is on its way back to the seller.",
};

/**
 * One-shot self-service admin bootstrap. Grants `{admin: true}` to the
 * caller when, and only when, their verified Firebase Auth phone number
 * matches the ADMIN_BOOTSTRAP_PHONE secret (E.164, e.g. +919876543210).
 *
 * The phone number comes from the verified ID token, so it cannot be
 * spoofed. After this returns, the client must refresh its ID token
 * (`getIdToken(true)`) before the claim is visible.
 */
export async function bootstrapAdminHandler(
  uid: string,
  callerPhone: unknown,
  bootstrapPhone: string
): Promise<{ admin: true }> {
  if (typeof callerPhone !== "string" || callerPhone.length === 0) {
    throw new HttpsError(
      "permission-denied",
      "Admin bootstrap requires phone sign-in."
    );
  }
  if (!bootstrapPhone || callerPhone !== bootstrapPhone.trim()) {
    throw new HttpsError(
      "permission-denied",
      "This number is not authorized for admin access."
    );
  }
  await admin.auth().setCustomUserClaims(uid, { admin: true });
  return { admin: true as const };
}

/** Admin-only: mark a user's KYC as verified (badges them as a verified
 * seller) or rejected with an optional note.
 *
 * Writes:
 * - `users/{uid}`: kycStatus, verifiedSeller, kycNote (shown in the panel)
 * - `kycVerifications/{uid}` (merge): method 'manual' audit trail so the
 *   panel can tell a manual verification apart from an Aadhaar one
 * - `users/{uid}/notifications`: tells the user what happened, this is
 *   what unlocks selling / making offers in the app, so they get told.
 */
export async function setUserKycStatusHandler(
  isAdmin: boolean,
  adminUid: string,
  input: { uid?: string; status?: string; note?: string }
): Promise<{ kycStatus: AdminKycStatus }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { uid, status, note } = input;
  assertDocId(uid, "uid");
  if (status !== "verified" && status !== "rejected") {
    throw new HttpsError(
      "invalid-argument",
      "status must be 'verified' or 'rejected'."
    );
  }

  const db = admin.firestore();
  const userRef = db.collection("users").doc(uid);
  const snap = await userRef.get();
  if (!snap.exists) throw new HttpsError("not-found", "User not found.");

  const cleanNote =
    note === undefined ||
    note === null ||
    (typeof note === "string" && note.trim() === "")
      ? null
      : assertText(note, "note", 1, 1000);
  const batch = db.batch();
  batch.update(userRef, {
    kycStatus: status,
    verifiedSeller: status === "verified",
    kycNote: cleanNote ?? admin.firestore.FieldValue.delete(),
  });
  // Audit trail (merge, never clobbers an Aadhaar fingerprint if one exists).
  batch.set(
    db.collection("kycVerifications").doc(uid),
    {
      status: status === "verified" ? "verified" : "failed",
      method: "manual",
      verifiedBy: adminUid,
      note: cleanNote,
      reviewedAt: admin.firestore.FieldValue.serverTimestamp(),
      ...(status === "verified"
        ? { verifiedAt: admin.firestore.FieldValue.serverTimestamp() }
        : {}),
    },
    { merge: true }
  );
  // Tell the user.
  batch.set(userRef.collection("notifications").doc(), {
    type: status === "verified" ? "kyc_verified" : "kyc_rejected",
    title: status === "verified" ? "KYC verified" : "KYC rejected",
    body:
      status === "verified"
        ? "The Trega team verified your account. You can now sell items and make offers."
        : `The Trega team rejected your verification.${cleanNote ? ` Reason: ${cleanNote}` : ""}`,
    read: false,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  await batch.commit();
  return { kycStatus: status };
}

/** Admin-only: advance order fulfillment (status / tracking note).
 * Payment status is owned by the Cashfree webhook and cannot be set here. */
export async function updateOrderFulfillmentHandler(
  isAdmin: boolean,
  input: { orderId?: string; status?: string; trackingNote?: string }
): Promise<{ status: string }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { orderId, status, trackingNote } = input;
  assertDocId(orderId, "orderId");
  if (
    status !== undefined &&
    !(ORDER_STATUSES as readonly string[]).includes(status)
  ) {
    throw new HttpsError("invalid-argument", `Invalid order status: ${status}`);
  }

  const ref = admin.firestore().collection("orders").doc(orderId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Order not found.");

  const update: Record<string, unknown> = {};
  if (status !== undefined) update.status = status;
  if (trackingNote !== undefined) {
    if (typeof trackingNote !== "string") {
      throw new HttpsError("invalid-argument", "Invalid tracking note.");
    }
    const trimmedNote = trackingNote.trim();
    if (trimmedNote.length > 500) {
      throw new HttpsError(
        "invalid-argument",
        "Tracking note must be under 500 characters."
      );
    }
    update.trackingNote = trimmedNote;
  }
  if (Object.keys(update).length === 0) {
    throw new HttpsError("invalid-argument", "Nothing to update.");
  }
  const data = snap.data() ?? {};
  const statusChanged = status !== undefined && status !== data.status;
  // Delivery rule (see FIRESTORE_MODEL.md): a courier or admin
  // delivery mark sets courierDeliveredAt and status delivered, and
  // the buyer is asked to confirm. deliveredAt, the clock the 72-hour
  // support window runs on, is set by the buyer confirm or by the
  // 48-hour auto-confirm sweep, never here. Legacy orders whose
  // deliveredAt was stamped at courier delivery keep that timestamp;
  // the set-once settlement record opens on the first delivery mark.
  const awaitingConfirm = status === "delivered" && !data.deliveredAt;
  if (status === "delivered") {
    if (!data.courierDeliveredAt) {
      update.courierDeliveredAt = admin.firestore.FieldValue.serverTimestamp();
    }
    if (!data.settlementStatus) {
      update.settlementStatus = "pending";
    }
  }
  // A return after delivery holds the payout: no money goes out on an
  // order that is coming back. (A return before delivery never had a
  // settlement record, so there is nothing to hold.)
  if (
    status === "returned" &&
    (data.settlementStatus === "pending" ||
      data.settlementStatus === "eligible")
  ) {
    update.settlementStatus = "held";
  }
  const batch = admin.firestore().batch();
  batch.update(ref, update);
  if (statusChanged && status !== undefined) {
    const historyEntry: {
      status: string;
      at: admin.firestore.Timestamp;
      by: "admin";
      note?: string;
    } = {
      status,
      at: admin.firestore.Timestamp.now(),
      by: "admin",
    };
    if (typeof update.trackingNote === "string" && update.trackingNote) {
      historyEntry.note = update.trackingNote;
    }
    appendStatusHistory(batch, ref, historyEntry);
  }
  // Manual updates used to be silent; both parties now hear about them
  // (the Shiprocket webhook writes directly, never through here, so
  // nothing is notified twice). A fresh delivery mark asks the buyer
  // to confirm receipt instead of the generic update; the seller
  // hears that delivery is waiting on that confirmation.
  if (statusChanged || trackingNote !== undefined) {
    const title = (data.listingTitle as string | undefined) || "the item";
    const line =
      (status !== undefined ? STATUS_LINES[status] : undefined) ??
      "There is an update on your order.";
    const body =
      trackingNote !== undefined && update.trackingNote
        ? `${line} ${update.trackingNote as string}`
        : `${line} Order: “${title}”.`;
    if (statusChanged && awaitingConfirm) {
      queueNotification(batch, data.buyerId as string, {
        type: NotificationType.deliveryConfirmNeeded,
        data: { orderId },
        title: "Confirm your delivery",
        body: `"${title}" was marked delivered. Please confirm you received it from the tracking screen. If something is wrong, you can report a problem there.`,
      });
      queueNotification(batch, data.sellerId as string, {
        type: NotificationType.fulfillmentUpdate,
        data: { orderId },
        title: "Order update",
        body: `"${title}" was marked delivered. The buyer has been asked to confirm receipt.`,
      });
    } else {
      for (const uid of [data.buyerId as string, data.sellerId as string]) {
        queueNotification(batch, uid, {
          type: NotificationType.fulfillmentUpdate,
          data: { orderId },
          title: "Order update",
          body,
        });
      }
    }
  }
  await batch.commit();
  return { status: (status ?? (data.status as string)) || "placed" };
}

/**
 * Admin-only: send a custom campaign push (Zomato-style) to users
 * who opted in to marketing pushes. Text + optional image +
 * optional deep link (a live listing, or a category), the app routes
 * the tap through its notification_router (`campaign` type). One
 * `campaigns` doc is written per send as the admin history; the push is
 * deliberately NOT copied into user inboxes (promos are tray-only).
 *
 * Consent (App Store guideline 4.5.4): campaign pushes are
 * promotional, and Trega uses one unified notification
 * permission: granting it turns on order updates and offers
 * together, recorded as `settings.pushMarketing === true`.
 * Recipients are users with that grant, including users who
 * granted permission before the toggle existed (no stored
 * choice, live FCM token). Users who explicitly turned
 * "Offers and promotions" off are counted in
 * `skippedNoConsent` on the campaign doc and never sent to.
 */
export async function sendCampaignHandler(
  isAdmin: boolean,
  createdBy: string | undefined,
  input: {
    title?: string;
    body?: string;
    imageUrl?: string;
    linkType?: string;
    listingId?: string;
    categoryId?: string;
  }
): Promise<{
  recipients: number;
  sent: number;
  failed: number;
  skippedNoConsent: number;
}> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const title = assertText(input.title, "title", 1, 100);
  const body = assertText(input.body, "body", 1, 300);

  // Optional image: a plain https URL. FCM and the devices fetch it;
  // this function never does.
  let imageUrl: string | undefined;
  if (input.imageUrl != null && input.imageUrl !== "") {
    imageUrl = assertText(input.imageUrl, "imageUrl", 1, 1000);
    if (!imageUrl.startsWith("https://")) {
      throw new HttpsError(
        "invalid-argument",
        "imageUrl must be an https URL."
      );
    }
  }

  const db = admin.firestore();

  // Optional deep link. A listing link is only as good as the listing,
  // so verify it exists and is live; a category link carries its display
  // name so the app can title the screen without a second lookup.
  const data: Record<string, string> = { type: "campaign" };
  let linkType: "none" | "listing" | "category" = "none";
  let listingId: string | undefined;
  let categoryId: string | undefined;
  let categoryName: string | undefined;
  if (input.linkType === "listing") {
    assertDocId(input.listingId, "listingId");
    const snap = await db.collection("listings").doc(input.listingId).get();
    if (!snap.exists || snap.data()?.status !== "live") {
      throw new HttpsError(
        "invalid-argument",
        "Listing not found or not live."
      );
    }
    linkType = "listing";
    listingId = input.listingId;
    data.listingId = listingId;
  } else if (input.linkType === "category") {
    assertDocId(input.categoryId, "categoryId");
    const snap = await db.collection("categories").doc(input.categoryId).get();
    if (!snap.exists) {
      throw new HttpsError("invalid-argument", "Category not found.");
    }
    linkType = "category";
    categoryId = input.categoryId;
    categoryName = (snap.data()?.name as string | undefined) ?? "Category";
    data.categoryId = categoryId;
    data.categoryName = categoryName;
  } else if (
    input.linkType != null &&
    input.linkType !== "" &&
    input.linkType !== "none"
  ) {
    throw new HttpsError(
      "invalid-argument",
      "linkType must be none, listing or category."
    );
  }
  if (imageUrl) data.imageUrl = imageUrl;

  // Reserve the history doc first so its id can ride in the tap payload.
  const campaignRef = db.collection("campaigns").doc();
  data.campaignId = campaignRef.id;

  // Fan-out: distinct saved tokens of users whose unified
  // permission covers offers, remembered against their owner
  // so dead tokens can be pruned from the right user doc
  // afterwards. Users who explicitly turned offers off are
  // skipped and counted, never sent to.
  const usersSnap = await db.collection("users").get();
  const tokenOwner = new Map<string, string>();
  let skippedNoConsent = 0;
  for (const doc of usersSnap.docs) {
    const tokens = (doc.data().fcmTokens as string[] | undefined) ?? [];
    if (!tokens.length) continue;
    if (!pushConsentFor(doc.data()).marketing) {
      skippedNoConsent++;
      continue;
    }
    for (const t of tokens) {
      if (!tokenOwner.has(t)) tokenOwner.set(t, doc.id);
    }
  }
  const tokens = [...tokenOwner.keys()];

  let sent = 0;
  let failed = 0;
  const deadByUser = new Map<string, string[]>();
  for (let i = 0; i < tokens.length; i += 500) {
    const chunk = tokens.slice(i, i + 500);
    const res = await admin.messaging().sendEachForMulticast({
      tokens: chunk,
      notification: { title, body },
      data,
      // Same high-importance channel as the transactional pushes; the
      // image renders in the tray on Android (foreground display is
      // handled in the app from data.imageUrl).
      android: {
        priority: "high",
        notification: {
          channelId: "trega_alerts",
          ...(imageUrl ? { imageUrl } : {}),
        },
      },
    });
    sent += res.successCount;
    failed += res.failureCount;
    res.responses.forEach((r, j) => {
      if (r.success) return;
      const code = (r.error as { code?: string } | undefined)?.code;
      if (
        code === "messaging/invalid-registration-token" ||
        code === "messaging/registration-token-not-registered"
      ) {
        const uid = tokenOwner.get(chunk[j])!;
        const arr = deadByUser.get(uid) ?? [];
        arr.push(chunk[j]);
        deadByUser.set(uid, arr);
      }
    });
  }
  // Prune dead tokens, best-effort (mirrors marketplace sendPush).
  for (const [uid, dead] of deadByUser) {
    await db
      .collection("users")
      .doc(uid)
      .update({
        fcmTokens: admin.firestore.FieldValue.arrayRemove(...dead),
      })
      .catch(() => undefined);
  }

  await campaignRef.set({
    title,
    body,
    imageUrl: imageUrl ?? null,
    linkType,
    listingId: listingId ?? null,
    categoryId: categoryId ?? null,
    categoryName: categoryName ?? null,
    recipients: tokens.length,
    sent,
    failed,
    skippedNoConsent,
    createdBy: createdBy ?? null,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
  });

  return { recipients: tokens.length, sent, failed, skippedNoConsent };
}

/**
 * Admin-only: ban a user. Sets users.banned, records the identity
 * (phone hash plus Aadhaar fingerprint when KYC exists) in
 * bannedIdentities so the same person cannot return on a fresh
 * account, rejects their live and pending listings, and cancels
 * their open bids both ways: bids they placed, and open bids on
 * their listings (whose buyers are told the listing was removed).
 * Accepted bids are left to the hourly expiry sweep, which cancels
 * the unpaid order and frees the listing reservation; the listing
 * itself is rejected here either way.
 */
export async function banUserHandler(
  isAdmin: boolean,
  adminUid: string,
  input: { uid?: string; reason?: string }
): Promise<{ banned: true; listingsRejected: number; bidsCancelled: number }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { uid } = input;
  assertDocId(uid, "uid");
  const reason = assertText(input.reason, "ban reason", 1, 500);

  const db = admin.firestore();
  const userRef = db.collection("users").doc(uid);
  const userSnap = await userRef.get();
  if (!userSnap.exists) throw new HttpsError("not-found", "User not found.");
  const user = userSnap.data() ?? {};

  let phone: string | undefined;
  try {
    phone = (await admin.auth().getUser(uid)).phoneNumber ?? undefined;
  } catch {
    phone = undefined;
  }
  phone = phone ?? (user.phone as string | undefined);
  const phoneHash = phone ? phoneHashFor(phone) : null;
  const kycSnap = await db.collection("kycVerifications").doc(uid).get();
  const fingerprint =
    (kycSnap.data()?.aadhaarFingerprint as string | undefined) ?? null;

  const writes: Array<(batch: admin.firestore.WriteBatch) => void> = [];
  writes.push((batch) =>
    batch.update(userRef, {
      banned: true,
      bannedAt: admin.firestore.FieldValue.serverTimestamp(),
      banReason: reason,
    })
  );
  const identityRef = phoneHash
    ? db.collection("bannedIdentities").doc(phoneHash)
    : db.collection("bannedIdentities").doc(`uid_${uid}`);
  writes.push((batch) =>
    batch.set(
      identityRef,
      {
        phoneHash,
        aadhaarFingerprint: fingerprint,
        uid,
        reason,
        bannedBy: adminUid,
        bannedAt: admin.firestore.FieldValue.serverTimestamp(),
        active: true,
      },
      { merge: true }
    )
  );
  writes.push((batch) =>
    queueNotification(batch, uid, {
      type: NotificationType.listingFlagged,
      title: "Your account is banned",
      body: `Your Trega account has been banned: ${reason} Write to contact@trega.in if you believe this is a mistake.`,
    })
  );

  let listingsRejected = 0;
  const listingsSnap = await db
    .collection("listings")
    .where("sellerId", "==", uid)
    .limit(200)
    .get();
  const rejectedTitles = new Map<string, string>();
  for (const doc of listingsSnap.docs) {
    const s = doc.data().status;
    if (s !== "live" && s !== "pending") continue;
    listingsRejected++;
    rejectedTitles.set(
      doc.id,
      (doc.data().title as string | undefined) ?? "the item"
    );
    const ref = doc.ref;
    writes.push((batch) =>
      batch.update(ref, {
        status: "rejected",
        rejectionReason: "Account banned.",
      })
    );
  }

  let bidsCancelled = 0;
  const cancelBid = (
    ref: admin.firestore.DocumentReference,
    notifyBuyerId: string | null,
    listingTitle: string
  ): void => {
    bidsCancelled++;
    writes.push((batch) => batch.update(ref, { status: "rejected" }));
    if (notifyBuyerId) {
      writes.push((batch) =>
        queueNotification(batch, notifyBuyerId, {
          type: NotificationType.bidRejected,
          title: "Listing removed",
          body: `"${listingTitle}" was removed by the Trega team, so your offer was cancelled.`,
        })
      );
    }
  };
  // Open bids placed by the banned user.
  const placedSnap = await db
    .collection("bids")
    .where("buyerId", "==", uid)
    .limit(200)
    .get();
  for (const doc of placedSnap.docs) {
    if (doc.data().status !== "open") continue;
    cancelBid(doc.ref, null, "");
  }
  // Open bids on the banned seller's listings.
  const receivedSnap = await db
    .collection("bids")
    .where("sellerId", "==", uid)
    .limit(200)
    .get();
  for (const doc of receivedSnap.docs) {
    const b = doc.data();
    if (b.status !== "open") continue;
    cancelBid(
      doc.ref,
      b.buyerId as string,
      rejectedTitles.get(b.listingId as string) ?? "the item"
    );
  }

  for (let i = 0; i < writes.length; i += 400) {
    const batch = db.batch();
    for (const w of writes.slice(i, i + 400)) w(batch);
    await batch.commit();
  }
  return { banned: true as const, listingsRejected, bidsCancelled };
}

/**
 * Admin-only: lift a ban. Clears users.banned and deactivates every
 * bannedIdentities record for the user, so the phone and Aadhaar can
 * verify again. Rejected listings stay rejected; the seller
 * republishes what they still want to sell.
 */
export async function unbanUserHandler(
  isAdmin: boolean,
  adminUid: string,
  input: { uid?: string }
): Promise<{ banned: false }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const { uid } = input;
  assertDocId(uid, "uid");

  const db = admin.firestore();
  const userRef = db.collection("users").doc(uid);
  const userSnap = await userRef.get();
  if (!userSnap.exists) throw new HttpsError("not-found", "User not found.");

  const identities = await db
    .collection("bannedIdentities")
    .where("uid", "==", uid)
    .limit(20)
    .get();
  const batch = db.batch();
  batch.update(userRef, {
    banned: false,
    unbannedAt: admin.firestore.FieldValue.serverTimestamp(),
    unbannedBy: adminUid,
  });
  for (const doc of identities.docs) {
    batch.update(doc.ref, {
      active: false,
      unbannedAt: admin.firestore.FieldValue.serverTimestamp(),
      unbannedBy: adminUid,
    });
  }
  await batch.commit();
  return { banned: false as const };
}

/**
 * Admin-only, one-time data minimization cleanup: deletes the
 * demographic fields that `verifyAadhaarOtp` stored before KYC
 * minimization (`dob`, `gender`, `careOf`, `address`,
 * `yearOfBirth` on `kycVerifications/{uid}`, and `kycDob` on
 * `users/{uid}`). New verifications no longer write them and
 * strip them on re-verify; this sweeps the docs of users who
 * verified earlier and have not verified since. Idempotent:
 * docs without the fields are untouched, so re-running is
 * harmless. `dryRun` (default true) only counts what would
 * change. Run once with dryRun false after the minimization
 * deploy, confirm the counts, then this handler can be removed.
 */
export async function cleanupLegacyKycFieldsHandler(
  isAdmin: boolean,
  input: { dryRun?: boolean }
): Promise<{ dryRun: boolean; kycDocsCleaned: number; userDocsCleaned: number }> {
  if (!isAdmin) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  const dryRun = input.dryRun !== false;
  const db = admin.firestore();
  const legacyKycFields = ["dob", "gender", "careOf", "address", "yearOfBirth"];
  let kycDocsCleaned = 0;
  let userDocsCleaned = 0;

  const kycSnap = await db.collection("kycVerifications").get();
  let batch = db.batch();
  let inBatch = 0;
  const flush = async () => {
    if (inBatch > 0 && !dryRun) await batch.commit();
    batch = db.batch();
    inBatch = 0;
  };
  for (const doc of kycSnap.docs) {
    const data = doc.data();
    const present = legacyKycFields.filter((f) => f in data);
    if (!present.length) continue;
    kycDocsCleaned++;
    if (!dryRun) {
      const deletes: Record<string, admin.firestore.FieldValue> = {};
      for (const f of present) {
        deletes[f] = admin.firestore.FieldValue.delete();
      }
      batch.update(doc.ref, deletes);
      inBatch++;
      if (inBatch >= 400) await flush();
    }
  }
  await flush();

  const usersSnap = await db.collection("users").get();
  for (const doc of usersSnap.docs) {
    if (!("kycDob" in doc.data())) continue;
    userDocsCleaned++;
    if (!dryRun) {
      batch.update(doc.ref, {
        kycDob: admin.firestore.FieldValue.delete(),
      });
      inBatch++;
      if (inBatch >= 400) await flush();
    }
  }
  await flush();

  return { dryRun, kycDocsCleaned, userDocsCleaned };
}
