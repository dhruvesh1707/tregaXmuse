import { useEffect, useState } from 'react';
import {
  addDoc,
  collection,
  deleteDoc,
  doc,
  getCountFromServer,
  getDoc,
  getDocs,
  limit,
  onSnapshot,
  orderBy,
  query,
  serverTimestamp,
  updateDoc,
  where,
  type DocumentData,
  type QueryConstraint,
  type Timestamp,
} from 'firebase/firestore';
import { httpsCallable } from 'firebase/functions';
import { db, functions } from './firebase';
import type {
  AdminAlert,
  AdminUser,
  AppConfig,
  AppVersionConfig,
  BannedIdentity,
  Bid,
  Campaign,
  Category,
  DashboardStats,
  DeliveryAddress,
  DeliveryConfig,
  Dispute,
  FeeConfig,
  KycStatus,
  Listing,
  Metrics30d,
  MetricsCounters,
  Order,
  OrderFees,
  OrderStatusHistoryEntry,
  Rating,
  Referral,
  ReferralPayout,
  ReferralPayoutTotals,
  Report,
  ReportReason,
  ReportTargetType,
  ReviewFlag,
  ReviewFlagDetail,
  SettlementRow,
  SupportCategory,
  SupportMessage,
  SupportTicket,
  SupportTicketStatus,
  UserLite,
} from '../api/types';

/** Firestore Timestamp | ISO string | {seconds} → ISO string. */
export function tsToIso(v: unknown): string {
  if (!v) return '';
  if (typeof v === 'string') return v;
  const t = v as Partial<Timestamp>;
  if (typeof t.toDate === 'function') return (t as Timestamp).toDate().toISOString();
  const s = (v as { seconds?: number }).seconds;
  if (typeof s === 'number') return new Date(s * 1000).toISOString();
  return '';
}

// ── In-memory enrichment caches ──────────────────────────────────────────
// Users and listings change rarely relative to admin browsing; caching keeps
// the N+1 lookups (seller names, listing titles) cheap.
const userCache = new Map<string, UserLite>();
const listingLiteCache = new Map<string, { id: string; title: string; price: number; photos: string[] }>();

function toUserLite(id: string, d: DocumentData): UserLite {
  return {
    id,
    name: (d.name as string) || (d.phone as string) || 'Unknown user',
    phone: d.phone as string | undefined,
    avatarUrl: d.avatarUrl as string | undefined,
    role: (d.role as UserLite['role']) ?? 'buyer',
    kycStatus: (d.kycStatus as KycStatus) ?? 'unverified',
    verifiedSeller: (d.verifiedSeller as boolean) ?? false,
    ratingAvg: d.ratingAvg as number | undefined,
    ratingCount: d.ratingCount as number | undefined,
    completedSales: d.completedSales as number | undefined,
    completedPurchases: d.completedPurchases as number | undefined,
    blockedCount: d.blockedCount as number | undefined,
    blockedByCount: d.blockedByCount as number | undefined,
    banned: (d.banned as boolean) ?? false,
    referralCode: typeof d.referralCode === 'string' ? d.referralCode : undefined,
    referredBy: typeof d.referredBy === 'string' ? d.referredBy : undefined,
  };
}

export async function fetchUserLite(uid: string): Promise<UserLite> {
  const hit = userCache.get(uid);
  if (hit) return hit;
  try {
    const snap = await getDoc(doc(db, 'users', uid));
    const lite = snap.exists() ? toUserLite(snap.id, snap.data()) : { id: uid, name: 'Unknown user', role: 'buyer', kycStatus: 'unverified', verifiedSeller: false } as UserLite;
    userCache.set(uid, lite);
    return lite;
  } catch {
    return { id: uid, name: 'Unknown user', role: 'buyer', kycStatus: 'unverified', verifiedSeller: false };
  }
}

async function fetchListingLite(id: string) {
  const hit = listingLiteCache.get(id);
  if (hit) return hit;
  const fallback = { id, title: 'Listing', price: 0, photos: [] as string[] };
  try {
    const snap = await getDoc(doc(db, 'listings', id));
    if (!snap.exists()) return fallback;
    const d = snap.data();
    const lite = {
      id,
      title: (d.title as string) ?? 'Listing',
      price: (d.price as number) ?? 0,
      photos: (d.photos as string[]) ?? [],
    };
    listingLiteCache.set(id, lite);
    return lite;
  } catch {
    return fallback;
  }
}

// ── Mappers ──────────────────────────────────────────────────────────────

// Pickup addresses never change; cache them like users/listings.
const pickupCache = new Map<string, DeliveryAddress | string | null>();
const payoutUpiCache = new Map<string, string | null>();

/** Coerces a Firestore value to a structured address, or undefined when
 * it is not a map with at least a first address line. */
function toDeliveryAddress(v: unknown): DeliveryAddress | undefined {
  if (!v || typeof v !== 'object') return undefined;
  const m = v as Record<string, unknown>;
  const str = (k: string) => (typeof m[k] === 'string' ? (m[k] as string) : undefined);
  if (!str('line1')) return undefined;
  return {
    name: str('name'),
    phone: str('phone'),
    line1: str('line1'),
    line2: str('line2'),
    city: str('city'),
    state: str('state'),
    pincode: str('pincode'),
  };
}

/** Seller pickup address from `listings/{id}/private/details`: a
 * structured map, a plain string for older listings, or null when none
 * is saved. Never throws, a missing doc just means no address. */
async function fetchPickupAddress(listingId: string): Promise<DeliveryAddress | string | null> {
  const hit = pickupCache.get(listingId);
  if (hit !== undefined) return hit;
  try {
    const snap = await getDoc(doc(db, 'listings', listingId, 'private', 'details'));
    const raw = snap.exists() ? snap.data().pickupAddress : undefined;
    const value =
      typeof raw === 'string' ? raw : (toDeliveryAddress(raw) ?? null);
    pickupCache.set(listingId, value);
    return value;
  } catch {
    return null;
  }
}

/** Seller payout UPI from `listings/{id}/private/details`, snapshotted
 * at publish time. Never throws, a missing doc just means no UPI. */
async function fetchPayoutUpi(listingId: string): Promise<string | null> {
  const hit = payoutUpiCache.get(listingId);
  if (hit !== undefined) return hit;
  try {
    const snap = await getDoc(doc(db, 'listings', listingId, 'private', 'details'));
    const raw = snap.exists() ? snap.data().payoutUpi : undefined;
    const value = typeof raw === 'string' && raw ? raw : null;
    payoutUpiCache.set(listingId, value);
    return value;
  } catch {
    return null;
  }
}

/** Coerces listings.reviewFlagDetails (a map of flag to evidence) into
 * the typed shape, dropping anything that is not a plain object. */
function toReviewFlagDetails(v: unknown): Record<string, ReviewFlagDetail> | undefined {
  if (!v || typeof v !== 'object' || Array.isArray(v)) return undefined;
  const out: Record<string, ReviewFlagDetail> = {};
  for (const [flag, raw] of Object.entries(v as Record<string, unknown>)) {
    if (!raw || typeof raw !== 'object') continue;
    const m = raw as Record<string, unknown>;
    const detail: ReviewFlagDetail = {};
    if (typeof m.matchedListingId === 'string') detail.matchedListingId = m.matchedListingId;
    if (typeof m.distance === 'number') detail.distance = m.distance;
    if (typeof m.median === 'number') detail.median = m.median;
    if (typeof m.sampleSize === 'number') detail.sampleSize = m.sampleSize;
    out[flag] = detail;
  }
  return Object.keys(out).length > 0 ? out : undefined;
}

export function mapListing(id: string, d: DocumentData, seller: UserLite, categoryName: string): Listing {
  return {
    id,
    title: (d.title as string) ?? '',
    description: (d.description as string) ?? '',
    price: (d.price as number) ?? 0,
    categoryId: (d.categoryId as string) ?? '',
    categoryName,
    condition: (d.condition as Listing['condition']) ?? 'good',
    status: (d.status as Listing['status']) ?? 'draft',
    photos: (d.photos as string[]) ?? [],
    videoUrl: d.videoUrl as string | undefined,
    videoPosterUrl: d.videoPosterUrl as string | undefined,
    videoDurationSec: d.videoDurationSec as number | undefined,
    photoHashes: Array.isArray(d.photoHashes)
      ? (d.photoHashes as unknown[]).filter((h): h is string => typeof h === 'string')
      : undefined,
    reviewFlags: Array.isArray(d.reviewFlags)
      ? (d.reviewFlags as unknown[]).filter((f): f is ReviewFlag => typeof f === 'string')
      : undefined,
    reviewFlagDetails: toReviewFlagDetails(d.reviewFlagDetails),
    serialMasked: d.serialMasked as string | undefined,
    locationVerified: typeof d.locationVerified === 'boolean' ? d.locationVerified : undefined,
    city: d.city as string | undefined,
    previousPrice: d.previousPrice as number | undefined,
    priceUpdatedAt: tsToIso(d.priceUpdatedAt) || undefined,
    sellerId: (d.sellerId as string) ?? '',
    seller,
    rejectionReason: d.rejectionReason as string | undefined,
    viewCount: (d.viewCount as number) ?? 0,
    createdAt: tsToIso(d.createdAt),
    submittedAt: d.submittedAt ? tsToIso(d.submittedAt) : undefined,
  };
}

