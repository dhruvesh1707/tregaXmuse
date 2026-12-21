/** Shared domain types for the Trega admin panel.
 *  These mirror the Firestore documents described in
 *  ~/workspace/trega/trega_functions/FIRESTORE_MODEL.md (snake_case fields,
 *  lowercase status enums). The admin panel reads them via Firestore
 *  listeners and performs privileged writes through Cloud Functions
 *  callables, never through the old REST API (removed). */

export type ListingStatus = 'draft' | 'pending' | 'live' | 'sold' | 'rejected';
export type ConditionGrade = 'brand_new' | 'like_new' | 'good' | 'fair';
export type KycStatus = 'unverified' | 'pending' | 'verified' | 'rejected';
export type OrderStatus =
  | 'placed'
  | 'pickup_scheduled'
  | 'picked_up'
  | 'in_transit'
  | 'out_for_delivery'
  | 'delivered'
  | 'cancelled'
  | 'returned';
export type PaymentStatus = 'PENDING' | 'SUCCESS' | 'FAILED' | 'USER_DROPPED' | 'CANCELLED';
export type BidStatus = 'open' | 'accepted' | 'rejected' | 'expired' | 'countered';

/** Photo/video item for the gallery (built from photos + videoUrl). */
export interface MediaItem {
  url: string;
  type: 'image' | 'video';
  /** Poster frame for videos (listings.videoPosterUrl). */
  poster?: string;
}

/** Server-written review flags on listings.reviewFlags. Any routing flag
 * (all except location_unverified) sends a new listing to pending. */
export type ReviewFlag =
  | 'duplicate_photo'
  | 'duplicate_serial'
  | 'new_seller_high_value'
  | 'price_below_market'
  | 'missing_video'
  | 'content_filter'
  | 'location_unverified';

/** Per-flag evidence in listings.reviewFlagDetails, e.g.
 * {duplicate_photo: {matchedListingId, distance},
 *  price_below_market: {median, sampleSize},
 *  content_filter: {categories, fields, matchCount}}. The content
 * filter detail carries categories and counts only, never the
 * matched text; read the listing itself for the wording. */
export interface ReviewFlagDetail {
  matchedListingId?: string;
  distance?: number;
  median?: number;
  sampleSize?: number;
  categories?: string[];
  fields?: Record<string, string[]>;
  matchCount?: number;
}

/** Minimal user summary, users/{uid} in Firestore. The rating and sales
 * aggregates are server-written (submitRating / order completion). */
export interface UserLite {
  id: string;
  name: string;
  phone?: string;
  avatarUrl?: string;
  role: 'buyer' | 'seller' | 'admin';
  kycStatus: KycStatus;
  verifiedSeller: boolean;
  /** Average star rating, 0 when the user has no ratings yet. */
  ratingAvg?: number;
  ratingCount?: number;
  completedSales?: number;
  completedPurchases?: number;
  /** Server-written block counters (Guideline 1.2): how many
   * users this account blocked, and how many blocked it. */
  blockedCount?: number;
  blockedByCount?: number;
  banned?: boolean;
  /** Server-generated referral code (users.referralCode). */
  referralCode?: string;
  /** Uid of the user who referred this user, set once at signup. */
  referredBy?: string;
}

/** Full user row for the Users page (users/{uid}). */
export interface AdminUser extends UserLite {
  kycNote?: string;
  bannedAt?: string; // ISO
  banReason?: string;
  createdAt: string; // ISO
}

