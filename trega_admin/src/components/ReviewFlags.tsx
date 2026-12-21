import type { ReactNode } from 'react';
import { Link } from 'react-router-dom';
import type { Listing, ReviewFlag } from '../api/types';
import { formatINR } from '../utils/format';

/** Shared display for the automated listing checks (reviewFlags), used by
 * the review queue and the listing detail page. Flag values and the
 * reviewFlagDetails shape come from the onListingCreate checks. */

export const FLAG_LABELS: Record<ReviewFlag, string> = {
  duplicate_photo: 'Duplicate photo',
  duplicate_serial: 'Duplicate serial',
  new_seller_high_value: 'New seller, high value',
  price_below_market: 'Price below market',
  missing_video: 'Missing video',
  content_filter: 'Content filter',
  location_unverified: 'Location unverified',
};

const FLAG_TONES: Record<ReviewFlag, string> = {
  duplicate_photo: 'bg-red-100 text-red-800 ring-red-200',
  duplicate_serial: 'bg-red-100 text-red-800 ring-red-200',
  new_seller_high_value: 'bg-amber-100 text-amber-800 ring-amber-200',
  price_below_market: 'bg-amber-100 text-amber-800 ring-amber-200',
  missing_video: 'bg-orange-100 text-orange-800 ring-orange-200',
  content_filter: 'bg-red-100 text-red-800 ring-red-200',
  location_unverified: 'bg-stone-200 text-stone-700 ring-stone-300',
};

/** Plain labels for content filter categories. */
const CONTENT_CATEGORY_LABELS: Record<string, string> = {
  profanity: 'offensive language',
  prohibited_item: 'prohibited item',
  contact_info: 'contact details',
  off_platform: 'off-platform payment',
};

export function flagLabel(flag: string): string {
  return FLAG_LABELS[flag as ReviewFlag] ?? flag.replace(/_/g, ' ');
}

export function FlagChip({ flag }: { flag: string }) {
  const tone = FLAG_TONES[flag as ReviewFlag] ?? 'bg-stone-200 text-stone-700 ring-stone-300';
  return (
    <span
      className={`inline-flex items-center rounded-full px-2 py-0.5 text-[11px] font-semibold ring-1 ring-inset ${tone}`}
    >
      {flagLabel(flag)}
    </span>
  );
}

/** Evidence line for one flag: matched listing link for duplicates,
 * category median and sample size for price flags. Returns null when
 * the server recorded no details for the flag. */
function FlagDetailLine({ listing, flag }: { listing: Listing; flag: string }) {
  const detail = listing.reviewFlagDetails?.[flag];
  if (!detail) return null;
  const parts: ReactNode[] = [];
  if (detail.matchedListingId) {
    parts.push(
      <span key="match">
        matched{' '}
        <Link
          to={`/listings/${detail.matchedListingId}`}
          onClick={(e) => e.stopPropagation()}
          className="font-semibold text-trega-700 underline hover:text-trega-800"
        >
          listing {detail.matchedListingId.slice(0, 8)}
        </Link>
      </span>,
    );
  }
  if (typeof detail.distance === 'number') {
    parts.push(<span key="dist">photo distance {detail.distance} of 64 bits</span>);
  }
  if (typeof detail.median === 'number') {
    const pct =
      detail.median > 0 ? Math.round((listing.price / detail.median) * 100) : null;
    parts.push(
      <span key="median">
        category median {formatINR(detail.median)}
        {typeof detail.sampleSize === 'number'
          ? ` from ${detail.sampleSize} listings`
          : ''}
        {pct !== null ? `, this price is ${pct}% of median` : ''}
      </span>,
    );
  }
  if (flag === 'content_filter' && detail.categories?.length) {
    const cats = detail.categories
      .map((c) => CONTENT_CATEGORY_LABELS[c] ?? c.replace(/_/g, ' '))
      .join(', ');
    const fields = detail.fields
      ? Object.keys(detail.fields).join(', ')
      : '';
    parts.push(
      <span key="content">
        matched {cats}
        {fields ? ` in ${fields}` : ''}
        {typeof detail.matchCount === 'number'
          ? ` (${detail.matchCount} ${detail.matchCount === 1 ? 'match' : 'matches'})`
          : ''}
        . Read the listing text for the exact wording
      </span>,
    );
  }
  if (parts.length === 0) return null;
  return (
    <span className="text-xs text-stone-600">
      {parts.map((p, i) => (
        <span key={i}>
          {i > 0 ? ' · ' : ''}
          {p}
        </span>
      ))}
    </span>
  );
}