/** Coerces orders.fees into the typed breakdown, keeping only numeric
 * and boolean fields the backend writes. */
function toOrderFees(v: unknown): OrderFees | undefined {
  if (!v || typeof v !== 'object') return undefined;
  const m = v as Record<string, unknown>;
  const num = (k: string) => (typeof m[k] === 'number' ? (m[k] as number) : undefined);
  return {
    promoActive: typeof m.promoActive === 'boolean' ? m.promoActive : undefined,
    sellerPct: num('sellerPct'),
    buyerPct: num('buyerPct'),
    gstPct: num('gstPct'),
    sellerCommission: num('sellerCommission'),
    sellerCommissionGst: num('sellerCommissionGst'),
    buyerFee: num('buyerFee'),
    buyerFeeGst: num('buyerFeeGst'),
    deliveryFlat: num('deliveryFlat'),
    deliveryBuyerShare: num('deliveryBuyerShare'),
    deliverySellerShare: num('deliverySellerShare'),
    tds: num('tds'),
    sellerPayout: num('sellerPayout'),
    buyerTotal: num('buyerTotal'),
  };
}

/** Coerces orders.statusHistory into typed entries with ISO times. */
function toStatusHistory(v: unknown): OrderStatusHistoryEntry[] | undefined {
  if (!Array.isArray(v)) return undefined;
  const out: OrderStatusHistoryEntry[] = [];
  for (const raw of v) {
    if (!raw || typeof raw !== 'object') continue;
    const m = raw as Record<string, unknown>;
    if (typeof m.status !== 'string') continue;
    out.push({
      status: m.status,
      at: tsToIso(m.at),
      by: typeof m.by === 'string' ? m.by : 'system',
      note: typeof m.note === 'string' && m.note ? m.note : undefined,
    });
  }
  return out.length > 0 ? out : undefined;
}

export async function mapOrder(id: string, d: DocumentData): Promise<Order> {
  const [listing, buyer, seller, pickupAddress, payoutUpi] = await Promise.all([
    fetchListingLite(d.listingId as string),
    fetchUserLite(d.buyerId as string),
    fetchUserLite(d.sellerId as string),
    fetchPickupAddress(d.listingId as string),
    fetchPayoutUpi(d.listingId as string),
  ]);
  const fees = toOrderFees(d.fees);
  return {
    id,
    listingId: (d.listingId as string) ?? '',
    listingTitle: listing.title,
    listingThumb: listing.photos[0],
    buyerId: (d.buyerId as string) ?? '',
    buyerName: buyer.name,
    sellerId: (d.sellerId as string) ?? '',
    sellerName: seller.name,
    amount: (d.amount as number) ?? 0,
    currency: (d.currency as string) ?? 'INR',
    status: (d.status as Order['status']) ?? 'placed',
    paymentStatus: (d.paymentStatus as Order['paymentStatus']) ?? 'PENDING',
    deliveryType: (d.deliveryType as Order['deliveryType']) ?? 'standard',
    deliveryAddress: toDeliveryAddress(d.deliveryAddress),
    pickupAddress,
    srOrderId: d.srOrderId as number | undefined,
    srShipmentId: d.srShipmentId as number | undefined,
    awbCode: d.awbCode as string | undefined,
    courierName: d.courierName as string | undefined,
    shipmentStatus: d.shipmentStatus as string | undefined,
    shipmentStep: d.shipmentStep as string | undefined,
    shipmentError: d.shipmentError as string | undefined,
    weightKg: d.weightKg as number | undefined,
    lengthCm: d.lengthCm as number | undefined,
    breadthCm: d.breadthCm as number | undefined,
    heightCm: d.heightCm as number | undefined,
    parcelDeadline: tsToIso(d.parcelDeadline) || undefined,
    pickupScheduledDate: d.pickupScheduledDate as string | undefined,
    etd: d.etd as string | undefined,
    trackingNote: d.trackingNote as string | undefined,
    paymentDeadline: tsToIso(d.paymentDeadline) || undefined,
    paidAt: tsToIso(d.paidAt) || undefined,
    cancelReason: d.cancelReason as string | undefined,
    courierDeliveredAt: tsToIso(d.courierDeliveredAt) || undefined,
    buyerConfirmedAt: tsToIso(d.buyerConfirmedAt) || undefined,
    deliveryProof: d.deliveryProof as Order['deliveryProof'],
    statusHistory: toStatusHistory(d.statusHistory),
    deliveredAt: tsToIso(d.deliveredAt) || undefined,
    disputeStatus: d.disputeStatus as string | undefined,
    settlementStatus: d.settlementStatus as string | undefined,
    settlementPaidAt: tsToIso(d.settlementPaidAt) || undefined,
    settlementReference: d.settlementReference as string | undefined,
    refundStatus: d.refundStatus as string | undefined,
    refundReference: d.refundReference as string | undefined,
    fees,
    buyerTotal: (d.buyerTotal as number | undefined) ?? fees?.buyerTotal,
    sellerPayout: fees?.sellerPayout,
    payoutUpi,
    createdAt: tsToIso(d.createdAt),
  };
}

export async function mapBid(id: string, d: DocumentData): Promise<Bid> {
  const [listing, buyer] = await Promise.all([
    fetchListingLite(d.listingId as string),
    fetchUserLite(d.buyerId as string),
  ]);
  return {
    id,
    listingId: (d.listingId as string) ?? '',
    listingTitle: listing.title,
    listingPrice: listing.price,
    buyerId: (d.buyerId as string) ?? '',
    buyerName: buyer.name,
    amount: (d.amount as number) ?? 0,
    status: (d.status as Bid['status']) ?? 'open',
    counterAmount: d.counterAmount as number | undefined,
    createdAt: tsToIso(d.createdAt),
  };
}

export function mapCategory(id: string, d: DocumentData): Category {
  return {
    id,
    name: (d.name as string) ?? '',
    slug: (d.slug as string) ?? id,
    icon: d.icon as string | undefined,
    active: (d.active as boolean) ?? true,
    sortOrder: (d.sortOrder as number) ?? 0,
  };
}

function mapAdminUser(id: string, d: DocumentData): AdminUser {
  return {
    ...toUserLite(id, d),
    kycNote: d.kycNote as string | undefined,
    bannedAt: tsToIso(d.bannedAt) || undefined,
    banReason: d.banReason as string | undefined,
    createdAt: tsToIso(d.createdAt),
  };
}

export async function mapRating(id: string, d: DocumentData): Promise<Rating> {
  const [listing, rater, ratee] = await Promise.all([
    fetchListingLite(d.listingId as string),
    fetchUserLite(d.raterUid as string),
    fetchUserLite(d.rateeUid as string),
  ]);
  return {
    id,
    orderId: (d.orderId as string) ?? '',
    listingId: (d.listingId as string) ?? '',
    listingTitle: listing.title,
    raterUid: (d.raterUid as string) ?? '',
    raterName: rater.name,
    rateeUid: (d.rateeUid as string) ?? '',
    rateeName: ratee.name,
    raterRole: (d.raterRole as Rating['raterRole']) ?? 'buyer',
    stars: (d.stars as number) ?? 0,
    text: d.text as string | undefined,
    hidden: (d.hidden as boolean) ?? false,
    createdAt: tsToIso(d.createdAt),
  };
}

async function mapBannedIdentity(id: string, d: DocumentData): Promise<BannedIdentity> {
  const uid = (d.uid as string) ?? '';
  const user = uid ? await fetchUserLite(uid) : null;
  return {
    id,
    phoneHash: (d.phoneHash as string) ?? '',
    aadhaarFingerprint: (d.aadhaarFingerprint as string | null | undefined) ?? null,
    uid,
    userName: user?.name,
    reason: d.reason as string | undefined,
    bannedBy: d.bannedBy as string | undefined,
    bannedAt: tsToIso(d.bannedAt),
    active: (d.active as boolean) ?? true,
  };
}

/** Listing title for a report row, falls back to the raw listing ID when the
 *  listing doc is missing (e.g. already removed), so the row still renders. */
async function fetchListingTitle(id: string): Promise<string> {
  if (!id) return '';
  try {
    const snap = await getDoc(doc(db, 'listings', id));
    if (snap.exists()) return (snap.data().title as string) ?? id;
  } catch {
    /* fall through to the raw id */
  }
  return id;
}

/** Rating summary for a report row: stars, a text snippet, and
 *  the rating author. Falls back to the raw rating ID when the
 *  rating doc is missing, so the row still renders. */
async function fetchRatingSummary(
  id: string,
): Promise<{ label: string; raterUid: string }> {
  if (!id) return { label: '', raterUid: '' };
  try {
    const snap = await getDoc(doc(db, 'ratings', id));
    if (snap.exists()) {
      const r = snap.data();
      const stars = (r.stars as number) ?? 0;
      const text = ((r.text as string) ?? '').trim();
      const snippet = text
        ? `: ${text.length > 80 ? `${text.slice(0, 80)}...` : text}`
        : '';
      return {
        label: `${stars} star rating${snippet}`,
        raterUid: (r.raterUid as string) ?? '',
      };
    }
  } catch {
    /* fall through to the raw id */
  }
  return { label: id, raterUid: '' };
}