/** Listing row for queue/list pages (listings/{id}), enriched client-side. */
export interface Listing {
  id: string;
  title: string;
  description: string;
  price: number;
  categoryId: string;
  categoryName: string;
  condition: ConditionGrade;
  status: ListingStatus;
  photos: string[];
  videoUrl?: string;
  /** Poster frame for the listing video. */
  videoPosterUrl?: string;
  videoDurationSec?: number;
  /** One 64-bit dHash per photo (16-char hex), computed client-side. */
  photoHashes?: string[];
  /** Server-written automated check flags; empty/absent on legacy rows. */
  reviewFlags?: ReviewFlag[];
  reviewFlagDetails?: Record<string, ReviewFlagDetail>;
  /** Last 4 chars of the serial, e.g. "....1234". The full serial lives
   * only in listings/{id}/private/details and is never shown here. */
  serialMasked?: string;
  /** True when the pickup point came from a GPS fix, false for manual
   * entry, absent on legacy listings. */
  locationVerified?: boolean;
  city?: string;
  /** Price before the last edit, for price-drop display. */
  previousPrice?: number;
  priceUpdatedAt?: string; // ISO
  sellerId: string;
  seller: UserLite;
  rejectionReason?: string;
  viewCount: number;
  createdAt: string; // ISO
  submittedAt?: string; // ISO
}

/** Order row (orders/{id}), enriched client-side. */
/** Structured address: the order's `deliveryAddress` map (checkout) or a
 * listing's pickup address (`listings/{id}/private/details`). Delivery
 * addresses always carry name/phone; pickup addresses usually don't. */
export interface DeliveryAddress {
  name?: string;
  phone?: string;
  line1?: string;
  line2?: string;
  city?: string;
  state?: string;
  pincode?: string;
}

/** One entry of orders.statusHistory, appended by the backend on every
 * status or paymentStatus transition. */
export interface OrderStatusHistoryEntry {
  status: string;
  at: string; // ISO
  by: string; // system | buyer | seller | admin | courier
  note?: string;
}

/** orders.fees map, computed server-side at checkout (all INR). */
export interface OrderFees {
  promoActive?: boolean;
  sellerPct?: number;
  buyerPct?: number;
  gstPct?: number;
  sellerCommission?: number;
  sellerCommissionGst?: number;
  buyerFee?: number;
  buyerFeeGst?: number;
  deliveryFlat?: number;
  deliveryBuyerShare?: number;
  deliverySellerShare?: number;
  tds?: number;
  sellerPayout?: number;
  buyerTotal?: number;
}

export interface Order {
  id: string;
  listingId: string;
  listingTitle: string;
  listingThumb?: string;
  buyerId: string;
  buyerName: string;
  sellerId: string;
  sellerName: string;
  amount: number;
  currency: string;
  status: OrderStatus;
  paymentStatus: PaymentStatus;
  /** 'express' = next-day same-city (Trega Express); team must book same-day courier. */
  deliveryType?: 'express' | 'standard';
  /** Buyer delivery address from checkout (required for accepted-bid orders). */
  deliveryAddress?: DeliveryAddress;
  /** Seller pickup address from the listing's private details: a
   * structured map, or a plain string for older listings. Null when the
   * listing has no pickup address saved. */
  pickupAddress?: DeliveryAddress | string | null;
  /** Shiprocket shipment, created automatically when the order is paid. */
  srOrderId?: number;
  srShipmentId?: number;
  awbCode?: string;
  courierName?: string;
  /** Creation state machine: creating, pickup_scheduled, failed, awaiting_parcel, manual. */
  shipmentStatus?: string;
  shipmentStep?: string;
  shipmentError?: string;
  /** Packed parcel size entered by the seller after payment. */
  weightKg?: number;
  lengthCm?: number;
  breadthCm?: number;
  heightCm?: number;
  /** Deadline (ISO) for the seller to enter the parcel size. The order
   * books automatically after this time. */
  parcelDeadline?: string; // ISO
  pickupScheduledDate?: string;
  /** Estimated delivery, as returned by Shiprocket (human date string). */
  etd?: string;
  trackingNote?: string;
  /** End of the 24 hour payment window (ISO). */
  paymentDeadline?: string;
  paidAt?: string; // ISO
  /** payment_timeout | seller_cancelled, when the order was cancelled. */
  cancelReason?: string;
  /** When the courier first marked the order delivered (ISO). */
  courierDeliveredAt?: string;
  /** When the buyer confirmed receipt (ISO). */
  buyerConfirmedAt?: string;
  /** How delivery was proven: buyer_confirmed | courier_timeout. */
  deliveryProof?: 'buyer_confirmed' | 'courier_timeout';
  /** Full transition timeline; absent on orders placed before history
   * tracking shipped. */
  statusHistory?: OrderStatusHistoryEntry[];
  /** First delivery (ISO), starts the 72-hour support window. Set at
   * buyer confirmation, or courierDeliveredAt + 48h by the sweep. */
  deliveredAt?: string;
  /** Delivery-report state: open, resolved, or absent. */
  disputeStatus?: string;
  /** Payout record: pending, eligible, held, paid, cancelled, or
   * absent on orders delivered before settlement tracking shipped. */
  settlementStatus?: string;
  /** When the payout was marked sent (ISO). */
  settlementPaidAt?: string;
  /** UPI payment reference recorded by the admin. */
  settlementReference?: string;
  /** 'refunded' when a report resolved in the buyer's favor. */
  refundStatus?: string;
  refundReference?: string;
  /** Full fee breakdown from checkout; absent until checkout fills it. */
  fees?: OrderFees;
  /** What the buyer paid in total (item + fees + delivery share). */
  buyerTotal?: number;
  /** What the seller receives (price minus commission, GST, delivery
   * share and TDS), computed server-side at checkout. */
  sellerPayout?: number;
  /** Seller payout UPI from the listing's private details snapshot. */
  payoutUpi?: string | null;
  createdAt: string; // ISO
}

