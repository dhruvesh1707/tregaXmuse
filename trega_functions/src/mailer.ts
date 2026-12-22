import * as admin from "firebase-admin";
import * as logger from "firebase-functions/logger";
import { ZEPTOMAIL_TOKEN } from "./config";

/**
 * Transactional email, outbox pattern.
 *
 * Callers never send mail inline. They prepare a mail (email lookup
 * and snapshot) before building their batch or transaction, then
 * queue the prepared doc into that same batch or transaction, so
 * the mail exists if and only if the state change commits. The
 * onMailOutboxCreate trigger then claims and sends it via
 * ZeptoMail. This mirrors the inbox notification design in
 * notify.ts: write async, deliver async, claim so redelivery
 * never double-sends.
 *
 * Idempotency, three layers:
 * 1. The outbox doc id is a deterministic key, one per order,
 *    event and side, for example "order_confirmed:{orderId}:buyer".
 * 2. prepareMail checks for an existing outbox doc or sent marker
 *    and returns null, so a repeat queue (webhook replay,
 *    verifyPayment racing the webhook, a repeated Shiprocket
 *    scan) normally writes nothing.
 * 3. A batch set overwrites, so two racing queues could still
 *    both pass the check and the second could overwrite a sent
 *    doc back to queued. The sender therefore claims through a
 *    separate mailSent/{key} marker created with tx.create in
 *    the claim transaction. If the marker already exists, the
 *    doc is marked duplicate and nothing is sent. The marker is
 *    removed only when a send definitively fails, so a failed
 *    mail can be retried after the cause is fixed.
 *
 * Missing email: prepareMail logs mail_skipped_no_email and
 * returns null. Push and the in-app inbox remain the record.
 * Transactional order mail always sends when an email exists:
 * no unsubscribe link, no marketing consent check.
 */

export type MailTemplate =
  | "offer_accepted"
  | "offer_expiry_reminder"
  | "order_confirmed_buyer"
  | "order_confirmed_seller"
  | "pack_order"
  | "pickup_scheduled_buyer"
  | "pickup_scheduled_seller"
  | "picked_up_buyer"
  | "picked_up_seller"
  | "in_transit_buyer"
  | "out_for_delivery_buyer"
  | "delivered_buyer"
  | "delivered_seller"
  | "payout_scheduled"
  | "payout_sent";

export type MailVariables = Record<string, string | number | undefined>;

export interface MailInput {
  /** Deterministic idempotency key, also the outbox doc id. */
  key: string;
  toUid: string;
  template: MailTemplate;
  orderId: string;
  variables: MailVariables;
}

export interface PreparedMail {
  key: string;
  ref: admin.firestore.DocumentReference;
  data: Record<string, unknown>;
}

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/;
const FOOTER =
  "Trega is a second hand marketplace. Every seller KYC verified. " +
  "Questions about this order? Write to support@trega.in or open " +
  "support inside the Trega app.";
const DEFAULT_ORDER_LINK = "https://trega.in";

/**
 * Looks up the recipient email, snapshots it with the variables,
 * and returns a doc ready to queue, or null when the mail must
 * not be queued (duplicate key, or no usable email on the user
 * doc). Async because of the reads, so call it BEFORE building
 * the batch or transaction that will carry the mail. Inside a
 * transaction, prepare before runTransaction and queue the
 * prepared doc with queuePreparedMail inside it.
 */
export async function prepareMail(
  db: admin.firestore.Firestore,
  input: MailInput
): Promise<PreparedMail | null> {
  if (!input.key || !input.toUid) return null;
  const ref = db.collection("mailOutbox").doc(input.key);
  const markerRef = db.collection("mailSent").doc(input.key);
  const [existing, marker, userSnap] = await Promise.all([
    ref.get(),
    markerRef.get(),
    db.collection("users").doc(input.toUid).get(),
  ]);
  if (existing.exists || marker.exists) {
    logger.info("mail_skipped_duplicate", {
      key: input.key,
      template: input.template,
      orderId: input.orderId,
    });
    return null;
  }
  const user = userSnap.data();
  const rawEmail = typeof user?.email === "string" ? user.email.trim() : "";
  const toEmail = rawEmail.toLowerCase();
  if (!EMAIL_RE.test(toEmail)) {
    logger.info("mail_skipped_no_email", {
      uid: input.toUid,
      template: input.template,
      orderId: input.orderId,
    });
    return null;
  }
  const toName =
    typeof user?.name === "string" && user.name.trim()
      ? user.name.trim()
      : "";
  const variables: MailVariables = { ...input.variables };
  if (!variables.recipientName && toName) variables.recipientName = toName;
  // Drop undefined values, Firestore rejects them.
  for (const k of Object.keys(variables)) {
    if (variables[k] === undefined) delete variables[k];
  }
  return {
    key: input.key,
    ref,
    data: {
      toUid: input.toUid,
      toEmail,
      toName,
      template: input.template,
      orderId: input.orderId,
      variables,
      status: "queued",
      attempts: 0,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    },
  };
}