/** Listing seller for a report row, empty when the listing is gone. */
async function fetchListingSeller(id: string): Promise<string> {
  if (!id) return '';
  try {
    const snap = await getDoc(doc(db, 'listings', id));
    if (snap.exists()) return (snap.data().sellerId as string) ?? '';
  } catch {
    /* fall through */
  }
  return '';
}

export async function mapReport(id: string, d: DocumentData): Promise<Report> {
  const targetType = ((d.targetType as string) ?? 'listing') as ReportTargetType;
  const listingId = (d.listingId as string) ?? '';
  const targetId =
    (d.targetId as string) ?? (targetType === 'listing' ? listingId : '');
  const reporter = await fetchUserLite(d.reporterId as string);

  let targetLabel = targetId;
  let targetUserId = '';
  let listingTitle = '';
  if (targetType === 'listing') {
    listingTitle = await fetchListingTitle(targetId);
    targetLabel = listingTitle;
    targetUserId = await fetchListingSeller(targetId);
  } else if (targetType === 'rating') {
    const summary = await fetchRatingSummary(targetId);
    targetLabel = summary.label;
    targetUserId = summary.raterUid;
  } else {
    targetUserId = targetId;
  }
  const targetUser = targetUserId
    ? await fetchUserLite(targetUserId)
    : null;
  if (targetType === 'user' && targetUser) {
    targetLabel = targetUser.name;
  }

  return {
    id,
    targetType,
    targetId,
    targetLabel,
    targetUserId,
    targetUserName: targetUser?.name ?? '',
    listingId: targetType === 'listing' ? targetId : listingId,
    listingTitle,
    reporterId: (d.reporterId as string) ?? '',
    reporterName: reporter.name,
    reason: (d.reason as ReportReason) ?? 'Spam or misleading',
    createdAt: tsToIso(d.createdAt),
  };
}

function mapFeeConfig(d: DocumentData): FeeConfig {
  return {
    promoActive: (d.promoActive as boolean) ?? false,
    sellerPct: (d.sellerPct as number) ?? 0,
    buyerPct: (d.buyerPct as number) ?? 0,
    deliveryFlat: (d.deliveryFlat as number) ?? 0,
    gstPct: (d.gstPct as number) ?? 0,
  };
}

function mapDeliveryConfig(d: DocumentData): DeliveryConfig {
  return {
    enabled: (d.enabled as boolean) ?? false,
    expressCities: (d.expressCities as string[]) ?? [],
    cutoffHour: (d.cutoffHour as number) ?? 21,
  };
}

function mapAppVersionConfig(d: DocumentData): AppVersionConfig {
  return {
    minAndroidBuild: typeof d.minAndroidBuild === 'number' ? d.minAndroidBuild : 0,
    minIosBuild: typeof d.minIosBuild === 'number' ? d.minIosBuild : 0,
  };
}

// ── Pagination helpers ───────────────────────────────────────────────────
export interface Paged<T> {
  rows: T[];
  total: number;
  loading: boolean;
  error: string | null;
  refresh: () => void;
}

function paginate<T>(rows: T[], page: number, pageSize: number): { rows: T[]; total: number } {
  const total = rows.length;
  return { rows: rows.slice((page - 1) * pageSize, page * pageSize), total };
}

/** Generic paged listener: single-field Firestore query, everything else
 * (sort / search / pagination) client-side so no composite indexes are needed. */
function usePagedQuery<T>(
  collectionName: string,
  constraints: QueryConstraint[],
  depsKey: string,
  mapRow: (id: string, data: DocumentData) => Promise<T> | T,
  opts: {
    page: number;
    pageSize: number;
    search?: string;
    searchIn?: (row: T) => string;
    sort?: (a: T, b: T) => number;
    fetchLimit?: number;
  },
): Paged<T> {
  const [all, setAll] = useState<T[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    const q = query(
      collection(db, collectionName),
      ...constraints,
      limit(opts.fetchLimit ?? 400),
    );
    const unsub = onSnapshot(
      q,
      (snap) => {
        void (async () => {
          try {
            const rows = await Promise.all(snap.docs.map((d) => mapRow(d.id, d.data())));
            if (cancelled) return;
            setAll(rows);
            setError(null);
          } catch (e) {
            if (!cancelled) setError(e instanceof Error ? e.message : 'Failed to load.');
          } finally {
            if (!cancelled) setLoading(false);
          }
        })();
      },
      (e) => {
        if (!cancelled) {
          setError(e.message);
          setLoading(false);
        }
      },
    );
    return () => {
      cancelled = true;
      unsub();
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [collectionName, depsKey, tick]);

  let rows = all;
  if (opts.sort) rows = [...rows].sort(opts.sort);
  if (opts.search && opts.searchIn) {
    const s = opts.search.toLowerCase();
    rows = rows.filter((r) => opts.searchIn!(r).toLowerCase().includes(s));
  }
  const { rows: pageRows, total } = paginate(rows, opts.page, opts.pageSize);
  return { rows: pageRows, total, loading, error, refresh: () => setTick((t) => t + 1) };
}

// ── Page hooks ───────────────────────────────────────────────────────────
const byNewest = <T extends { createdAt: string }>(a: T, b: T) =>
  (b.createdAt || '').localeCompare(a.createdAt || '');
const byOldest = <T extends { createdAt: string }>(a: T, b: T) =>
  (a.createdAt || '').localeCompare(b.createdAt || '');

/** Review queue: listings awaiting approval, oldest first. */
export function useReviewQueue(page: number, pageSize: number, search: string, categories: Map<string, string>): Paged<Listing> {
  return usePagedQuery<Listing>(
    'listings',
    [where('status', '==', 'pending')],
    `review|${page}|${search}`,
    async (id, d) => {
      const seller = await fetchUserLite(d.sellerId as string);
      return mapListing(id, d, seller, categories.get(d.categoryId as string) ?? (d.categoryId as string) ?? '');
    },
    {
      page,
      pageSize,
      search,
      searchIn: (l) => `${l.title} ${l.seller.name} ${l.description}`,
      sort: byOldest,
    },
  );
}

/** All listings with an optional status filter. */
export function useListings(status: string, page: number, pageSize: number, search: string, categories: Map<string, string>): Paged<Listing> {
  const constraints: QueryConstraint[] = status === 'all' ? [] : [where('status', '==', status)];
  return usePagedQuery<Listing>(
    'listings',
    constraints,
    `listings|${status}|${page}|${search}`,
    async (id, d) => {
      const seller = await fetchUserLite(d.sellerId as string);
      return mapListing(id, d, seller, categories.get(d.categoryId as string) ?? (d.categoryId as string) ?? '');
    },
    {
      page,
      pageSize,
      search,
      searchIn: (l) => `${l.title} ${l.seller.name} ${l.description}`,
      sort: byNewest,
    },
  );
}

/** Single listing detail (real-time). */
export function useListing(id: string | undefined, categories: Map<string, string>) {
  const [listing, setListing] = useState<Listing | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!id) {
      setLoading(false);
      return;
    }
    setLoading(true);
    const unsub = onSnapshot(
      doc(db, 'listings', id),
      (snap) => {
        void (async () => {
          if (!snap.exists()) {
            setListing(null);
            setError('Listing not found.');
            setLoading(false);
            return;
          }
          const d = snap.data();
          const seller = await fetchUserLite(d.sellerId as string);
          setListing(mapListing(snap.id, d, seller, categories.get(d.categoryId as string) ?? (d.categoryId as string) ?? ''));
          setError(null);
          setLoading(false);
        })();
      },
      (e) => {
        setError(e.message);
        setLoading(false);
      },
    );
    return unsub;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [id]);

  return { listing, loading, error };
}

export function useUsers(kyc: string, page: number, pageSize: number, search: string): Paged<AdminUser> {
  // The 'banned' tab filters on the banned flag instead of KYC status;
  // both stay single-field queries.
  const constraints: QueryConstraint[] =
    kyc === 'all'
      ? []
      : kyc === 'banned'
        ? [where('banned', '==', true)]
        : [where('kycStatus', '==', kyc)];
  return usePagedQuery<AdminUser>(
    'users',
    constraints,
    `users|${kyc}|${page}|${search}`,
    (id, d) => mapAdminUser(id, d),
    {
      page,
      pageSize,
      search,
      searchIn: (u) => `${u.name} ${u.phone ?? ''}`,
      sort: byNewest,
    },
  );
}

export function useOrders(
  status: string,
  page: number,
  pageSize: number,
  search: string,
  expressOnly = false,
): Paged<Order> {
  // The 'reports' tab lists orders with an open delivery report, and
  // the 'payment_pending' tab lists orders inside the 24 hour payment
  // window (created at acceptance, not paid yet). Both replace the
  // status filter (never combine with it), so the query stays
  // single-field and needs no composite index.
  const constraints: QueryConstraint[] =
    status === 'reports'
      ? [where('disputeStatus', '==', 'open')]
      : status === 'payment_pending'
        ? [where('paymentStatus', '==', 'PENDING')]
        : status === 'all'
          ? []
          : [where('status', '==', status)];
  if (expressOnly && status !== 'reports' && status !== 'payment_pending') constraints.push(where('deliveryType', '==', 'express'));
  return usePagedQuery<Order>(
    'orders',
    constraints,
    `orders|${status}|${page}|${search}|${expressOnly}`,
    mapOrder,
    {
      page,
      pageSize,
      search,
      searchIn: (o) => `${o.listingTitle} ${o.buyerName} ${o.sellerName} ${o.id}`,
      sort: byNewest,
    },
  );
}