/** Delivery report (disputes/{orderId}), one per order. Written only
 * by the fileDispute / resolveDispute callables. */
export interface Dispute {
  orderId: string;
  listingId: string;
  buyerId: string;
  sellerId: string;
  amount: number;
  reason: 'not_as_described' | 'damaged' | 'wrong_item' | 'other';
  description: string;
  photoUrls: string[];
  status: 'open' | 'resolved_buyer' | 'resolved_seller';
  filedAt: string; // ISO
  resolvedAt?: string; // ISO
  resolutionNote?: string | null;
  refundReference?: string;
}

/** Bid row (bids/{id}), enriched client-side. */
export interface Bid {
  id: string;
  listingId: string;
  listingTitle: string;
  listingPrice: number;
  buyerId: string;
  buyerName: string;
  amount: number;
  status: BidStatus;
  counterAmount?: number;
  createdAt: string; // ISO
}

export interface Category {
  id: string;
  name: string;
  slug: string;
  icon?: string;
  active: boolean;
  sortOrder: number;
}

export interface DashboardStats {
  pendingReview: number;
  liveListings: number;
  soldThisMonth: number;
  gmvThisMonth: number;
  totalUsers: number;
  ordersInTransit: number;
  bidsToday: number;
}

/** Fixed set of report reasons the app submits (reports/{listingId}_{reporterId}). */
export type ReportReason =
  | 'Spam or misleading'
  | 'Fraud or scam'
  | 'Inappropriate content'
  | 'Wrong category'
  | 'Abusive behavior'
  | 'Abusive language';

export type ReportTargetType = 'listing' | 'rating' | 'user';

/** Report row (reports/{id}), enriched client-side. Reports cover
 *  listings, ratings, and user profiles. Reports are write-protected
 *  (firestore.rules denies update/delete, even for admins), the panel
 *  can only read them and act on the target itself: take down the
 *  listing, hide the rating, or ban the user. Legacy listing reports
 *  without targetType read as listing reports. */
export interface Report {
  id: string;
  targetType: ReportTargetType;
  targetId: string;
  /** Human label for the target: listing title, reported user
   * name, or a rating summary. */
  targetLabel: string;
  /** The user behind the target: listing seller, rating author,
   * or the reported user. Empty when unknown. */
  targetUserId: string;
  targetUserName: string;
  listingId: string;
  listingTitle: string;
  reporterId: string;
  reporterName: string;
  reason: ReportReason;
  createdAt: string; // ISO
}

