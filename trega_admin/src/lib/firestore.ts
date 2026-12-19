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
  Order,
  OrderFees,
  OrderStatusHistoryEntry,
  Rating,
  Report,
  ReportReason,
  ReviewFlag,
  ReviewFlagDetail,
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
    banned: (d.banned as boolean) ?? false,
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

export async function mapReport(id: string, d: DocumentData): Promise<Report> {
  const listingId = (d.listingId as string) ?? '';
  const [listingTitle, reporter] = await Promise.all([
    fetchListingTitle(listingId),
    fetchUserLite(d.reporterId as string),
  ]);
  return {
    id,
    listingId,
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
    createdAt: tsToIso(d.createdAt),
  };
}

/** Past campaign broadcasts, newest first (written by sendCampaign). */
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

// ── Cloud Functions callables (exact names from trega_functions/src/index.ts) ──
const reviewListingFn = httpsCallable<{ listingId: string; decision: 'approve' | 'reject'; reason?: string }, { status: string }>(
  functions,
  'reviewListing',
);
const deleteListingFn = httpsCallable<{ listingId: string }, { deleted: boolean }>(
  functions,
  'deleteListing',
);
const sendCampaignFn = httpsCallable<CampaignInput, { recipients: number; sent: number; failed: number }>(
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
): Promise<{ recipients: number; sent: number; failed: number }> {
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