/** Bounded full order list for the Orders attention grouping, which
 * needs orders across every status at once. Single collection read,
 * grouping and pagination happen client-side. */
export function useAllOrders(fetchLimit = 400) {
  const [rows, setRows] = useState<Order[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    const unsub = onSnapshot(
      query(collection(db, 'orders'), limit(fetchLimit)),
      (snap) => {
        void (async () => {
          try {
            const mapped = await Promise.all(snap.docs.map((d) => mapOrder(d.id, d.data())));
            if (cancelled) return;
            mapped.sort(byNewest);
            setRows(mapped);
            setError(null);
          } catch (e) {
            if (!cancelled) setError(e instanceof Error ? e.message : 'Failed to load orders.');
          } finally {
            if (!cancelled) setLoading(false);
          }
        })();
      },
      (e) => {
        if (!cancelled) {
          setError(e.message);
          setLoading(false);
        }
      },
    );
    return () => {
      cancelled = true;
      unsub();
    };
  }, [fetchLimit, tick]);

  return { rows, loading, error, refresh: () => setTick((t) => t + 1) };
}

/** Ratings moderation list. The visible/hidden tabs filter on the
 * hidden flag (single-field); everything else is client-side. */
export function useRatings(
  filter: string,
  page: number,
  pageSize: number,
  search: string,
): Paged<Rating> {
  const constraints: QueryConstraint[] =
    filter === 'visible'
      ? [where('hidden', '==', false)]
      : filter === 'hidden'
        ? [where('hidden', '==', true)]
        : [];
  return usePagedQuery<Rating>(
    'ratings',
    constraints,
    `ratings|${filter}|${page}|${search}`,
    mapRating,
    {
      page,
      pageSize,
      search,
      searchIn: (r) => `${r.raterName} ${r.rateeName} ${r.listingTitle} ${r.text ?? ''}`,
      sort: byNewest,
    },
  );
}

/** Banned identity records (admin read, firestore.rules allows isAdmin).
 * Holds hashes only, never raw phone or Aadhaar values. */
export function useBannedIdentities() {
  const [rows, setRows] = useState<BannedIdentity[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    const unsub = onSnapshot(
      query(collection(db, 'bannedIdentities'), limit(200)),
      (snap) => {
        void (async () => {
          try {
            const mapped = await Promise.all(
              snap.docs.map((d) => mapBannedIdentity(d.id, d.data())),
            );
            if (cancelled) return;
            mapped.sort((a, b) => (b.bannedAt || '').localeCompare(a.bannedAt || ''));
            setRows(mapped);
            setError(null);
          } catch (e) {
            if (!cancelled) {
              setError(e instanceof Error ? e.message : 'Failed to load banned identities.');
            }
          } finally {
            if (!cancelled) setLoading(false);
          }
        })();
      },
      (e) => {
        if (!cancelled) {
          setError(e.message);
          setLoading(false);
        }
      },
    );
    return () => {
      cancelled = true;
      unsub();
    };
  }, [tick]);

  return { rows, loading, error, refresh: () => setTick((t) => t + 1) };
}

export function useBids(status: string, page: number, pageSize: number): Paged<Bid> {
  const constraints: QueryConstraint[] = status === 'all' ? [] : [where('status', '==', status)];
  return usePagedQuery<Bid>('bids', constraints, `bids|${status}|${page}`, mapBid, {
    page,
    pageSize,
    sort: byNewest,
  });
}

/** User-submitted listing reports, newest first. Reports are read-only
 *  (firestore.rules denies update/delete, even for admins), moderation
 *  acts on the listing itself via the reviewListing callable. */
export function useReports(page: number, pageSize: number): Paged<Report> {
  return usePagedQuery<Report>('reports', [], `reports|${page}`, mapReport, {
    page,
    pageSize,
    sort: byNewest,
  });
}

function mapCampaign(id: string, d: DocumentData): Campaign {
  return {
    id,
    title: (d.title as string) ?? '',
    body: (d.body as string) ?? '',
    imageUrl: (d.imageUrl as string | null) ?? undefined,
    linkType: (d.linkType as Campaign['linkType']) ?? 'none',
    listingId: (d.listingId as string | null) ?? undefined,
    categoryId: (d.categoryId as string | null) ?? undefined,
    categoryName: (d.categoryName as string | null) ?? undefined,
    recipients: (d.recipients as number) ?? 0,
    sent: (d.sent as number) ?? 0,
    failed: (d.failed as number) ?? 0,
    skippedNoConsent: (d.skippedNoConsent as number) ?? 0,
    createdAt: tsToIso(d.createdAt),
  };
}

/** Past campaign sends, newest first (written by sendCampaign). */
export function useCampaigns(page: number, pageSize: number): Paged<Campaign> {
  return usePagedQuery<Campaign>('campaigns', [], `campaigns|${page}`, mapCampaign, {
    page,
    pageSize,
    sort: byNewest,
  });
}

/** App config (config/fees + config/delivery + config/app), real-time. Writes are
 *  console-only (firestore.rules), this hook reads only. */
export function useAppConfig(): AppConfig & { loading: boolean; error: string | null } {
  const [fees, setFees] = useState<FeeConfig | null>(null);
  const [delivery, setDelivery] = useState<DeliveryConfig | null>(null);
  const [appVersion, setAppVersion] = useState<AppVersionConfig | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    const onErr = (e: Error) => {
      setError(e.message);
      setLoading(false);
    };
    const unsubFees = onSnapshot(
      doc(db, 'config', 'fees'),
      (snap) => {
        setFees(snap.exists() ? mapFeeConfig(snap.data()) : null);
        setError(null);
        setLoading(false);
      },
      onErr,
    );
    const unsubDelivery = onSnapshot(
      doc(db, 'config', 'delivery'),
      (snap) => {
        setDelivery(snap.exists() ? mapDeliveryConfig(snap.data()) : null);
        setError(null);
        setLoading(false);
      },
      onErr,
    );
    const unsubAppVersion = onSnapshot(
      doc(db, 'config', 'app'),
      (snap) => {
        setAppVersion(snap.exists() ? mapAppVersionConfig(snap.data()) : null);
        setError(null);
        setLoading(false);
      },
      onErr,
    );
    return () => {
      unsubFees();
      unsubDelivery();
      unsubAppVersion();
    };
  }, []);

  return { fees, delivery, appVersion, loading, error };
}

export function useCategories() {
  const [rows, setRows] = useState<Category[]>([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    const unsub = onSnapshot(
      query(collection(db, 'categories'), limit(100)),
      (snap) => {
        const cats = snap.docs.map((d) => mapCategory(d.id, d.data()));
        cats.sort((a, b) => a.sortOrder - b.sortOrder || a.name.localeCompare(b.name));
        setRows(cats);
        setError(null);
        setLoading(false);
      },
      (e) => {
        setError(e.message);
        setLoading(false);
      },
    );
    return unsub;
  }, []);

  const map = new Map(rows.map((c) => [c.id, c.name]));
  return { rows, map, loading, error };
}

// ── Dashboard ────────────────────────────────────────────────────────────
export function useDashboard() {
  const [stats, setStats] = useState<DashboardStats | null>(null);
  const [pending, setPending] = useState<Listing[]>([]);
  const [orders, setOrders] = useState<Order[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const { map: categories } = useCategories();

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        setLoading(true);
        const monthStart = new Date();
        monthStart.setDate(1);
        monthStart.setHours(0, 0, 0, 0);
        const dayStart = new Date();
        dayStart.setHours(0, 0, 0, 0);

        const listingsCol = collection(db, 'listings');
        const ordersCol = collection(db, 'orders');
        const [pendingC, liveC, usersC, inTransitC, soldSnap, ordersSnap, bidsSnap, recentPendingSnap, recentOrdersSnap] =
          await Promise.all([
            getCountFromServer(query(listingsCol, where('status', '==', 'pending'))),
            getCountFromServer(query(listingsCol, where('status', '==', 'live'))),
            getCountFromServer(collection(db, 'users')),
            getCountFromServer(
              query(ordersCol, where('status', 'in', ['placed', 'pickup_scheduled', 'picked_up', 'in_transit'])),
            ),
            getDocs(query(listingsCol, where('status', '==', 'sold'), limit(500))),
            getDocs(query(ordersCol, limit(1000))),
            getDocs(query(collection(db, 'bids'), where('createdAt', '>=', dayStart), limit(500))),
            getDocs(query(listingsCol, where('status', '==', 'pending'), limit(50))),
            getDocs(query(ordersCol, limit(50))),
          ]);
        if (cancelled) return;

        const soldThisMonth = soldSnap.docs.filter((d) => {
          const t = tsToIso(d.data().soldAt ?? d.data().createdAt);
          return t >= monthStart.toISOString();
        }).length;

        let gmvThisMonth = 0;
        ordersSnap.forEach((d) => {
          const x = d.data();
          if (x.paymentStatus === 'SUCCESS' && tsToIso(x.paidAt ?? x.createdAt) >= monthStart.toISOString()) {
            gmvThisMonth += Number(x.amount) || 0;
          }
        });

        setStats({
          pendingReview: pendingC.data().count,
          liveListings: liveC.data().count,
          soldThisMonth,
          gmvThisMonth,
          totalUsers: usersC.data().count,
          ordersInTransit: inTransitC.data().count,
          bidsToday: bidsSnap.size,
        });

        const pend = await Promise.all(
          recentPendingSnap.docs.map(async (d) => {
            const seller = await fetchUserLite(d.data().sellerId as string);
            return mapListing(d.id, d.data(), seller, categories.get(d.data().categoryId as string) ?? '');
          }),
        );
        pend.sort(byOldest);
        setPending(pend.slice(0, 5));

        const ords = await Promise.all(recentOrdersSnap.docs.map((d) => mapOrder(d.id, d.data())));
        ords.sort(byNewest);
        setOrders(ords.slice(0, 5));

        setError(null);
      } catch (e) {
        if (!cancelled) setError(e instanceof Error ? e.message : 'Failed to load dashboard.');
      } finally {
        if (!cancelled) setLoading(false);
      }
    })();
    return () => {
      cancelled = true;
    };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, []);

  return { stats, pending, orders, loading, error };
}