/** config/fees, marketplace pricing. Console-only writes (firestore.rules). */
export interface FeeConfig {
  promoActive: boolean;
  sellerPct: number;
  buyerPct: number;
  deliveryFlat: number; // INR
  gstPct: number;
}

/** config/delivery, Trega Express settings. Console-only writes. */
export interface DeliveryConfig {
  enabled: boolean;
  expressCities: string[];
  cutoffHour: number; // 24h local hour, e.g. 21
}

/** config/app, minimum enforced app builds. Console-only writes. A
 *  value of 0 means unenforced for that platform. */
export interface AppVersionConfig {
  minAndroidBuild: number;
  minIosBuild: number;
}

/** Combined app config for the Settings page. */
export interface AppConfig {
  fees: FeeConfig | null;
  delivery: DeliveryConfig | null;
  appVersion: AppVersionConfig | null;
}

/** ratings/{orderId}_{raterUid}, written only by the submitRating
 * callable. Admins moderate via the hideRating callable. */
export interface Rating {
  id: string;
  orderId: string;
  listingId: string;
  listingTitle: string;
  raterUid: string;
  raterName: string;
  rateeUid: string;
  rateeName: string;
  raterRole: 'buyer' | 'seller';
  stars: number; // 1..5
  text?: string;
  hidden: boolean;
  createdAt: string; // ISO
}

/** bannedIdentities/{id}, written by the banUser callable. Holds only
 * hashes: the raw phone and Aadhaar values are never stored or shown. */
export interface BannedIdentity {
  id: string;
  /** sha256 hex of the E.164 phone with prefix "trega-phone:". */
  phoneHash: string;
  /** Existing KYC fingerprint value, or null when the user had none. */
  aadhaarFingerprint?: string | null;
  uid: string;
  userName?: string;
  reason?: string;
  bannedBy?: string;
  bannedAt: string; // ISO
  active: boolean;
}

/** metricsCounters/global, maintained by Cloud Functions on state flips
 * and rebuilt by the recomputeMetrics callable. All values are all-time
 * totals. paidOrders is optional: older counter docs may not carry it,
 * and the dashboard then falls back to a bounded orders read. */
export interface MetricsCounters {
  listingsLive: number;
  listingsPending: number;
  offersTotal: number;
  ordersByStatus: Record<string, number>;
  /** Sum of amount over orders with paymentStatus SUCCESS. */
  gmvPaid: number;
  disputesTotal: number;
  disputesOpen: number;
  settlementsPendingTotal: number;
  settlementsPaidTotal: number;
  /** Count of orders with paymentStatus SUCCESS, when maintained. */
  paidOrders?: number;
  recomputedAt?: string; // ISO
  updatedAt?: string; // ISO
}

/** Last-30-days numbers computed client-side from a bounded orders read
 * (newest 1000 orders by createdAt). truncated is true when the read
 * filled the limit and the oldest sampled order is still inside the
 * window, so older orders in the window may be missing. */
export interface Metrics30d {
  windowDays: number;
  sampledOrders: number;
  truncated: boolean;
  orders: number;
  paidOrders: number;
  gmv: number;
  disputes: number;
  /** Paid orders and disputed orders across the whole sampled set,
   * any date. When sampledOrders is under the read limit the sample
   * covers every order, so these double as all-time fallbacks. */
  sampledPaidOrders: number;
  sampledDisputes: number;
}

/** One payout reconciliation row, built from an order whose settlement
 * is eligible or paid. upiId comes from the listing private details
 * snapshot (same source as the Orders settlement block). */
export interface SettlementRow {
  orderId: string;
  sellerId: string;
  sellerName: string;
  amount: number;
  upiId: string;
  status: 'eligible' | 'paid';
  paidAt?: string; // ISO
  utr?: string;
  createdAt: string; // ISO
}