/** Queues a prepared mail on a batch or inside a transaction. */
export function queuePreparedMail(
  writer: admin.firestore.WriteBatch | admin.firestore.Transaction,
  prepared: PreparedMail
): void {
  if ("get" in writer) {
    writer.set(prepared.ref, prepared.data);
  } else {
    writer.set(prepared.ref, prepared.data);
  }
}

/**
 * Convenience for batch contexts: prepare and queue in one call.
 * Returns true when a mail was queued. Never throws, a mail
 * problem must never break the order flow around it.
 */
export async function queueMail(
  db: admin.firestore.Firestore,
  batch: admin.firestore.WriteBatch,
  input: MailInput
): Promise<boolean> {
  try {
    const prepared = await prepareMail(db, input);
    if (!prepared) return false;
    queuePreparedMail(batch, prepared);
    return true;
  } catch (e) {
    logger.warn("mail_queue_failed", {
      key: input.key,
      template: input.template,
      orderId: input.orderId,
      error: e instanceof Error ? e.message : String(e),
    });
    return false;
  }
}

/**
 * prepareMail that never throws, for transaction contexts where
 * the prepare step runs before runTransaction. Returns null on
 * any failure, the caller queues nothing and carries on.
 */
export async function prepareMailSafe(
  db: admin.firestore.Firestore,
  input: MailInput
): Promise<PreparedMail | null> {
  try {
    return await prepareMail(db, input);
  } catch (e) {
    logger.warn("mail_queue_failed", {
      key: input.key,
      template: input.template,
      orderId: input.orderId,
      error: e instanceof Error ? e.message : String(e),
    });
    return null;
  }
}

// ------------------------------------------------------------ rendering ---