// ── Order attention grouping (shared by Orders page and Dashboard) ──────
export type AttentionKind =
  | 'payment_expiring'
  | 'parcel_overdue'
  | 'shipment_failed'
  | 'dispute_open'
  | 'settlement_ready';

export const ATTENTION_LABELS: Record<AttentionKind, string> = {
  payment_expiring: 'Payment expiring',
  parcel_overdue: 'Parcel overdue',
  shipment_failed: 'Shipment failed',
  dispute_open: 'Dispute open',
  settlement_ready: 'Settlement ready',
};

/** The order fields the attention rules read. A mapped Order satisfies
 * this shape, and the dashboard builds it straight from raw docs so its
 * counts stay cheap (no per-order enrichment reads). */
export interface AttentionInput {
  status: string;
  paymentStatus: string;
  paymentDeadline?: string;
  parcelDeadline?: string;
  shipmentStatus?: string;
  disputeStatus?: string;
  settlementStatus?: string;
  deliveredAt?: string;
  createdAt?: string;
}

const HOUR_MS = 60 * 60 * 1000;

/** Which attention groups an order belongs to right now. An order can
 * sit in more than one group (for example a failed shipment with an
 * open dispute). */
export function attentionKinds(o: AttentionInput, nowMs: number = Date.now()): AttentionKind[] {
  const kinds: AttentionKind[] = [];
  if (o.paymentStatus === 'PENDING' && o.status !== 'cancelled') {
    const deadline =
      o.paymentDeadline ??
      (o.createdAt ? new Date(new Date(o.createdAt).getTime() + 24 * HOUR_MS).toISOString() : undefined);
    if (deadline && new Date(deadline).getTime() - nowMs < 6 * HOUR_MS) {
      kinds.push('payment_expiring');
    }
  }
  if (
    o.shipmentStatus === 'awaiting_parcel' &&
    o.parcelDeadline &&
    new Date(o.parcelDeadline).getTime() < nowMs
  ) {
    kinds.push('parcel_overdue');
  }
  if (o.shipmentStatus === 'failed') kinds.push('shipment_failed');
  if (o.disputeStatus === 'open') kinds.push('dispute_open');
  const legacyReady =
    o.settlementStatus == null &&
    o.status === 'delivered' &&
    o.paymentStatus === 'SUCCESS' &&
    o.disputeStatus !== 'open' &&
    !!o.deliveredAt &&
    nowMs > new Date(o.deliveredAt).getTime() + 72 * HOUR_MS;
  if (o.settlementStatus === 'eligible' || legacyReady) kinds.push('settlement_ready');
  return kinds;
}

/** When the order entered its current state: the last statusHistory
 * entry when recorded, else the closest lifecycle timestamp. */
export function orderStateSince(o: Order): string {
  const history = o.statusHistory;
  if (history && history.length > 0) {
    const last = history[history.length - 1];
    if (last.at) return last.at;
  }
  if (o.status === 'delivered') return o.deliveredAt ?? o.courierDeliveredAt ?? o.createdAt;
  if (o.paymentStatus === 'PENDING') return o.createdAt;
  return o.paidAt ?? o.createdAt;
}

export interface AttentionCounts {
  flaggedPending: number;
  paymentExpiring: number;
  parcelOverdue: number;
  shipmentFailed: number;
  disputeOpen: number;
  settlementReady: number;
  /** Distinct orders in at least one attention group. */
  attentionOrders: number;
  /** Flagged pending listings plus distinct attention orders. */
  total: number;
}

/** Dashboard attention counts. Cheap by design: two bounded reads (the
 * pending queue and recent orders), counted client-side from raw fields
 * with no per-row enrichment, matching the useDashboard pattern. */
export function useAttentionCounts() {
  const [counts, setCounts] = useState<AttentionCounts | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        setLoading(true);
        const nowMs = Date.now();
        const [pendingSnap, ordersSnap] = await Promise.all([
          getDocs(query(collection(db, 'listings'), where('status', '==', 'pending'), limit(400))),
          getDocs(query(collection(db, 'orders'), limit(400))),
        ]);
        if (cancelled) return;
        let flaggedPending = 0;
        pendingSnap.forEach((d) => {
          const flags = d.data().reviewFlags;
          if (Array.isArray(flags) && flags.length > 0) flaggedPending += 1;
        });
        const tally: Record<AttentionKind, number> = {
          payment_expiring: 0,
          parcel_overdue: 0,
          shipment_failed: 0,
          dispute_open: 0,
          settlement_ready: 0,
        };
        let attentionOrders = 0;
        ordersSnap.forEach((d) => {
          const x = d.data();
          const kinds = attentionKinds(
            {
              status: (x.status as string) ?? '',
              paymentStatus: (x.paymentStatus as string) ?? '',
              paymentDeadline: tsToIso(x.paymentDeadline) || undefined,
              parcelDeadline: tsToIso(x.parcelDeadline) || undefined,
              shipmentStatus: x.shipmentStatus as string | undefined,
              disputeStatus: x.disputeStatus as string | undefined,
              settlementStatus: x.settlementStatus as string | undefined,
              deliveredAt: tsToIso(x.deliveredAt) || undefined,
              createdAt: tsToIso(x.createdAt) || undefined,
            },
            nowMs,
          );
          if (kinds.length > 0) attentionOrders += 1;
          for (const k of kinds) tally[k] += 1;
        });
        setCounts({
          flaggedPending,
          paymentExpiring: tally.payment_expiring,
          parcelOverdue: tally.parcel_overdue,
          shipmentFailed: tally.shipment_failed,
          disputeOpen: tally.dispute_open,
          settlementReady: tally.settlement_ready,
          attentionOrders,
          total: flaggedPending + attentionOrders,
        });
        setError(null);
      } catch (e) {
        if (!cancelled) {
          setError(e instanceof Error ? e.message : 'Failed to load attention counts.');
        }
      } finally {
        if (!cancelled) setLoading(false);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [tick]);

  return { counts, loading, error, refresh: () => setTick((t) => t + 1) };
}

// ── Metrics, support, ops alerts, referrals (commit 2) ─────────────────

/** Defensive number read: anything that is not a finite number is 0. */
function num(v: unknown): number {
  return typeof v === 'number' && Number.isFinite(v) ? v : 0;
}

/** Defensive string array read: keeps string entries only. */
function strArr(v: unknown): string[] {
  return Array.isArray(v) ? v.filter((x): x is string => typeof x === 'string') : [];
}

function mapMetricsCounters(d: DocumentData): MetricsCounters {
  const byStatus: Record<string, number> = {};
  const raw = d.ordersByStatus;
  if (raw && typeof raw === 'object' && !Array.isArray(raw)) {
    for (const [k, v] of Object.entries(raw as Record<string, unknown>)) {
      byStatus[k] = num(v);
    }
  }
  return {
    listingsLive: num(d.listingsLive),
    listingsPending: num(d.listingsPending),
    offersTotal: num(d.offersTotal),
    ordersByStatus: byStatus,
    gmvPaid: num(d.gmvPaid),
    disputesTotal: num(d.disputesTotal),
    disputesOpen: num(d.disputesOpen),
    settlementsPendingTotal: num(d.settlementsPendingTotal),
    settlementsPaidTotal: num(d.settlementsPaidTotal),
    paidOrders: typeof d.paidOrders === 'number' ? num(d.paidOrders) : undefined,
    recomputedAt: tsToIso(d.recomputedAt) || undefined,
    updatedAt: tsToIso(d.updatedAt) || undefined,
  };
}

/** metricsCounters/global, real-time. counters is null until the doc
 * exists (exists false), which happens before the first recompute. */
