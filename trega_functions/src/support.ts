import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { assertDocId, assertOptionalText, assertText } from "./validate";
import { queueNotification, NotificationType } from "./notify";
import { scanText } from "./contentFilter";

/**
 * In-app support tickets: users talk to the Trega team, never to
 * each other. This is support communication only; buyer-seller chat
 * does not exist in Trega by design.
 *
 * Data:
 * - supportTickets/{ticketId}: uid, category, subject, status
 *   (open | answered | closed), orderId?, listingId?, createdAt,
 *   updatedAt, lastMessageAt, unreadForUser, unreadForAdmin,
 *   closedAt?, closedBy?
 * - supportTickets/{ticketId}/messages/{msgId}: from (the uid, or
 *   "admin"), fromUid, text, photoUrl?, createdAt.
 *
 * Photo flow: the ticket is created first (the callable returns
 * the id), the client uploads the photo to
 * supportMedia/{ticketId}/ in Storage, then replySupportTicket
 * attaches the download URL. A photoUrl is accepted only when its
 * path sits under that ticket's supportMedia prefix.
 *
 * Status flow: a user message sets open (waiting on the team); an
 * admin reply sets answered and notifies the user (support_reply);
 * either side can close. Closed tickets refuse new replies; the
 * user opens a fresh ticket instead.
 */

const TICKET_CATEGORIES = [
  "order",
  "payment",
  "listing",
  "kyc",
  "account",
  "other",
] as const;

type TicketCategory = (typeof TICKET_CATEGORIES)[number];

function assertCategory(v: unknown): TicketCategory {
  if (
    typeof v !== "string" ||
    !(TICKET_CATEGORIES as readonly string[]).includes(v)
  ) {
    throw new HttpsError("invalid-argument", "Choose a valid category.");
  }
  return v as TicketCategory;
}

/** A photo URL is accepted only when it points under this ticket's
 * supportMedia prefix. Firebase download URLs percent-encode the
 * object path, so the check runs on the decoded URL and accepts
 * both the encoded and plain forms. */
function assertTicketPhotoUrl(v: unknown, ticketId: string): string | null {
  const url = assertOptionalText(v, "photo URL", 1000);
  if (url === null) return null;
  let decoded = url;
  try {
    decoded = decodeURIComponent(url);
  } catch {
    // Keep the raw value; the prefix check below still applies.
  }
  const prefix = `supportMedia/${ticketId}/`;
  if (!url.startsWith("https://") || !decoded.includes(prefix)) {
    throw new HttpsError(
      "invalid-argument",
      "The photo must be uploaded to this ticket first."
    );
  }
  return url;
}

/** Creates a ticket with its first message. Returns the ticket id
 * so the client can upload a photo under supportMedia/{ticketId}/
 * and attach it with a reply. */