function esc(value: string): string {
  return value
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function str(v: string | number | undefined): string {
  return v === undefined || v === null ? "" : String(v).trim();
}

/** "Rs 4,500" with Indian digit grouping, or the fallback. */
function rs(v: string | number | undefined, fallback = ""): string {
  const n = typeof v === "number" ? v : Number(str(v));
  if (!Number.isFinite(n) || n <= 0) return fallback;
  return `Rs ${Math.round(n).toLocaleString("en-IN")}`;
}

/** IST date and time, for example "23 Dec 2026, 9:41 PM IST". */
function istDateTime(v: string | number | undefined): string {
  const ms =
    typeof v === "number" ? v : Date.parse(str(v));
  if (!Number.isFinite(ms) || ms <= 0) return str(v);
  const formatted = new Intl.DateTimeFormat("en-IN", {
    timeZone: "Asia/Kolkata",
    day: "numeric",
    month: "short",
    year: "numeric",
    hour: "numeric",
    minute: "2-digit",
    hour12: true,
  }).format(new Date(ms));
  return `${formatted.replace(/\b(am|pm)\b/i, (m) => m.toUpperCase())} IST`;
}

interface RenderedMail {
  subject: string;
  html: string;
  text: string;
}

interface TemplateBody {
  subject: string;
  greetingName: string;
  paragraphs: string[];
  buttonLabel?: string;
}

function templateBody(
  template: MailTemplate,
  v: MailVariables
): TemplateBody | null {
  const buyer = str(v.buyerName) || str(v.recipientName) || "there";
  const seller = str(v.sellerName) || str(v.recipientName) || "there";
  const title = str(v.itemTitle) || "your item";
  const orderId = str(v.orderId);
  const amount = rs(v.amount);
  const sellerPayout = rs(v.sellerPayout, amount);
  const courier = str(v.courierName);
  const awb = str(v.awbCode);
  const trackingLines = [
    courier ? `Courier: ${courier}.` : "",
    awb ? `Tracking number: ${awb}.` : "",
  ]
    .filter(Boolean)
    .join(" ");

  switch (template) {
    case "offer_accepted": {
      const city = str(v.sellerCity);
      return {
        subject: "Your offer was accepted. Pay now to confirm your order",
        greetingName: buyer,
        paragraphs: [
          `Good news. The seller accepted your offer${amount ? ` of ${amount}` : ""} for "${title}"${city ? ` from ${city}` : ""}.`,
          `Pay within 24 hours to confirm your order. Your payment window ends ${istDateTime(v.paymentDeadline)}. If payment is not completed by then, the acceptance expires, the order is cancelled, and the item goes back on the market for other offers.`,
          "What happens after you pay: the seller packs the item, a courier partner picks it up from the seller, and you get tracking updates by email and in the app until delivery.",
          "Every seller KYC verified. Questions? Write to support@trega.in.",
        ],
        buttonLabel: "Pay now",
      };
    }
    case "offer_expiry_reminder":
      return {
        subject: `Your accepted offer expires soon. Pay now to keep "${title}"`,
        greetingName: buyer,
        paragraphs: [
          `Your${amount ? ` ${amount}` : ""} offer on "${title}" was accepted and the payment window ends ${istDateTime(v.paymentDeadline)}. Pay now to confirm your order. If the window ends without payment, the acceptance expires and the item goes back on the market.`,
          "Every seller KYC verified. Questions? Write to support@trega.in.",
        ],
        buttonLabel: "Pay now",
      };
    case "order_confirmed_buyer": {
      const summary = [
        `Item: ${title}`,
        orderId ? `Order ID: ${orderId}` : "",
        amount ? `Item price: ${amount}` : "",
        rs(v.buyerTotal) ? `Total paid: ${rs(v.buyerTotal)}` : "",
        str(v.cfOrderRef) ? `Payment reference: ${str(v.cfOrderRef)}` : "",
        str(v.sellerCity) ? `Seller city: ${str(v.sellerCity)}` : "",
      ]
        .filter(Boolean)
        .join("\n");
      return {
        subject: "Order confirmed. Here is what happens next",
        greetingName: buyer,
        paragraphs: [
          `Your order is confirmed. Payment${rs(v.buyerTotal, amount) ? ` of ${rs(v.buyerTotal, amount)}` : ""} received for "${title}".`,
          `Order summary\n${summary}`,
          "What happens next:\n1. The seller packs your item and adds parcel details.\n2. A courier partner picks it up from the seller. You get the tracking number by email.\n3. Track the parcel in the Trega app until it reaches you.\n4. When it arrives, open the order and confirm delivery. You have 72 hours after delivery to report a problem from the tracking screen.",
          "Every seller KYC verified. Questions? Write to support@trega.in.",
        ],
        buttonLabel: "View your order",
      };
    }
    case "order_confirmed_seller":
      return {
        subject: "Order confirmed. Buyer payment received",
        greetingName: seller,
        paragraphs: [
          `Your item "${title}" is sold. Buyer payment received for the accepted offer${amount ? ` of ${amount}` : ""}.${str(v.buyerCity) ? ` Buyer city: ${str(v.buyerCity)}.` : ""}`,
          orderId ? `Order ID: ${orderId}` : "",
          "Next step: pack the item and add the packed parcel weight and box size in the app, so the courier pickup can be booked. The pack checklist mail that follows this one has the full steps.",
          `Your payout${sellerPayout ? ` of ${sellerPayout}` : ""} is released after delivery and the 72 hour buyer report window, to the UPI ID saved on your profile.`,
          "Questions? Write to support@trega.in.",
        ].filter(Boolean),
        buttonLabel: "View your order",
      };
    case "pack_order":
      return {
        subject: "Buyer paid. Please pack your item",
        greetingName: seller,
        paragraphs: [
          `Buyer paid${amount ? ` ${amount}` : ""} for "${title}". Please pack it now.`,
          "Pack checklist:\n- Clean the item. Charge it if it has a battery.\n- For phones and electronics: factory reset, sign out of all accounts, remove SIM and memory card.\n- Use a sturdy box with padding on all sides. The item should not move inside the box.\n- Seal the box well. Keep accessories that were part of the listing inside.",
          "Then add the packed weight and box size in the app.",
          "Standard orders: if parcel details are not added within 12 hours, the order ships with standard parcel sizes, and reminders arrive every 2 hours until then. Express orders: the Trega team books the quick courier pickup once your parcel details are in.",
          `Payout:${sellerPayout ? ` ${sellerPayout}` : ""} after delivery and the 72 hour buyer report window, to the UPI ID saved on your profile. Check that UPI ID in Profile settings if you have changed it.`,
          "Questions? Write to support@trega.in.",
        ],
        buttonLabel: "Add parcel details",
      };
    case "pickup_scheduled_buyer":
      return {
        subject: "Pickup scheduled for your order",
        greetingName: buyer,
        paragraphs: [
          `Pickup is scheduled for "${title}". A courier partner will collect it from the seller${str(v.sellerCity) ? ` in ${str(v.sellerCity)}` : ""}.`,
          trackingLines,
        ].filter(Boolean),
        buttonLabel: "Track your order",
      };
    case "pickup_scheduled_seller":
      return {
        subject: "Courier pickup scheduled. Keep your parcel ready",
        greetingName: seller,
        paragraphs: [
          `Courier pickup is scheduled for "${title}".${str(v.pickupDate) ? ` Pickup date: ${str(v.pickupDate)}.` : ""}`,
          trackingLines,
          "Keep the parcel packed and ready, and keep your phone reachable for the courier call.",
        ].filter(Boolean),
        buttonLabel: "View your order",
      };
    case "picked_up_buyer":
      return {
        subject: "Your order was picked up",
        greetingName: buyer,
        paragraphs: [
          `The courier partner picked up "${title}" from the seller. It is on its way to you.`,
          trackingLines,
        ].filter(Boolean),
        buttonLabel: "Track your order",
      };
    case "picked_up_seller":
      return {
        subject: "Parcel picked up",
        greetingName: seller,
        paragraphs: [
          `The courier partner picked up your parcel for "${title}". We will update you as it moves.`,
          awb ? `Tracking number: ${awb}.` : "",
        ].filter(Boolean),
        buttonLabel: "View your order",
      };
    case "in_transit_buyer":
      return {
        subject: "Your order is in transit",
        greetingName: buyer,
        paragraphs: [
          `"${title}" is in transit to your city.`,
          trackingLines,
          str(v.etd) ? `Estimated delivery: ${str(v.etd)}.` : "",
        ].filter(Boolean),
        buttonLabel: "Track your order",
      };
    case "out_for_delivery_buyer":
      return {
        subject: "Out for delivery today",
        greetingName: buyer,
        paragraphs: [
          `"${title}" is out for delivery. Please keep your phone reachable so the courier partner can reach you.`,
          trackingLines,
        ].filter(Boolean),
        buttonLabel: "Track your order",
      };
    case "delivered_buyer":
      return {
        subject: "Delivered. Please confirm you received it",
        greetingName: buyer,
        paragraphs: [
          `The courier partner marked "${title}" delivered. Open the order and confirm you received it. If you do not confirm within 48 hours, delivery confirms automatically. You have 72 hours after delivery to report a problem from the tracking screen if the item is damaged or not as described.`,
        ],
        buttonLabel: "Confirm delivery",
      };
    case "delivered_seller":
      return {
        subject: "Order delivered to the buyer",
        greetingName: seller,
        paragraphs: [
          `The courier partner marked "${title}" delivered. We are waiting for the buyer to confirm receipt. Your payout${sellerPayout ? ` of ${sellerPayout}` : ""} is released after the 72 hour buyer report window, to the UPI ID saved on your profile.`,
        ],
        buttonLabel: "View your order",
      };
    case "payout_scheduled":
      return {
        subject: "Payout scheduled for your sale",
        greetingName: seller,
        paragraphs: [
          `The buyer report window for "${title}" has passed with no open report. Your payout${sellerPayout ? ` of ${sellerPayout}` : ""} is scheduled to the UPI ID saved on your profile. You get one more mail when the transfer is sent, with the payment reference.`,
        ],
        buttonLabel: "View your order",
      };
    case "payout_sent":
      return {
        subject: sellerPayout
          ? `Payout sent. ${sellerPayout} on its way to your UPI`
          : "Payout sent to your UPI",
        greetingName: seller,
        paragraphs: [
          `Payout sent for "${title}".`,
          [
            sellerPayout ? `Amount: ${sellerPayout}.` : "",
            str(v.settlementReference)
              ? `UPI payment reference: ${str(v.settlementReference)}.`
              : "",
            orderId ? `Order ID: ${orderId}.` : "",
          ]
            .filter(Boolean)
            .join("\n"),
          "Questions? Write to support@trega.in.",
        ].filter(Boolean),
        buttonLabel: "View your order",
      };
    default:
      return null;
  }
}

export function renderMail(
  template: MailTemplate,
  variables: MailVariables
): RenderedMail | null {
  const body = templateBody(template, variables);
  if (!body) return null;
  const rawLink = str(variables.orderLink);
  const orderLink = rawLink.startsWith("https://")
    ? rawLink
    : DEFAULT_ORDER_LINK;
  const photoUrl = str(variables.itemPhotoUrl);
  const showPhoto = photoUrl.startsWith("https://");

  const textParts = [`Hi ${body.greetingName},`, ...body.paragraphs];
  if (body.buttonLabel) {
    textParts.push(`${body.buttonLabel}: ${orderLink}`);
  }
  textParts.push(FOOTER);
  const text = textParts.join("\n\n");

  const htmlParts: string[] = [
    `<p>Hi ${esc(body.greetingName)},</p>`,
  ];
  if (showPhoto) {
    htmlParts.push(
      `<p><img src="${esc(photoUrl)}" alt="${esc(str(variables.itemTitle))}" ` +
        `style="max-width:100%;border-radius:12px;" /></p>`
    );
  }
  for (const p of body.paragraphs) {
    htmlParts.push(`<p>${esc(p).replace(/\n/g, "<br />")}</p>`);
  }
  if (body.buttonLabel) {
    htmlParts.push(
      `<p><a href="${esc(orderLink)}" ` +
        `style="display:inline-block;padding:12px 24px;background:#3b2314;` +
        `color:#fff8ec;text-decoration:none;border-radius:999px;` +
        `font-weight:600;">${esc(body.buttonLabel)}</a></p>`
    );
  }
  htmlParts.push(
    `<p style="color:#6b5d4f;font-size:13px;">${esc(FOOTER)}</p>`
  );
  const html =
    `<div style="font-family:Arial,Helvetica,sans-serif;color:#2a1a0e;` +
    `font-size:16px;line-height:1.5;max-width:560px;margin:0 auto;` +
    `padding:24px;">${htmlParts.join("")}</div>`;

  return { subject: body.subject, html, text };
}

// --------------------------------------------------------------- sender ---

interface ZeptoResponse {
  ok: boolean;
  status: number;
  providerMessageId?: string;
  errorText?: string;
}

async function postToZeptoMail(
  token: string,
  payload: Record<string, unknown>
): Promise<ZeptoResponse> {
  const res = await fetch("https://cpaas.zoho.in/v1.1/email", {
    method: "POST",
    headers: {
      Authorization: `Zoho-enczapikey ${token.trim().replace(/^Zoho-enczapikey\s+/i, "")}`,
      "Content-Type": "application/json",
      Accept: "application/json",
    },
    body: JSON.stringify(payload),
    signal: AbortSignal.timeout(10000),
  });
  const raw = await res.text().catch(() => "");
  let providerMessageId: string | undefined;
  try {
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    const data = parsed.data as Array<Record<string, unknown>> | undefined;
    const first = Array.isArray(data) ? data[0] : undefined;
    const id =
      first?.message_id ?? parsed.message_id ?? first?.messageId;
    if (typeof id === "string" && id) providerMessageId = id;
    else if (typeof id === "number") providerMessageId = String(id);
  } catch {
    // Non-JSON body, the status code is what matters.
  }
  return {
    ok: res.ok,
    status: res.status,
    providerMessageId,
    errorText: res.ok ? undefined : raw.slice(0, 500),
  };
}

/**
 * Sends one queued mail. Claimed in a transaction through the
 * mailSent marker, so trigger redelivery and duplicate queues
 * never send twice. Never throws: every failure lands on the
 * outbox doc as status failed with lastError, for admin retry,
 * and the order flow that queued the mail is never affected.
 */
export async function onMailOutboxCreateHandler(
  mailId: string
): Promise<void> {
  const db = admin.firestore();
  const ref = db.collection("mailOutbox").doc(mailId);
  const markerRef = db.collection("mailSent").doc(mailId);
  try {
    const claimed = await db.runTransaction(async (tx) => {
      const [snap, marker] = await Promise.all([
        tx.get(ref),
        tx.get(markerRef),
      ]);
      if (!snap.exists) return null;
      const data = snap.data() as Record<string, unknown>;
      if (marker.exists) {
        // Already claimed or sent under this key. A doc back at
        // queued is a duplicate queue that overwrote the
        // original, mark it and send nothing. A doc at sending
        // or sent is the original itself on trigger redelivery,
        // leave it untouched.
        if (data.status === "queued") {
          tx.update(ref, {
            status: "duplicate",
            duplicateAt: admin.firestore.FieldValue.serverTimestamp(),
          });
        }
        return null;
      }
      if (data.status !== "queued") return null;
      tx.create(markerRef, {
        key: mailId,
        template: data.template ?? "",
        orderId: data.orderId ?? "",
        toUid: data.toUid ?? "",
        claimedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      tx.update(ref, {
        status: "sending",
        attempts: admin.firestore.FieldValue.increment(1),
      });
      return data;
    });
    if (!claimed) return;

    const fail = async (lastError: string): Promise<void> => {
      // Release the claim marker so the mail can be retried once
      // the cause is fixed. A sent mail keeps its marker forever.
      const batch = db.batch();
      batch.update(ref, {
        status: "failed",
        lastError,
        failedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      batch.delete(markerRef);
      await batch.commit();
      logger.error("mail_send_failed", { mailId, lastError });
    };

    let token = "";
    try {
      token = ZEPTOMAIL_TOKEN.value().trim();
    } catch {
      token = "";
    }
    if (!token) {
      await fail("missing_token");
      return;
    }

    const template = claimed.template as MailTemplate;
    const variables = (claimed.variables ?? {}) as MailVariables;
    const rendered = renderMail(template, variables);
    if (!rendered) {
      await fail(`unknown_template:${String(template)}`);
      return;
    }
    const toEmail = typeof claimed.toEmail === "string" ? claimed.toEmail : "";
    if (!EMAIL_RE.test(toEmail)) {
      await fail("invalid_to_email");
      return;
    }
    const toName = typeof claimed.toName === "string" ? claimed.toName : "";

    const payload: Record<string, unknown> = {
      from: { address: "orders@trega.in", name: "Trega" },
      to: [
        {
          email_address: {
            address: toEmail,
            ...(toName ? { name: toName } : {}),
          },
        },
      ],
      reply_to: [{ address: "support@trega.in", name: "Trega Support" }],
      subject: rendered.subject,
      htmlbody: rendered.html,
      textbody: rendered.text,
    };

    // One retry on network error or 5xx, then mark failed.
    let result: ZeptoResponse | null = null;
    let lastError = "";
    for (let attempt = 0; attempt < 2; attempt++) {
      try {
        result = await postToZeptoMail(token, payload);
        if (result.ok) break;
        lastError = `zeptomail_${result.status}:${result.errorText ?? ""}`;
        if (result.status < 500) break;
      } catch (e) {
        result = null;
        lastError = `network:${e instanceof Error ? e.message : String(e)}`;
      }
    }
    if (!result || !result.ok) {
      await fail(lastError || "zeptomail_unknown_error");
      return;
    }

    await ref.update({
      status: "sent",
      sentAt: admin.firestore.FieldValue.serverTimestamp(),
      ...(result.providerMessageId
        ? { providerMessageId: result.providerMessageId }
        : {}),
      lastError: admin.firestore.FieldValue.delete(),
    });
    logger.info("mail_sent", {
      mailId,
      template,
      orderId: claimed.orderId,
      providerMessageId: result.providerMessageId ?? null,
    });
  } catch (e) {
    // Never throw back into the trigger. Best effort: record the
    // failure on the doc if it is still in a claimable state.
    logger.error("mail_sender_error", {
      mailId,
      error: e instanceof Error ? e.message : String(e),
    });
    try {
      const snap = await ref.get();
      const status = snap.data()?.status;
      if (snap.exists && (status === "queued" || status === "sending")) {
        const batch = db.batch();
        batch.update(ref, {
          status: "failed",
          lastError: `sender_error:${e instanceof Error ? e.message : String(e)}`,
          failedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
        batch.delete(markerRef);
        await batch.commit();
      }
    } catch {
      // Nothing more can be done here, the log above is the record.
    }
  }
}