export type SupportTicketStatus = 'open' | 'answered' | 'closed';
export type SupportCategory = 'order' | 'payment' | 'listing' | 'kyc' | 'account' | 'other';

/** supportTickets/{ticketId}. Support communication with Trega only,
 * never buyer to seller chat. Writes go through callables. */
export interface SupportTicket {
  id: string;
  uid: string;
  userName: string;
  category: SupportCategory;
  subject: string;
  status: SupportTicketStatus;
  orderId?: string;
  listingId?: string;
  listingTitle?: string;
  unreadForUser: boolean;
  unreadForAdmin: boolean;
  /** Server-written content filter flag: the ticket text matched
   * profanity, contact, or payment bait patterns. Flag only,
   * support access is never refused. */
  contentFlagged?: boolean;
  contentFlagCategories?: string[];
  createdAt: string; // ISO
  updatedAt?: string; // ISO
  lastMessageAt?: string; // ISO
}

/** supportTickets/{ticketId}/messages/{msgId}. from is the user uid or
 * the literal "admin". */
export interface SupportMessage {
  id: string;
  from: string;
  fromAdmin: boolean;
  text: string;
  photoUrl?: string;
  createdAt: string; // ISO
}

export type AdminAlertType =
  | 'shipment_failed'
  | 'payment_stuck'
  | 'webhook_silent'
  | 'dispute_ageing'
  | 'referral_fraud';

/** adminAlerts/{alertId}, written by the hourly opsAlertSweep. One open
 * alert per dedupeKey (type plus refId). Acknowledged via the
 * ackAdminAlert callable. */
export interface AdminAlert {
  id: string;
  type: AdminAlertType | string;
  severity: string;
  refId: string;
  message: string;
  status: 'open' | 'acknowledged' | string;
  dedupeKey?: string;
  createdAt: string; // ISO
  acknowledgedAt?: string; // ISO
}

export type ReferralPayoutStatus = 'pending_details' | 'ready' | 'paid' | 'rejected';

/** referralPayouts/{id}. Rs 100 UPI reward per side, paid manually by
 * the admin outside the system; the UTR is recorded through the
 * markReferralPayoutPaid callable. upiId is admin-visible only. */
export interface ReferralPayout {
  id: string;
  uid: string;
  userName: string;
  referralId: string;
  orderId: string;
  amount: number;
  upiId?: string;
  status: ReferralPayoutStatus;
  rejectReason?: string;
  fraudFlags: string[];
  createdAt: string; // ISO
  readyAt?: string; // ISO
  paidAt?: string; // ISO
  utr?: string;
}

export type ReferralStatus = 'attributed' | 'ordered' | 'rewarded' | 'blocked';

/** referrals/{id}, one attribution of an invited user to a referrer. */
export interface Referral {
  id: string;
  referrerUid: string;
  referrerName: string;
  inviteeUid: string;
  inviteeName: string;
  code: string;
  status: ReferralStatus;
  blockReason?: string;
  qualifyingOrderId?: string;
  createdAt: string; // ISO
  rewardedAt?: string; // ISO
}

/** Referral payout totals from a bounded raw read of referralPayouts. */
export interface ReferralPayoutTotals {
  sampled: number;
  truncated: boolean;
  paidTotal: number;
  paidCount: number;
  readyTotal: number;
  readyCount: number;
  pendingDetailsTotal: number;
  pendingDetailsCount: number;
  /** pending_details plus ready, the money still to go out. */
  pendingTotal: number;
  rejectedCount: number;
  flaggedCount: number;
}

/** campaigns/{id}, one marketing push to opted-in users, written by the sendCampaign callable. */
export interface Campaign {
  id: string;
  title: string;
  body: string;
  imageUrl?: string;
  linkType: 'none' | 'listing' | 'category';
  listingId?: string;
  categoryId?: string;
  categoryName?: string;
  recipients: number;
  sent: number;
  failed: number;
  /** Users with a token skipped for lack of marketing opt-in. */
  skippedNoConsent?: number;
  createdAt: string;
}