export async function createSupportTicketHandler(
  uid: string,
  input: {
    category?: string;
    subject?: string;
    text?: string;
    orderId?: string;
    listingId?: string;
  }
): Promise<{ ticketId: string }> {
  const category = assertCategory(input.category);
  const subject = assertText(input.subject, "subject", 1, 120);
  const text = assertText(input.text, "message", 1, 2000);
  const orderId =
    input.orderId === undefined || input.orderId === null
      ? null
      : input.orderId;
  const listingId =
    input.listingId === undefined || input.listingId === null
      ? null
      : input.listingId;
  if (orderId !== null) assertDocId(orderId, "orderId");
  if (listingId !== null) assertDocId(listingId, "listingId");

  const db = admin.firestore();
  // A linked order must be the caller's own (buyer or seller); a
  // linked listing must exist (reporting someone else's listing is
  // a valid support case).
  if (orderId !== null) {
    const orderSnap = await db.collection("orders").doc(orderId).get();
    const order = orderSnap.data();
    if (!orderSnap.exists || !order) {
      throw new HttpsError("not-found", "Order not found.");
    }
    if (order.buyerId !== uid && order.sellerId !== uid) {
      throw new HttpsError("permission-denied", "This order is not yours.");
    }
  }
  if (listingId !== null) {
    const listingSnap = await db.collection("listings").doc(listingId).get();
    if (!listingSnap.exists) {
      throw new HttpsError("not-found", "Listing not found.");
    }
  }

  // Content filter (Guideline 1.2): support text is scanned only
  // to flag the ticket for admin attention. Support access is
  // never refused, a user describing a scam may quote the exact
  // words that tripped the filter.
  const subjectScan = scanText(subject);
  const textScan = scanText(text);
  const flagCategories = [
    ...new Set([...subjectScan.categories, ...textScan.categories]),
  ];

  const ticketRef = db.collection("supportTickets").doc();
  const batch = db.batch();
  batch.set(ticketRef, {
    uid,
    category,
    subject,
    status: "open",
    contentFlagged: flagCategories.length > 0,
    ...(flagCategories.length > 0
      ? { contentFlagCategories: flagCategories }
      : {}),
    ...(orderId !== null ? { orderId } : {}),
    ...(listingId !== null ? { listingId } : {}),
    unreadForUser: false,
    unreadForAdmin: true,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    lastMessageAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  batch.set(ticketRef.collection("messages").doc(), {
    from: uid,
    fromUid: uid,
    text,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  await batch.commit();
  return { ticketId: ticketRef.id };
}

/** Adds a message to a ticket. The ticket owner and admins may
 * reply. An admin reply marks the ticket answered and notifies the
 * user; a user reply marks it open again. */
export async function replySupportTicketHandler(
  uid: string,
  isAdmin: boolean,
  input: { ticketId?: string; text?: string; photoUrl?: string }
): Promise<{ replied: true }> {
  const { ticketId } = input;
  assertDocId(ticketId, "ticketId");
  const photoUrl = assertTicketPhotoUrl(input.photoUrl, ticketId);
  // Text is required unless a photo carries the message.
  const text =
    photoUrl !== null
      ? (assertOptionalText(input.text, "message", 2000) ?? "")
      : assertText(input.text, "message", 1, 2000);

  const db = admin.firestore();
  const ticketRef = db.collection("supportTickets").doc(ticketId);
  const ticketSnap = await ticketRef.get();
  const ticket = ticketSnap.data();
  if (!ticketSnap.exists || !ticket) {
    throw new HttpsError("not-found", "Ticket not found.");
  }
  const ownerUid = ticket.uid as string;
  if (!isAdmin && ownerUid !== uid) {
    throw new HttpsError("permission-denied", "This ticket is not yours.");
  }
  if (ticket.status === "closed") {
    throw new HttpsError(
      "failed-precondition",
      "This ticket is closed. Open a new ticket if you still need help."
    );
  }

  const batch = db.batch();
  batch.set(ticketRef.collection("messages").doc(), {
    from: isAdmin ? "admin" : uid,
    fromUid: uid,
    text,
    ...(photoUrl !== null ? { photoUrl } : {}),
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  // Same flag-only scan as ticket creation, sticky once set: a
  // later clean reply never clears the flag, so the admin queue
  // keeps the context that the thread contained flagged text.
  const replyScan = isAdmin ? null : scanText(text);
  const replyFlagged = (replyScan?.categories.length ?? 0) > 0;
  batch.update(ticketRef, {
    status: isAdmin ? "answered" : "open",
    unreadForUser: isAdmin,
    unreadForAdmin: !isAdmin,
    ...(replyFlagged
      ? {
          contentFlagged: true,
          contentFlagCategories: [
            ...new Set([
              ...((ticket.contentFlagCategories as string[] | undefined) ??
                []),
              ...(replyScan?.categories ?? []),
            ]),
          ],
        }
      : {}),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    lastMessageAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  if (isAdmin && ownerUid !== uid) {
    queueNotification(batch, ownerUid, {
      type: NotificationType.supportReply,
      data: { ticketId },
      title: "Support replied",
      body: `The Trega team replied to your ticket "${(ticket.subject as string | undefined) ?? "Support"}". Open the app to read it.`,
    });
  }
  await batch.commit();
  return { replied: true as const };
}

/** Closes a ticket. The owner or an admin may close; an admin
 * close notifies the owner. Closing an already closed ticket is a
 * no-op success so double taps never error. */
export async function closeSupportTicketHandler(
  uid: string,
  isAdmin: boolean,
  input: { ticketId?: string }
): Promise<{ closed: true }> {
  const { ticketId } = input;
  assertDocId(ticketId, "ticketId");

  const db = admin.firestore();
  const ticketRef = db.collection("supportTickets").doc(ticketId);
  const ticketSnap = await ticketRef.get();
  const ticket = ticketSnap.data();
  if (!ticketSnap.exists || !ticket) {
    throw new HttpsError("not-found", "Ticket not found.");
  }
  const ownerUid = ticket.uid as string;
  if (!isAdmin && ownerUid !== uid) {
    throw new HttpsError("permission-denied", "This ticket is not yours.");
  }
  if (ticket.status === "closed") return { closed: true as const };

  const batch = db.batch();
  batch.update(ticketRef, {
    status: "closed",
    unreadForUser: false,
    unreadForAdmin: false,
    closedAt: admin.firestore.FieldValue.serverTimestamp(),
    closedBy: isAdmin ? "admin" : "user",
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  if (isAdmin && ownerUid !== uid) {
    queueNotification(batch, ownerUid, {
      type: NotificationType.supportReply,
      data: { ticketId },
      title: "Support ticket closed",
      body: `Your ticket "${(ticket.subject as string | undefined) ?? "Support"}" was closed by the Trega team. Open a new ticket if you still need help.`,
    });
  }
  await batch.commit();
  return { closed: true as const };
}

/** Marks a ticket read for the caller: the owner clears
 * unreadForUser, an admin clears unreadForAdmin. Opening the
 * thread is what makes the unread dot honest; replies and closes
 * also clear their side's flag. Idempotent. */
export async function markSupportTicketReadHandler(
  uid: string,
  isAdmin: boolean,
  input: { ticketId?: string }
): Promise<{ read: true }> {
  const { ticketId } = input;
  assertDocId(ticketId, "ticketId");

  const db = admin.firestore();
  const ticketRef = db.collection("supportTickets").doc(ticketId);
  const ticketSnap = await ticketRef.get();
  const ticket = ticketSnap.data();
  if (!ticketSnap.exists || !ticket) {
    throw new HttpsError("not-found", "Ticket not found.");
  }
  const ownerUid = ticket.uid as string;
  if (!isAdmin && ownerUid !== uid) {
    throw new HttpsError("permission-denied", "This ticket is not yours.");
  }
  const field = isAdmin ? "unreadForAdmin" : "unreadForUser";
  if (ticket[field] === true) {
    await ticketRef.update({
      [field]: false,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  }
  return { read: true as const };
}
