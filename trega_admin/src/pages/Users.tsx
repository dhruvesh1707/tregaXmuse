import { useState } from 'react';
import type { FormEvent } from 'react';
import { banUser, setUserKyc, unbanUser, useBannedIdentities, useUsers } from '../lib/firestore';
import type { AdminUser, BannedIdentity } from '../api/types';
import DataTable from '../components/DataTable';
import type { Column } from '../components/DataTable';
import StatusBadge from '../components/StatusBadge';
import Modal from '../components/Modal';
import { formatDate, formatDateTime, shortHash } from '../utils/format';

const PAGE_SIZE = 20;
const TABS: Array<{ key: string; label: string }> = [
  { key: 'all', label: 'All' },
  { key: 'pending', label: 'KYC Pending' },
  { key: 'verified', label: 'Verified' },
  { key: 'rejected', label: 'Rejected' },
  { key: 'unverified', label: 'Unverified' },
  { key: 'banned', label: 'Banned' },
];

export default function Users() {
  const [kyc, setKyc] = useState('all');
  const [page, setPage] = useState(1);
  const [search, setSearch] = useState('');
  const [query, setQuery] = useState('');
  const [actingId, setActingId] = useState<string | null>(null);
  const [rejectUser, setRejectUser] = useState<AdminUser | null>(null);
  const [note, setNote] = useState('');
  const [banTarget, setBanTarget] = useState<AdminUser | null>(null);
  const [banReason, setBanReason] = useState('');
  const [banError, setBanError] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const { rows, total, loading, error, refresh } = useUsers(kyc, page, PAGE_SIZE, query);
  const bannedIds = useBannedIdentities();

  const verify = async (u: AdminUser, status: 'verified' | 'rejected', kycNote?: string) => {
    if (status === 'verified' && !confirm(`Mark ${u.name} as a verified seller?`)) return;
    setActingId(u.id);
    setActionError(null);
    try {
      await setUserKyc(u.id, status, kycNote);
      refresh();
    } catch (err) {
      setActionError(err instanceof Error ? err.message : 'Action failed.');
    } finally {
      setActingId(null);
      setRejectUser(null);
      setNote('');
    }
  };

  const rejectSubmit = (e: FormEvent) => {
    e.preventDefault();
    if (rejectUser) void verify(rejectUser, 'rejected', note.trim() || undefined);
  };

  const banSubmit = async (e: FormEvent) => {
    e.preventDefault();
    if (!banTarget) return;
    if (!banReason.trim()) {
      setBanError('A ban reason is required. It is stored on the ban record.');
      return;
    }
    setActingId(banTarget.id);
    setBanError(null);
    try {
      await banUser(banTarget.id, banReason.trim());
      setBanTarget(null);
      setBanReason('');
      refresh();
      bannedIds.refresh();
    } catch (err) {
      setBanError(err instanceof Error ? err.message : 'Ban failed.');
    } finally {
      setActingId(null);
    }
  };

  const unban = async (u: AdminUser) => {
    if (
      !confirm(
        `Unban ${u.name}? Their listings rejected at ban time stay rejected, and they can sign up and sell again.`,
      )
    ) {
      return;
    }
    setActingId(u.id);
    setActionError(null);
    try {
      await unbanUser(u.id);
      refresh();
      bannedIds.refresh();
    } catch (err) {
      setActionError(err instanceof Error ? err.message : 'Unban failed.');
    } finally {
      setActingId(null);
    }
  };

  const columns: Column<AdminUser>[] = [
    {
      key: 'user',
      header: 'User',
      render: (u) => (
        <div className="flex items-center gap-3">
          <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-trega-100 font-bold text-trega-700">
            {u.avatarUrl ? (
              <img src={u.avatarUrl} alt="" className="h-full w-full rounded-full object-cover" />
            ) : (
              u.name.charAt(0).toUpperCase()
            )}
          </div>
          <div>
            <div className="font-medium text-stone-900">
              {u.name} {u.verifiedSeller && <span className="text-emerald-600">✓</span>}
              {u.banned && (
                <span className="ml-1.5 inline-flex items-center rounded-full bg-red-100 px-2 py-0.5 text-[11px] font-semibold text-red-800 ring-1 ring-inset ring-red-200">
                  Banned
                </span>
              )}
            </div>
            <div className="text-xs text-stone-500">{u.phone ?? u.id}</div>
            {u.banned && u.banReason && (
              <div className="max-w-xs truncate text-xs text-red-600" title={u.banReason}>
                {u.banReason}
                {u.bannedAt ? ` · ${formatDate(u.bannedAt)}` : ''}
              </div>
            )}
          </div>
        </div>
      ),
    },
    { key: 'role', header: 'Role', render: (u) => <StatusBadge value={u.role} /> },
    { key: 'kyc', header: 'KYC', render: (u) => <StatusBadge value={u.kycStatus} /> },
    {
      key: 'stats',
      header: 'Rating / sales',
      render: (u) => (
        <div className="text-xs text-stone-600">
          <div>
            {u.ratingCount && u.ratingCount > 0
              ? `${(u.ratingAvg ?? 0).toFixed(1)} stars (${u.ratingCount})`
              : 'No ratings'}
          </div>
          <div className="text-stone-500">
            {u.completedSales ?? 0} sales · {u.completedPurchases ?? 0} purchases
          </div>
          {((u.blockedCount ?? 0) > 0 || (u.blockedByCount ?? 0) > 0) && (
            <div className="text-stone-500">
              Blocks {u.blockedCount ?? 0} · Blocked by {u.blockedByCount ?? 0}
            </div>
          )}
        </div>
      ),
    },
    {
      key: 'note',
      header: 'KYC note',
      render: (u) => <span className="max-w-xs truncate text-xs text-stone-500">{u.kycNote ?? '-'}</span>,
    },
    { key: 'joined', header: 'Joined', render: (u) => <span className="text-stone-600">{u.createdAt ? formatDate(u.createdAt) : '-'}</span> },
    {
      key: 'actions',
      header: 'Actions',
      render: (u) =>
        actingId === u.id ? (
          <span className="text-sm text-stone-500">Working…</span>
        ) : (
          <div className="flex flex-wrap gap-2" onClick={(e) => e.stopPropagation()}>
            {u.kycStatus !== 'verified' && (
              <button
                onClick={() => void verify(u, 'verified')}
                className="rounded-lg bg-emerald-600 px-3 py-1.5 text-xs font-semibold text-white hover:bg-emerald-700"
              >
                Verify
              </button>
            )}
            {u.kycStatus !== 'rejected' && (
              <button
                onClick={() => setRejectUser(u)}
                className="rounded-lg bg-red-100 px-3 py-1.5 text-xs font-semibold text-red-700 hover:bg-red-200"
              >
                Reject
              </button>
            )}
            {u.banned ? (
              <button
                onClick={() => void unban(u)}
                className="rounded-lg bg-stone-700 px-3 py-1.5 text-xs font-semibold text-white hover:bg-stone-800"
              >
                Unban
              </button>
            ) : (
              <button
                onClick={() => {
                  setBanTarget(u);
                  setBanReason('');
                  setBanError(null);
                }}
                className="rounded-lg bg-red-600 px-3 py-1.5 text-xs font-semibold text-white hover:bg-red-700"
              >
                Ban
              </button>
            )}
          </div>
        ),
    },
  ];

  const identityColumns: Column<BannedIdentity>[] = [
    {
      key: 'identity',
      header: 'Identity (hashes only)',
      render: (b) => (
        <div className="text-xs">
          <div>
            Phone hash: <span className="font-mono">{shortHash(b.phoneHash)}</span>
          </div>
          <div className="text-stone-500">
            KYC fingerprint: <span className="font-mono">{shortHash(b.aadhaarFingerprint)}</span>
          </div>
        </div>
      ),
    },
    {
      key: 'user',
      header: 'Original user',
      render: (b) => (
        <div className="text-xs">
          <div className="font-medium text-stone-900">{b.userName ?? 'Unknown user'}</div>
          <div className="font-mono text-stone-500">{b.uid.slice(0, 12)}…</div>
        </div>
      ),
    },
    {
      key: 'reason',
      header: 'Reason',
      render: (b) => <span className="max-w-xs text-xs text-stone-600">{b.reason ?? '-'}</span>,
    },
    {
      key: 'bannedAt',
      header: 'Banned',
      render: (b) => (
        <span className="text-xs text-stone-600">
          {b.bannedAt ? formatDateTime(b.bannedAt) : '-'}
        </span>
      ),
    },
    {
      key: 'active',
      header: 'Status',
      render: (b) => <StatusBadge value={b.active ? 'active' : 'inactive'} />,
    },
  ];

  return (
    <div className="space-y-5">
      <div>
        <h1 className="text-2xl font-bold text-stone-900">Users</h1>
        <p className="text-sm text-stone-500">
          Verify sellers, manage KYC status, and ban accounts that break the rules.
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
              setKyc(t.key);
              setPage(1);
            }}
            className={`rounded-full px-4 py-1.5 text-sm font-medium transition-colors ${
              kyc === t.key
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
          placeholder="Search name or phone…"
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
        keyOf={(u) => u.id}
        loading={loading}
        emptyMessage="No users found."
        pagination={{
          page,
          totalPages: Math.max(1, Math.ceil(total / PAGE_SIZE)),
          total,
          onPage: setPage,
        }}
      />

      <div className="space-y-3">
        <div>
          <h2 className="text-lg font-bold text-stone-900">Banned identities</h2>
          <p className="text-sm text-stone-500">
            Ban records block re-signup with the same phone or KYC identity. Only
            hashes are stored and shown here, never the raw phone or Aadhaar
            values.
          </p>
        </div>
        {bannedIds.error && (
          <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
            {bannedIds.error}
          </div>
        )}
        <DataTable
          columns={identityColumns}
          rows={bannedIds.rows}
          keyOf={(b) => b.id}
          loading={bannedIds.loading}
          emptyMessage="No banned identities recorded."
        />
      </div>

      {rejectUser && (
        <Modal title={`Reject KYC: ${rejectUser.name}`} onClose={() => setRejectUser(null)}>
          <form onSubmit={rejectSubmit} className="space-y-4">
            <textarea
              value={note}
              onChange={(e) => setNote(e.target.value)}
              rows={3}
              placeholder="Reason (optional)…"
              className="w-full rounded-lg border border-stone-300 px-3 py-2 text-sm outline-none focus:border-trega-500 focus:ring-2 focus:ring-trega-100"
            />
            <div className="flex gap-3">
              <button
                type="button"
                onClick={() => setRejectUser(null)}
                className="flex-1 rounded-lg border border-stone-300 px-4 py-2.5 text-sm font-semibold text-stone-700 hover:bg-stone-100"
              >
                Cancel
              </button>
              <button
                type="submit"
                className="flex-1 rounded-lg bg-red-600 px-4 py-2.5 text-sm font-semibold text-white hover:bg-red-700"
              >
                Confirm reject
              </button>
            </div>
          </form>
        </Modal>
      )}

      {banTarget && (
        <Modal title={`Ban user: ${banTarget.name}`} onClose={() => setBanTarget(null)}>
          <form onSubmit={banSubmit} className="space-y-4">
            <p className="text-sm text-stone-600">
              Banning blocks this phone and KYC identity from signing up again,
              rejects their live listings, and cancels their open bids. You can
              unban later, but rejected listings stay rejected.
            </p>
            {banError && (
              <div className="rounded-lg bg-red-50 px-3 py-2.5 text-sm text-red-700">
                {banError}
              </div>
            )}
            <textarea
              value={banReason}
              onChange={(e) => setBanReason(e.target.value)}
              rows={3}
              placeholder="Ban reason (required), e.g. Repeated fake listings with copied photos"
              className="w-full rounded-lg border border-stone-300 px-3 py-2 text-sm outline-none focus:border-trega-500 focus:ring-2 focus:ring-trega-100"
            />
            <div className="flex gap-3">
              <button
                type="button"
                onClick={() => setBanTarget(null)}
                className="flex-1 rounded-lg border border-stone-300 px-4 py-2.5 text-sm font-semibold text-stone-700 hover:bg-stone-100"
              >
                Cancel
              </button>
              <button
                type="submit"
                disabled={actingId === banTarget.id}
                className="flex-1 rounded-lg bg-red-600 px-4 py-2.5 text-sm font-semibold text-white hover:bg-red-700 disabled:opacity-60"
              >
                {actingId === banTarget.id ? 'Banning…' : 'Confirm ban'}
              </button>
            </div>
          </form>
        </Modal>
      )}
    </div>
  );
}
