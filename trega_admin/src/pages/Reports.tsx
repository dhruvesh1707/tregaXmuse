import { useState } from 'react';
import { Link } from 'react-router-dom';
import { banUser, rejectListing, setRatingHidden, useReports } from '../lib/firestore';
import type { Report } from '../api/types';
import DataTable from '../components/DataTable';
import type { Column } from '../components/DataTable';
import StatusBadge from '../components/StatusBadge';
import { formatDateTime, timeAgo } from '../utils/format';

const PAGE_SIZE = 20;

const TARGET_LABELS: Record<Report['targetType'], string> = {
  listing: 'Listing',
  rating: 'Rating',
  user: 'User',
};

/** User-submitted reports for listings, ratings, and user profiles.
 *  Reports themselves are write-protected (firestore.rules denies
 *  update/delete, even for admins), so there is no dismiss action:
 *  moderation happens on the target. The terms commit to action
 *  within 24 hours, so this queue is worked daily. */
export default function Reports() {
  const [page, setPage] = useState(1);
  const { rows, total, loading, error, refresh } = useReports(page, PAGE_SIZE);
  const [actingId, setActingId] = useState<string | null>(null);

  const takeDown = async (r: Report) => {
    const reason = `Removed after user report: ${r.reason}`;
    if (
      !window.confirm(
        `Take down "${r.targetLabel}"?\n\nThe listing will be rejected and hidden from the app.\nReason: ${reason}`,
      )
    ) {
      return;
    }
    setActingId(r.id);
    try {
      await rejectListing(r.targetId, reason);
      refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : 'Take-down failed.');
    } finally {
      setActingId(null);
    }
  };

  const hideRating = async (r: Report) => {
    if (
      !window.confirm(
        `Hide this rating?\n\n"${r.targetLabel}"\n\nHidden ratings disappear from the app and from the user's average.`,
      )
    ) {
      return;
    }
    setActingId(r.id);
    try {
      await setRatingHidden(r.targetId, true);
      refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : 'Hide rating failed.');
    } finally {
      setActingId(null);
    }
  };

  const banTargetUser = async (r: Report) => {
    if (!r.targetUserId) return;
    const who = r.targetUserName || 'this user';
    const reason = window.prompt(
      `Ban ${who}?\n\nReport: ${r.reason} on ${TARGET_LABELS[r.targetType].toLowerCase()} "${r.targetLabel}".\n\nEnter the ban reason (stored on the ban record):`,
      `Banned after user report: ${r.reason}`,
    );
    if (reason === null) return;
    if (!reason.trim()) {
      alert('A ban reason is required.');
      return;
    }
    setActingId(r.id);
    try {
      await banUser(r.targetUserId, reason.trim());
      refresh();
    } catch (err) {
      alert(err instanceof Error ? err.message : 'Ban failed.');
    } finally {
      setActingId(null);
    }
  };

  const columns: Column<Report>[] = [
    {
      key: 'target',
      header: 'Reported',
      render: (r) => (
        <div className="max-w-xs">
          <div className="mb-1">
            <StatusBadge value={TARGET_LABELS[r.targetType]} />
          </div>
          {r.targetType === 'listing' ? (
            <Link
              to={`/listings/${r.targetId}`}
              title={r.targetId}
              className="block truncate font-medium text-trega-600 hover:underline"
            >
              {r.targetLabel}
            </Link>
          ) : (
            <span className="block truncate font-medium text-stone-900" title={r.targetId}>
              {r.targetLabel}
            </span>
          )}
          {r.targetUserName && r.targetType !== 'user' && (
            <div className="truncate text-xs text-stone-500">by {r.targetUserName}</div>
          )}
        </div>
      ),
    },
    { key: 'reason', header: 'Reason', render: (r) => <StatusBadge value={r.reason} /> },
    {
      key: 'reporter',
      header: 'Reporter',
      render: (r) => <span>{r.reporterName}</span>,
    },
    {
      key: 'date',
      header: 'Reported',
      render: (r) => (
        <span title={formatDateTime(r.createdAt)} className="text-stone-600">
          {timeAgo(r.createdAt)}
        </span>
      ),
    },
    {
      key: 'action',
      header: 'Action',
      render: (r) => (
        <div className="flex flex-wrap gap-2">
          {r.targetType === 'listing' && (
            <button
              onClick={() => void takeDown(r)}
              disabled={actingId !== null}
              className="rounded-lg bg-red-600 px-3 py-1.5 text-xs font-semibold text-white transition-colors hover:bg-red-700 disabled:opacity-50"
            >
              {actingId === r.id ? 'Taking down...' : 'Take down'}
            </button>
          )}
          {r.targetType === 'rating' && (
            <button
              onClick={() => void hideRating(r)}
              disabled={actingId !== null}
              className="rounded-lg bg-red-600 px-3 py-1.5 text-xs font-semibold text-white transition-colors hover:bg-red-700 disabled:opacity-50"
            >
              {actingId === r.id ? 'Hiding...' : 'Hide rating'}
            </button>
          )}
          {r.targetUserId && (
            <button
              onClick={() => void banTargetUser(r)}
              disabled={actingId !== null}
              className="rounded-lg bg-stone-900 px-3 py-1.5 text-xs font-semibold text-white transition-colors hover:bg-stone-700 disabled:opacity-50"
            >
              {actingId === r.id
                ? 'Banning...'
                : r.targetType === 'user'
                  ? 'Ban user'
                  : r.targetType === 'listing'
                    ? 'Ban seller'
                    : 'Ban author'}
            </button>
          )}
        </div>
      ),
    },
  ];

  return (
    <div className="space-y-5">
      <div>
        <h1 className="text-2xl font-bold text-stone-900">Reports</h1>
        <p className="text-sm text-stone-500">
          Listings, ratings, and users flagged by the community. Reports cannot be
          dismissed or deleted from this panel, if a report has no merit, take no
          action. The terms promise action within 24 hours, so work this queue daily.
        </p>
      </div>

      {error && (
        <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">{error}</div>
      )}

      <DataTable
        columns={columns}
        rows={rows}
        keyOf={(r) => r.id}
        loading={loading}
        emptyMessage="No reports."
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