export function useMetricsCounters() {
  const [counters, setCounters] = useState<MetricsCounters | null>(null);
  const [exists, setExists] = useState(false);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    const unsub = onSnapshot(
      doc(db, 'metricsCounters', 'global'),
      (snap) => {
        setExists(snap.exists());
        setCounters(snap.exists() ? mapMetricsCounters(snap.data()) : null);
        setError(null);
        setLoading(false);
      },
      (e) => {
        setError(e.message);
        setLoading(false);
      },
    );
    return unsub;
  }, []);

  return { counters, exists, loading, error };
}

const METRICS_30D_LIMIT = 1000;
const METRICS_WINDOW_DAYS = 30;

/** Last-30-days numbers from one bounded read: the newest 1000 orders
 * by createdAt. The window counts orders created inside the last 30
 * days; GMV sums amount over paid (SUCCESS) orders in that set;
 * disputes counts orders in the set carrying a disputeStatus. When
 * the read hits the limit and the oldest sampled order is still in
 * the window, truncated is true and the window may be incomplete. */
export function useMetrics30d() {
  const [metrics, setMetrics] = useState<Metrics30d | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        setLoading(true);
        const snap = await getDocs(
          query(collection(db, 'orders'), orderBy('createdAt', 'desc'), limit(METRICS_30D_LIMIT)),
        );
        if (cancelled) return;
        const cutoffMs = Date.now() - METRICS_WINDOW_DAYS * 24 * HOUR_MS;
        let orders = 0;
        let paidOrders = 0;
        let gmv = 0;
        let disputes = 0;
        let sampledPaidOrders = 0;
        let sampledDisputes = 0;
        let oldestMs = Number.POSITIVE_INFINITY;
        snap.forEach((d) => {
          const x = d.data();
          const createdMs = new Date(tsToIso(x.createdAt)).getTime();
          if (Number.isNaN(createdMs)) return;
          if (createdMs < oldestMs) oldestMs = createdMs;
          const isPaid = x.paymentStatus === 'SUCCESS';
          const hasDispute = typeof x.disputeStatus === 'string' && !!x.disputeStatus;
          if (isPaid) sampledPaidOrders += 1;
          if (hasDispute) sampledDisputes += 1;
          if (createdMs < cutoffMs) return;
          orders += 1;
          if (isPaid) {
            paidOrders += 1;
            gmv += num(x.amount);
          }
          if (hasDispute) disputes += 1;
        });
        setMetrics({
          windowDays: METRICS_WINDOW_DAYS,
          sampledOrders: snap.size,
          truncated: snap.size >= METRICS_30D_LIMIT && oldestMs >= cutoffMs,
          orders,
          paidOrders,
          gmv,
          disputes,
          sampledPaidOrders,
          sampledDisputes,
        });
        setError(null);
      } catch (e) {
        if (!cancelled) {
          setError(e instanceof Error ? e.message : 'Failed to load 30 day metrics.');
        }
      } finally {
        if (!cancelled) setLoading(false);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [tick]);

  return { metrics, loading, error, refresh: () => setTick((t) => t + 1) };
}

/** Payout reconciliation rows: orders whose settlement is eligible
 * (including the legacy ready rule from attentionKinds) or paid.
 * Reads the newest 1000 orders raw, filters in code, then enriches
 * only the matching rows with the seller name and the payout UPI
 * from the listing private details, the same source the Orders
 * settlement block uses. Amount is the seller payout when recorded,
 * else the order amount. */
export function useSettlementRecon() {
  const [rows, setRows] = useState<SettlementRow[]>([]);
  const [eligibleTotal, setEligibleTotal] = useState(0);
  const [paidTotal, setPaidTotal] = useState(0);
  const [truncated, setTruncated] = useState(false);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    void (async () => {
      try {
        setLoading(true);
        const snap = await getDocs(
          query(collection(db, 'orders'), orderBy('createdAt', 'desc'), limit(1000)),
        );
        if (cancelled) return;
        const nowMs = Date.now();
        const matches: Array<{ id: string; d: DocumentData; status: 'eligible' | 'paid' }> = [];
        snap.forEach((d) => {
          const x = d.data();
          if (x.settlementStatus === 'paid') {
            matches.push({ id: d.id, d: x, status: 'paid' });
            return;
          }
          const kinds = attentionKinds(
            {
              status: (x.status as string) ?? '',
              paymentStatus: (x.paymentStatus as string) ?? '',
              paymentDeadline: tsToIso(x.paymentDeadline) || undefined,
              parcelDeadline: tsToIso(x.parcelDeadline) || undefined,
              shipmentStatus: x.shipmentStatus as string | undefined,
              disputeStatus: x.disputeStatus as string | undefined,
              settlementStatus: x.settlementStatus as string | undefined,
              deliveredAt: tsToIso(x.deliveredAt) || undefined,
              createdAt: tsToIso(x.createdAt) || undefined,
            },
            nowMs,
          );
          if (kinds.includes('settlement_ready')) {
            matches.push({ id: d.id, d: x, status: 'eligible' });
          }
        });
        const mapped = await Promise.all(
          matches.map(async (m) => {
            const sellerId = (m.d.sellerId as string) ?? '';
            const listingId = (m.d.listingId as string) ?? '';
            const [seller, payoutUpi] = await Promise.all([
              fetchUserLite(sellerId),
              listingId ? fetchPayoutUpi(listingId) : Promise.resolve(null),
            ]);
            const fees = toOrderFees(m.d.fees);
            const amount = fees?.sellerPayout ?? num(m.d.sellerPayout) ?? num(m.d.amount);
            const row: SettlementRow = {
              orderId: m.id,
              sellerId,
              sellerName: seller.name,
              amount: amount > 0 ? amount : num(m.d.amount),
              upiId: payoutUpi ?? '',
              status: m.status,
              paidAt: tsToIso(m.d.settlementPaidAt) || undefined,
              utr: typeof m.d.settlementReference === 'string' ? m.d.settlementReference : undefined,
              createdAt: tsToIso(m.d.createdAt),
            };
            return row;
          }),
        );
        if (cancelled) return;
        mapped.sort((a, b) => {
          if (a.status !== b.status) return a.status === 'eligible' ? -1 : 1;
          return (b.createdAt || '').localeCompare(a.createdAt || '');
        });
        setRows(mapped);
        setEligibleTotal(mapped.filter((r) => r.status === 'eligible').reduce((s, r) => s + r.amount, 0));
        setPaidTotal(mapped.filter((r) => r.status === 'paid').reduce((s, r) => s + r.amount, 0));
        setTruncated(snap.size >= 1000);
        setError(null);
      } catch (e) {
        if (!cancelled) {
          setError(e instanceof Error ? e.message : 'Failed to load settlements.');
        }
      } finally {
        if (!cancelled) setLoading(false);
      }
    })();
    return () => {
      cancelled = true;
    };
  }, [tick]);

  return { rows, eligibleTotal, paidTotal, truncated, loading, error, refresh: () => setTick((t) => t + 1) };
}

async function mapSupportTicket(id: string, d: DocumentData): Promise<SupportTicket> {
  const uid = (d.uid as string) ?? '';
  const listingId = typeof d.listingId === 'string' && d.listingId ? d.listingId : undefined;
  const [user, listing] = await Promise.all([
    fetchUserLite(uid),
    listingId ? fetchListingLite(listingId) : Promise.resolve(null),
  ]);
  return {
    id,
    uid,
    userName: user.name,
    category: (d.category as SupportCategory) ?? 'other',
    subject: (d.subject as string) ?? '',
    status: (d.status as SupportTicketStatus) ?? 'open',
    orderId: typeof d.orderId === 'string' && d.orderId ? d.orderId : undefined,
    listingId,
    listingTitle: listing?.title,
    unreadForUser: (d.unreadForUser as boolean) ?? false,
    unreadForAdmin: (d.unreadForAdmin as boolean) ?? false,
    contentFlagged: (d.contentFlagged as boolean) ?? false,
    contentFlagCategories: Array.isArray(d.contentFlagCategories)
      ? (d.contentFlagCategories as string[])
      : undefined,
    createdAt: tsToIso(d.createdAt),
    updatedAt: tsToIso(d.updatedAt) || undefined,
    lastMessageAt: tsToIso(d.lastMessageAt) || undefined,
  };
}

const byLastMessage = (a: SupportTicket, b: SupportTicket) =>
  (b.lastMessageAt || b.updatedAt || b.createdAt || '').localeCompare(
    a.lastMessageAt || a.updatedAt || a.createdAt || '',
  );

/** Support queue for one status tab (open, answered, closed). The
 * status filter is single-field; sort and search are client-side. */
export function useSupportTickets(
  status: SupportTicketStatus,
  page: number,
  pageSize: number,
  search: string,
): Paged<SupportTicket> {
  return usePagedQuery<SupportTicket>(
    'supportTickets',
    [where('status', '==', status)],
    `support|${status}|${page}|${search}`,
    mapSupportTicket,
    {
      page,
      pageSize,
      search,
      searchIn: (t) => `${t.subject} ${t.userName} ${t.category} ${t.orderId ?? ''} ${t.id}`,
      sort: byLastMessage,
    },
  );
}

function mapSupportMessage(id: string, d: DocumentData): SupportMessage {
  const from = (d.from as string) ?? '';
  return {
    id,
    from,
    fromAdmin: from === 'admin',
    text: (d.text as string) ?? '',
    photoUrl: typeof d.photoUrl === 'string' && d.photoUrl ? d.photoUrl : undefined,
    createdAt: tsToIso(d.createdAt),
  };
}

