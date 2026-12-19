import { useState } from 'react';
import { Link } from 'react-router-dom';
import { setRatingHidden, useRatings } from '../lib/firestore';
import type { Rating } from '../api/types';
import DataTable from '../components/DataTable';
import type { Column } from '../components/DataTable';
import { formatDateTime, timeAgo } from '../utils/format';

const PAGE_SIZE = 20;
const TABS: Array<{ key: string; label: string }> = [
  { key: 'all', label: 'All' },
  { key: 'visible', label: 'Visible' },
  { key: 'hidden', label: 'Hidden' },
];

function Stars({ value }: { value: number }) {
  const full = Math.max(0, Math.min(5, Math.round(value)));
  return (
    <span className="whitespace-nowrap text-amber-500" aria-label={`${value} of 5 stars`}>
      {'★'.repeat(full)}
      <span className="text-stone-300">{'★'.repeat(5 - full)}</span>
      <span className="ml-1 text-xs font-semibold text-stone-600">{value}</span>
    </span>
  );
}

export default function Ratings() {
  const [filter, setFilter] = useState('all');
  const [page, setPage] = useState(1);
  const [search, setSearch] = useState('');
  const [query, setQuery] = useState('');
  const [actingId, setActingId] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const { rows, total, loading, error, refresh } = useRatings(filter, page, PAGE_SIZE, query);

  const toggleHidden = async (r: Rating) => {
    const next = !r.hidden;
    if (
      !confirm(
        next
          ? `Hide this rating from ${r.raterName}? It stays visible to admins and the rater.`
          : `Unhide this rating from ${r.raterName}? It becomes visible again.`,
      )
    ) {
      return;
    }
    setActingId(r.id);
    setActionError(null);
    try {
      await setRatingHidden(r.id, next);
      refresh();
    } catch (err) {
      setActionError(err instanceof Error ? err.message : 'Action failed.');
    } finally {
      setActingId(null);
    }
  };

  const columns: Column<Rating>[] = [
    {
      key: 'stars',
      header: 'Rating',
      render: (r) => (
        <div>
          <Stars value={r.stars} />
          {r.hidden && (
            <div className="mt-0.5">
              <span className="inline-flex items-center rounded-full bg-stone-200 px-2 py-0.5 text-[11px] font-semibold text-stone-700 ring-1 ring-inset ring-stone-300">
                Hidden
              </span>
            </div>
          )}
        </div>
      ),
    },
    {
      key: 'text',
      header: 'Review',
      render: (r) => (
        <span className="block max-w-sm text-sm text-stone-700">
          {r.text ? r.text : <span className="text-stone-400">No written review</span>}
        </span>
      ),
    },
    {
      key: 'parties',
      header: 'From / To',
      render: (r) => (
        <div className="text-xs">
          <div>
            <span className="font-medium text-stone-900">{r.raterName}</span>{' '}
            <span className="text-stone-500">({r.raterRole})</span>
          </div>
          <div className="text-stone-500">to {r.rateeName}</div>
        </div>
      ),
    },
    {
      key: 'order',
      header: 'Order / Listing',
      render: (r) => (
        <div className="text-xs" onClick={(e) => e.stopPropagation()}>
          <div>
            <Link
              to={`/orders?order=${r.orderId}`}
              className="font-semibold text-trega-700 underline hover:text-trega-800"
            >
              Order {r.orderId.slice(0, 8)}
            </Link>
          </div>
          <div className="max-w-[200px] truncate text-stone-500">
            <Link to={`/listings/${r.listingId}`} className="hover:underline">
              {r.listingTitle}
            </Link>
          </div>
        </div>
      ),
    },
    {
      key: 'created',
      header: 'Submitted',
      render: (r) => (
        <span title={formatDateTime(r.createdAt)} className="text-stone-600">
          {timeAgo(r.createdAt)}
        </span>
      ),
    },
    {
      key: 'actions',
      header: 'Actions',
      render: (r) =>
        actingId === r.id ? (
          <span className="text-sm text-stone-500">Working…</span>
        ) : (
          <button
            onClick={(e) => {
              e.stopPropagation();
              void toggleHidden(r);
            }}
            className={
              r.hidden
                ? 'rounded-lg bg-emerald-600 px-3 py-1.5 text-xs font-semibold text-white hover:bg-emerald-700'
                : 'rounded-lg bg-stone-700 px-3 py-1.5 text-xs font-semibold text-white hover:bg-stone-800'
            }
          >
            {r.hidden ? 'Unhide' : 'Hide'}
          </button>
        ),
    },
  ];

  return (
    <div className="space-y-5">
      <div>
        <h1 className="text-2xl font-bold text-stone-900">Ratings</h1>
        <p className="text-sm text-stone-500">
          Buyer and seller ratings from completed orders. Hide a rating when it
          breaks the rules; hidden ratings stay visible to admins and the
          person who wrote them.
        </p>
      </div>

      {error && (
        <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">{error}</div>
      )}
      {actionError && (
        <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
          {actionError}
        </div>
      )}

      <div className="flex flex-wrap gap-2">
        {TABS.map((t) => (
          <button
            key={t.key}
            onClick={() => {
              setFilter(t.key);
              setPage(1);
            }}
            className={`rounded-full px-4 py-1.5 text-sm font-medium transition-colors ${
              filter === t.key
                ? 'bg-trega-600 text-white'
                : 'bg-white text-stone-600 ring-1 ring-stone-300 hover:bg-stone-100'
            }`}
          >
            {t.label}
          </button>
        ))}
      </div>

      <form
        onSubmit={(e) => {
          e.preventDefault();
          setPage(1);
          setQuery(search.trim());
        }}
        className="flex max-w-md gap-2"
      >
        <input
          value={search}
          onChange={(e) => setSearch(e.target.value)}
          placeholder="Search rater, listing or review text…"
          className="w-full rounded-lg border border-stone-300 bg-white px-3 py-2 text-sm outline-none focus:border-trega-500 focus:ring-2 focus:ring-trega-100"
        />
        <button
          type="submit"
          className="rounded-lg bg-trega-600 px-4 py-2 text-sm font-semibold text-white hover:bg-trega-700"
        >
          Search
        </button>
      </form>

      <DataTable
        columns={columns}
        rows={rows}
        keyOf={(r) => r.id}
        loading={loading}
        emptyMessage="No ratings found."
        pagination={{
          page,
          totalPages: Math.max(1, Math.ceil(total / PAGE_SIZE)),
          total,
          onPage: setPage,
        }}
      />
    </div>
  );
}