/** Flag chips for a listing. In compact mode (table cells) chips wrap
 * with a one-line detail summary; in detail mode each flag gets its own
 * row with its evidence. */
export default function ReviewFlags({
  listing,
  compact = false,
}: {
  listing: Listing;
  compact?: boolean;
}) {
  const flags = listing.reviewFlags ?? [];
  if (flags.length === 0) {
    return compact ? (
      <span className="text-xs text-stone-400">No flags</span>
    ) : (
      <p className="text-sm text-stone-500">
        No automated flags on this listing. It reached review without server
        flags, for example a listing created before automated checks shipped.
      </p>
    );
  }
  if (compact) {
    return (
      <div className="space-y-1">
        <div className="flex max-w-[220px] flex-wrap gap-1">
          {flags.map((f) => (
            <FlagChip key={f} flag={f} />
          ))}
        </div>
        {flags.map((f) => (
          <div key={f}>
            <FlagDetailLine listing={listing} flag={f} />
          </div>
        ))}
      </div>
    );
  }
  return (
    <ul className="space-y-2">
      {flags.map((f) => (
        <li key={f} className="flex flex-wrap items-center gap-2">
          <FlagChip flag={f} />
          <FlagDetailLine listing={listing} flag={f} />
        </li>
      ))}
    </ul>
  );
}

/** GPS location state: verified (GPS fix), unverified (manual entry) or
 * unknown on legacy listings that predate location capture. */
export function LocationBadge({ listing }: { listing: Listing }) {
  if (listing.locationVerified === true) {
    return (
      <span className="inline-flex items-center rounded-full bg-emerald-100 px-2 py-0.5 text-[11px] font-semibold text-emerald-800 ring-1 ring-inset ring-emerald-200">
        Location verified (GPS)
      </span>
    );
  }
  if (listing.locationVerified === false) {
    return (
      <span className="inline-flex items-center rounded-full bg-amber-100 px-2 py-0.5 text-[11px] font-semibold text-amber-800 ring-1 ring-inset ring-amber-200">
        Location not verified
      </span>
    );
  }
  return (
    <span className="inline-flex items-center rounded-full bg-stone-200 px-2 py-0.5 text-[11px] font-semibold text-stone-700 ring-1 ring-inset ring-stone-300">
      Location unknown
    </span>
  );
}

/** Masked serial line. Only the last 4 characters are ever shown; the
 * full serial stays in the private details doc. */
export function SerialLine({ listing }: { listing: Listing }) {
  if (!listing.serialMasked) {
    return <span className="text-xs text-stone-400">Serial: not provided</span>;
  }
  return (
    <span className="text-xs text-stone-600">
      Serial: <span className="font-mono font-semibold">{listing.serialMasked}</span>
    </span>
  );
}

/** Seller rating and sales summary, e.g. "4.8 stars (12) · 9 sales". */
export function SellerStatsLine({
  ratingAvg,
  ratingCount,
  completedSales,
}: {
  ratingAvg?: number;
  ratingCount?: number;
  completedSales?: number;
}) {
  const parts: string[] = [];
  if (ratingCount && ratingCount > 0) {
    parts.push(`${(ratingAvg ?? 0).toFixed(1)} stars (${ratingCount})`);
  } else {
    parts.push('No ratings yet');
  }
  parts.push(`${completedSales ?? 0} completed sales`);
  return <span>{parts.join(' · ')}</span>;
}