/** One ticket thread, oldest first, real-time. Bounded at the newest
 * 200 messages by the subcollection order. */
export function useSupportMessages(ticketId: string | null) {
  const [messages, setMessages] = useState<SupportMessage[]>([]);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (!ticketId) {
      setMessages([]);
      setLoading(false);
      setError(null);
      return;
    }
    setLoading(true);
    const unsub = onSnapshot(
      query(
        collection(db, 'supportTickets', ticketId, 'messages'),
        orderBy('createdAt', 'asc'),
        limit(200),
      ),
      (snap) => {
        setMessages(snap.docs.map((d) => mapSupportMessage(d.id, d.data())));
        setError(null);
        setLoading(false);
      },
      (e) => {
        setError(e.message);
        setLoading(false);
      },
    );
    return unsub;
  }, [ticketId]);

  return { messages, loading, error };
}

function mapAdminAlert(id: string, d: DocumentData): AdminAlert {
  return {
    id,
    type: (d.type as string) ?? 'unknown',
    severity: (d.severity as string) ?? 'medium',
    refId: (d.refId as string) ?? '',
    message: (d.message as string) ?? '',
    status: (d.status as string) ?? 'open',
    dedupeKey: typeof d.dedupeKey === 'string' ? d.dedupeKey : undefined,
    createdAt: tsToIso(d.createdAt),
    acknowledgedAt: tsToIso(d.acknowledgedAt) || undefined,
  };
}

/** Ops alerts for one status tab. openCount is the open total from
 * the same bounded read (newest 200 alerts), so the dashboard strip
 * and the alerts page agree. */
export function useAdminAlerts(status: 'open' | 'acknowledged' | 'all') {
  const [rows, setRows] = useState<AdminAlert[]>([]);
  const [openCount, setOpenCount] = useState(0);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    const constraints: QueryConstraint[] =
      status === 'all' ? [] : [where('status', '==', status)];
    const unsub = onSnapshot(
      query(collection(db, 'adminAlerts'), ...constraints, limit(200)),
      (snap) => {
        if (cancelled) return;
        const mapped = snap.docs.map((d) => mapAdminAlert(d.id, d.data()));
        mapped.sort((a, b) => (b.createdAt || '').localeCompare(a.createdAt || ''));
        setRows(mapped);
        setError(null);
        setLoading(false);
      },
      (e) => {
        if (!cancelled) {
          setError(e.message);
          setLoading(false);
        }
      },
    );
    const unsubCount = onSnapshot(
      query(collection(db, 'adminAlerts'), where('status', '==', 'open'), limit(200)),
      (snap) => {
        if (!cancelled) setOpenCount(snap.size);
      },
      () => {
        /* the count is decoration; the rows listener reports errors */
      },
    );
    return () => {
      cancelled = true;
      unsub();
      unsubCount();
    };
  }, [status, tick]);

  return { rows, openCount, loading, error, refresh: () => setTick((t) => t + 1) };
}

async function mapReferralPayout(id: string, d: DocumentData): Promise<ReferralPayout> {
  const uid = (d.uid as string) ?? '';
  const user = await fetchUserLite(uid);
  return {
    id,
    uid,
    userName: user.name,
    referralId: (d.referralId as string) ?? '',
    orderId: (d.orderId as string) ?? '',
    amount: num(d.amount),
    upiId: typeof d.upiId === 'string' && d.upiId ? d.upiId : undefined,
    status: (d.status as ReferralPayout['status']) ?? 'pending_details',
    rejectReason: typeof d.rejectReason === 'string' && d.rejectReason ? d.rejectReason : undefined,
    fraudFlags: strArr(d.fraudFlags),
    createdAt: tsToIso(d.createdAt),
    readyAt: tsToIso(d.readyAt) || undefined,
    paidAt: tsToIso(d.paidAt) || undefined,
    utr: typeof d.utr === 'string' && d.utr ? d.utr : undefined,
  };
}

/** Referral payout queue for one status tab (pending_details, ready,
 * paid, rejected). Single-field status filter, client-side sort. */
export function useReferralPayouts(
  status: string,
  page: number,
  pageSize: number,
  search: string,
): Paged<ReferralPayout> {
  return usePagedQuery<ReferralPayout>(
    'referralPayouts',
    [where('status', '==', status)],
    `referralPayouts|${status}|${page}|${search}`,
    mapReferralPayout,
    {
      page,
      pageSize,
      search,
      searchIn: (p) => `${p.userName} ${p.upiId ?? ''} ${p.orderId} ${p.id} ${p.fraudFlags.join(' ')}`,
      sort: byNewest,
    },
  );
}

/** Referral payout totals from one bounded raw read (newest 1000
 * payouts, no per-row enrichment). truncated marks a full read. */
export function useReferralPayoutTotals() {
  const [totals, setTotals] = useState<ReferralPayoutTotals | null>(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [tick, setTick] = useState(0);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    const unsub = onSnapshot(
      query(collection(db, 'referralPayouts'), limit(1000)),
      (snap) => {
        if (cancelled) return;
        const t: ReferralPayoutTotals = {
          sampled: snap.size,
          truncated: snap.size >= 1000,
          paidTotal: 0,
          paidCount: 0,
          readyTotal: 0,
          readyCount: 0,
          pendingDetailsTotal: 0,
          pendingDetailsCount: 0,
          pendingTotal: 0,
          rejectedCount: 0,
          flaggedCount: 0,
        };
        snap.forEach((d) => {
          const x = d.data();
          const amount = num(x.amount);
          if (strArr(x.fraudFlags).length > 0) t.flaggedCount += 1;
          if (x.status === 'paid') {
            t.paidTotal += amount;
            t.paidCount += 1;
          } else if (x.status === 'ready') {
            t.readyTotal += amount;
            t.readyCount += 1;
          } else if (x.status === 'pending_details') {
            t.pendingDetailsTotal += amount;
            t.pendingDetailsCount += 1;
          } else if (x.status === 'rejected') {
            t.rejectedCount += 1;
          }
        });
        t.pendingTotal = t.readyTotal + t.pendingDetailsTotal;
        setTotals(t);
        setError(null);
        setLoading(false);
      },
      (e) => {
        if (!cancelled) {
          setError(e.message);
          setLoading(false);
        }
      },
    );
    return () => {
      cancelled = true;
      unsub();
    };
  }, [tick]);

  return { totals, loading, error, refresh: () => setTick((t) => t + 1) };
}

async function mapReferral(id: string, d: DocumentData): Promise<Referral> {
  const referrerUid = (d.referrerUid as string) ?? '';
  const inviteeUid = (d.inviteeUid as string) ?? '';
  const [referrer, invitee] = await Promise.all([
    fetchUserLite(referrerUid),
    fetchUserLite(inviteeUid),
  ]);
  return {
    id,
    referrerUid,
    referrerName: referrer.name,
    inviteeUid,
    inviteeName: invitee.name,
    code: (d.code as string) ?? '',
    status: (d.status as Referral['status']) ?? 'attributed',
    blockReason: typeof d.blockReason === 'string' && d.blockReason ? d.blockReason : undefined,
    qualifyingOrderId:
      typeof d.qualifyingOrderId === 'string' && d.qualifyingOrderId ? d.qualifyingOrderId : undefined,
    createdAt: tsToIso(d.createdAt),
    rewardedAt: tsToIso(d.rewardedAt) || undefined,
  };
}

/** Referral attributions, newest first. The status filter is
 * single-field; "all" reads the bounded newest set. */
export function useReferrals(
  status: string,
  page: number,
  pageSize: number,
  search: string,
): Paged<Referral> {
  const constraints: QueryConstraint[] =
    status === 'all' ? [] : [where('status', '==', status)];
  return usePagedQuery<Referral>(
    'referrals',
    constraints,
    `referrals|${status}|${page}|${search}`,
    mapReferral,
    {
      page,
      pageSize,
      search,
      searchIn: (r) =>
        `${r.referrerName} ${r.inviteeName} ${r.code} ${r.blockReason ?? ''} ${r.qualifyingOrderId ?? ''}`,
      sort: byNewest,
    },
  );
}

// ── Cloud Functions callables (exact names from trega_functions/src/index.ts) ──
const reviewListingFn = httpsCallable<{ listingId: string; decision: 'approve' | 'reject'; reason?: string }, { status: string }>(
  functions,
  'reviewListing',
);
const deleteListingFn = httpsCallable<{ listingId: string }, { deleted: boolean }>(
  functions,
  'deleteListing',
);
const sendCampaignFn = httpsCallable<CampaignInput, { recipients: number; sent: number; failed: number; skippedNoConsent: number }>(
  functions,
  'sendCampaign',
);

export interface CampaignInput {
  title: string;
  body: string;
  imageUrl?: string;
  linkType: 'none' | 'listing' | 'category';
  listingId?: string;
  categoryId?: string;
}
const setUserKycStatusFn = httpsCallable<{ uid: string; status: 'verified' | 'rejected'; note?: string }, { kycStatus: string }>(
  functions,
  'setUserKycStatus',
);
const updateOrderFulfillmentFn = httpsCallable<{ orderId: string; status?: string; trackingNote?: string }, { status: string }>(
  functions,
  'updateOrderFulfillment',
);

function callableError(e: unknown): string {
  const err = e as { code?: string; message?: string };
  if (err?.message) return err.message.replace(/^FirebaseError:\s*/, '');
  return 'Action failed.';
}

export async function approveListing(listingId: string): Promise<void> {
  try {
    await reviewListingFn({ listingId, decision: 'approve' });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

export async function rejectListing(listingId: string, reason: string): Promise<void> {
  try {
    await reviewListingFn({ listingId, decision: 'reject', reason });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

/** Permanent admin delete (listing doc + its bids + its photos). Sold
 *  listings are refused server-side because an order references them. */
export async function deleteListing(listingId: string): Promise<void> {
  try {
    await deleteListingFn({ listingId });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

/** Broadcast a custom campaign push to every user with a saved FCM
 *  token. Returns the delivery counts recorded on the campaign doc. */
export async function sendCampaign(
  input: CampaignInput,
): Promise<{ recipients: number; sent: number; failed: number; skippedNoConsent: number }> {
  try {
    const res = await sendCampaignFn(input);
    return res.data;
  } catch (e) {
    throw new Error(callableError(e));
  }
}

export async function setUserKyc(uid: string, status: 'verified' | 'rejected', note?: string): Promise<void> {
  try {
    await setUserKycStatusFn({ uid, status, note });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const banUserFn = httpsCallable<{ uid: string; reason: string }, { banned: boolean }>(
  functions,
  'banUser',
);
const unbanUserFn = httpsCallable<{ uid: string }, { banned: boolean }>(
  functions,
  'unbanUser',
);

/** Ban a user: sets users.banned, records a bannedIdentities entry from
 * the phone hash and KYC fingerprint, rejects their live listings and
 * cancels their open bids (all server-side). */
export async function banUser(uid: string, reason: string): Promise<void> {
  try {
    await banUserFn({ uid, reason });
    userCache.delete(uid);
  } catch (e) {
    throw new Error(callableError(e));
  }
}

/** Lift a ban: clears users.banned and deactivates the identity record.
 * Listings rejected at ban time stay rejected. */
export async function unbanUser(uid: string): Promise<void> {
  try {
    await unbanUserFn({ uid });
    userCache.delete(uid);
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const hideRatingFn = httpsCallable<{ ratingId: string; hidden: boolean }, { hidden: boolean }>(
  functions,
  'hideRating',
);

/** Hide or unhide a rating. Hidden ratings stay readable by admins and
 * the rater only. */
export async function setRatingHidden(ratingId: string, hidden: boolean): Promise<void> {
  try {
    await hideRatingFn({ ratingId, hidden });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

export async function updateOrder(orderId: string, status?: string, trackingNote?: string): Promise<void> {
  try {
    await updateOrderFulfillmentFn({ orderId, status, trackingNote });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const retryShipmentFn = httpsCallable<{ orderId: string }, { ok: boolean }>(
  functions,
  'retryShipment',
);

export async function retryShipment(orderId: string): Promise<void> {
  try {
    await retryShipmentFn({ orderId });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

/** Delivery report for one order, or null when none was filed. */
export async function fetchDispute(orderId: string): Promise<Dispute | null> {
  const snap = await getDoc(doc(db, 'disputes', orderId));
  if (!snap.exists()) return null;
  const d = snap.data();
  return {
    orderId,
    listingId: (d.listingId as string) ?? '',
    buyerId: (d.buyerId as string) ?? '',
    sellerId: (d.sellerId as string) ?? '',
    amount: (d.amount as number) ?? 0,
    reason: (d.reason as Dispute['reason']) ?? 'other',
    description: (d.description as string) ?? '',
    photoUrls: Array.isArray(d.photoUrls)
      ? (d.photoUrls as unknown[]).filter((u): u is string => typeof u === 'string')
      : [],
    status: (d.status as Dispute['status']) ?? 'open',
    filedAt: tsToIso(d.filedAt),
    resolvedAt: tsToIso(d.resolvedAt) || undefined,
    resolutionNote: (d.resolutionNote as string | null) ?? null,
    refundReference: d.refundReference as string | undefined,
  };
}

const resolveDisputeFn = httpsCallable<
  { orderId: string; decision: 'buyer' | 'seller'; note?: string; refundReference?: string },
  { resolved: boolean }
>(functions, 'resolveDispute');

export async function resolveDispute(
  orderId: string,
  decision: 'buyer' | 'seller',
  note?: string,
  refundReference?: string,
): Promise<void> {
  try {
    await resolveDisputeFn({ orderId, decision, note, refundReference });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const markSettlementPaidFn = httpsCallable<{ orderId: string; reference: string }, { paid: boolean }>(
  functions,
  'markSettlementPaid',
);

export async function markSettlementPaid(orderId: string, reference: string): Promise<void> {
  try {
    await markSettlementPaidFn({ orderId, reference });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const recomputeMetricsFn = httpsCallable<Record<string, never>, Record<string, unknown>>(
  functions,
  'recomputeMetrics',
);

/** Rebuilds metricsCounters/global from bounded server scans and
 * stamps recomputedAt. The dashboard picks the new counters up
 * through its snapshot listener. */
export async function recomputeMetrics(): Promise<void> {
  try {
    await recomputeMetricsFn({});
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const replySupportTicketFn = httpsCallable<
  { ticketId: string; text: string; photoUrl?: string },
  { replied: boolean }
>(functions, 'replySupportTicket');

/** Admin reply on a support ticket. The server sets the ticket to
 * answered and notifies the user (support_reply). */
export async function replySupportTicket(ticketId: string, text: string): Promise<void> {
  try {
    await replySupportTicketFn({ ticketId, text });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const closeSupportTicketFn = httpsCallable<{ ticketId: string }, { closed: boolean }>(
  functions,
  'closeSupportTicket',
);

export async function closeSupportTicket(ticketId: string): Promise<void> {
  try {
    await closeSupportTicketFn({ ticketId });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const ackAdminAlertFn = httpsCallable<{ alertId: string }, { acknowledged: boolean }>(
  functions,
  'ackAdminAlert',
);

/** Acknowledges one ops alert. The alert stays in the list under the
 * acknowledged tab; a fresh occurrence writes a new alert. */
const markSupportTicketReadFn = httpsCallable<{ ticketId: string }, { read: boolean }>(
  functions,
  'markSupportTicketRead',
);

/** Clears the admin unread flag when a ticket thread is opened.
 * Best effort: a failure only leaves the dot until the next reply. */
export async function markSupportTicketRead(ticketId: string): Promise<void> {
  try {
    await markSupportTicketReadFn({ ticketId });
  } catch {
    // Best effort only; the queue dot is not worth an error banner.
  }
}

export async function ackAdminAlert(alertId: string): Promise<void> {
  try {
    await ackAdminAlertFn({ alertId });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const markReferralPayoutPaidFn = httpsCallable<{ payoutId: string; utr: string }, { paid: boolean }>(
  functions,
  'markReferralPayoutPaid',
);

/** Records a manual UPI referral payout as paid, with the UTR from
 * the bank transfer. The money moves outside the system. */
export async function markReferralPayoutPaid(payoutId: string, utr: string): Promise<void> {
  try {
    await markReferralPayoutPaidFn({ payoutId, utr });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const rejectReferralPayoutFn = httpsCallable<{ payoutId: string; reason: string }, { rejected: boolean }>(
  functions,
  'rejectReferralPayout',
);

/** Rejects a referral payout. The reason is shown to the user. */
export async function rejectReferralPayout(payoutId: string, reason: string): Promise<void> {
  try {
    await rejectReferralPayoutFn({ payoutId, reason });
  } catch (e) {
    throw new Error(callableError(e));
  }
}

const bootstrapAdminFn = httpsCallable<Record<string, never>, { admin: boolean }>(
  functions,
  'bootstrapAdmin',
);

/** One-shot admin bootstrap: grants the `admin` custom claim to the caller,
 * but only when their verified phone number matches the
 * ADMIN_BOOTSTRAP_PHONE secret on the functions backend. */
export async function claimAdminAccess(): Promise<void> {
  try {
    await bootstrapAdminFn({});
  } catch (e) {
    throw new Error(callableError(e));
  }
}

// ── Categories (Firestore rules grant create/update/delete to admins) ────
function slugify(name: string): string {
  return name.toLowerCase().trim().replace(/[^a-z0-9]+/g, '-').replace(/^-+|-+$/g, '');
}

export async function upsertCategory(input: { id?: string; name: string; icon?: string; active: boolean; sortOrder?: number }): Promise<void> {
  const data = {
    name: input.name.trim(),
    slug: slugify(input.name),
    icon: input.icon?.trim() || null,
    active: input.active,
    sortOrder: input.sortOrder ?? 0,
  };
  if (input.id) {
    await updateDoc(doc(db, 'categories', input.id), { ...data, icon: input.icon?.trim() || null });
  } else {
    await addDoc(collection(db, 'categories'), { ...data, createdAt: serverTimestamp() });
  }
}

export async function deleteCategory(id: string): Promise<void> {
  await deleteDoc(doc(db, 'categories', id));
}
