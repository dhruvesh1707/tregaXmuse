import { useMemo, useState } from 'react';
import { Link } from 'react-router-dom';
import {
  markReferralPayoutPaid,
  rejectReferralPayout,
  useReferralPayoutTotals,
  useReferralPayouts,
  useReferrals,
} from '../lib/firestore';
import type { Referral, ReferralPayout } from '../api/types';
import DataTable from '../components/DataTable';
import type { Column } from '../components/DataTable';
import Modal from '../components/Modal';
import StatCard from '../components/StatCard';
import StatusBadge, { prettyStatus } from '../components/StatusBadge';
import { formatDateTime, formatINR, timeAgo } from '../utils/format';

const PAGE_SIZE = 20;
const PAYOUT_TABS: Array<{ key: string; label: string }> = [
  { key: 'ready', label: 'Ready to pay' },
  { key: 'pending_details', label: 'Pending details' },
  { key: 'paid', label: 'Paid' },
  { key: 'rejected', label: 'Rejected' },
];
const REFERRAL_TABS: Array<{ key: string; label: string }> = [
  { key: 'all', label: 'All' },
  { key: 'attributed', label: 'Attributed' },
  { key: 'ordered', label: 'Ordered' },
  { key: 'rewarded', label: 'Rewarded' },
  { key: 'blocked', label: 'Blocked' },
];

function FraudFlags({ flags }: { flags: string[] }) {
  if (flags.length === 0) return <span className="text-stone-400">none</span>;
  return (
    <span className="flex flex-wrap gap-1">
      {flags.map((f) => (
        <span
          key={f}
          className="inline-flex items-center rounded-full bg-red-100 px-2 py-0.5 text-[11px] font-semibold text-red-800 ring-1 ring-inset ring-red-200"
        >
          {prettyStatus(f)}
        </span>
      ))}
    </span>
  );
}

export default function Referrals() {
  const [tab, setTab] = useState('ready');
  const [page, setPage] = useState(1);
  const [search, setSearch] = useState('');
  const [query, setQuery] = useState('');
  const [selectedIds, setSelectedIds] = useState<Set<string>>(new Set());
  const [payTargets, setPayTargets] = useState<ReferralPayout[] | null>(null);
  const [utrById, setUtrById] = useState<Record<string, string>>({});
  const [payError, setPayError] = useState<string | null>(null);
  const [paying, setPaying] = useState(false);
  const [rejectTarget, setRejectTarget] = useState<ReferralPayout | null>(null);
  const [rejectReason, setRejectReason] = useState('');
  const [rejectError, setRejectError] = useState<string | null>(null);
  const [rejecting, setRejecting] = useState(false);
  const [actionNote, setActionNote] = useState<string | null>(null);
  const [refTab, setRefTab] = useState('all');
  const [refPage, setRefPage] = useState(1);

  const payouts = useReferralPayouts(tab, page, PAGE_SIZE, query);
  const totalsQ = useReferralPayoutTotals();
  const referrals = useReferrals(refTab, refPage, PAGE_SIZE, '');
  const totals = totalsQ.totals;

  const readyRowsOnPage = useMemo(
    () => (tab === 'ready' ? payouts.rows : []),
    [tab, payouts.rows],
  );
  const selectedRows = readyRowsOnPage.filter((r) => selectedIds.has(r.id));

  const toggleSelected = (id: string) => {
    setSelectedIds((prev) => {
      const next = new Set(prev);
      if (next.has(id)) next.delete(id);
      else next.add(id);
      return next;
    });
  };

  const openPayModal = (targets: ReferralPayout[]) => {
    if (targets.length === 0) return;
    setPayTargets(targets);
    setUtrById(Object.fromEntries(targets.map((t) => [t.id, ''])));
    setPayError(null);
    setActionNote(null);
  };

  const confirmPay = async () => {
    if (!payTargets) return;
    const missing = payTargets.filter((t) => !(utrById[t.id] ?? '').trim());
    if (missing.length > 0) {
      setPayError(
        `Enter the UTR for every payout before confirming. Missing for: ${missing
          .map((t) => t.userName)
          .join(', ')}.`,
      );
      return;
    }
    setPaying(true);
    setPayError(null);
    const failed: Array<{ payout: ReferralPayout; message: string }> = [];
    let done = 0;
    for (const t of payTargets) {
      try {
        await markReferralPayoutPaid(t.id, (utrById[t.id] ?? '').trim());
        done += 1;
      } catch (err) {
        failed.push({
          payout: t,
          message: err instanceof Error ? err.message : 'Mark paid failed.',
        });
      }
    }
    setPaying(false);
    payouts.refresh();
    totalsQ.refresh();
    if (failed.length === 0) {
      setSelectedIds(new Set());
      setPayTargets(null);
      setActionNote(
        done === 1 ? 'Payout marked paid.' : `${done} payouts marked paid.`,
      );
      return;
    }
    setSelectedIds(new Set(failed.map((f) => f.payout.id)));
    setPayTargets(failed.map((f) => f.payout));
    setPayError(
      `${done} marked paid. ${failed.length} failed: ${failed
        .map((f) => `${f.payout.userName} (${f.message})`)
        .join('; ')}. Fix the UTRs below and confirm again, or close and retry later.`,
    );
  };

  const confirmReject = async () => {
    if (!rejectTarget) return;
    const reason = rejectReason.trim();
    if (!reason) {
      setRejectError('Enter a reason. The user sees this reason, so keep it plain and fair.');
      return;
    }
    setRejecting(true);
    setRejectError(null);
    try {
      await rejectReferralPayout(rejectTarget.id, reason);
      setRejectTarget(null);
      setRejectReason('');
      setActionNote(`Payout for ${rejectTarget.userName} rejected.`);
      payouts.refresh();
      totalsQ.refresh();
    } catch (err) {
      setRejectError(err instanceof Error ? err.message : 'Reject failed.');
    } finally {
      setRejecting(false);
    }
  };

  const payoutColumns: Column<ReferralPayout>[] = [
    ...(tab === 'ready'
      ? [
          {
            key: 'select',
            header: 'Select',
            render: (p: ReferralPayout) => (
              <input
                type="checkbox"
                checked={selectedIds.has(p.id)}
                onChange={() => toggleSelected(p.id)}
                aria-label={`Select payout for ${p.userName}`}
                className="h-4 w-4 accent-trega-600"
              />
            ),
          } as Column<ReferralPayout>,
        ]
      : []),
    {
      key: 'user',
      header: 'User',
      render: (p) => (
        <div>
          <div className="text-sm font-medium text-stone-900">{p.userName}</div>
          <div className="text-[11px] text-stone-400">{p.uid.slice(0, 12)}</div>
        </div>
      ),
    },
    {
      key: 'amount',
      header: 'Amount',
      render: (p) => <span className="font-semibold text-stone-900">{formatINR(p.amount)}</span>,
    },
    {
      key: 'upi',
      header: 'UPI ID',
      render: (p) =>
        p.upiId ? (
          <span className="font-mono text-xs text-stone-800">{p.upiId}</span>
        ) : (
          <span className="text-sm text-amber-700">Not added yet</span>
        ),
    },
    {
      key: 'order',
      header: 'Order',
      render: (p) => (
        <Link
          to={`/orders?order=${p.orderId}`}
          className="text-sm font-semibold text-trega-700 underline hover:text-trega-800"
        >
          Order {p.orderId.slice(0, 8)}
        </Link>
      ),
    },
    {
      key: 'fraud',
      header: 'Fraud flags',
      render: (p) => <FraudFlags flags={p.fraudFlags} />,
    },
    {
      key: 'when',
      header: 'Created',
      render: (p) => (
        <span title={formatDateTime(p.createdAt)} className="text-stone-600">
          {timeAgo(p.createdAt)}
        </span>
      ),
    },
    {
      key: 'status',
      header: 'Status',
      render: (p) => (
        <div>
          <StatusBadge value={p.status} />
          {p.status === 'paid' && p.utr && (
            <div className="mt-0.5 text-[11px] text-stone-500">
              UTR {p.utr}
              {p.paidAt ? ` · ${formatDateTime(p.paidAt)}` : ''}
            </div>
          )}
          {p.status === 'rejected' && p.rejectReason && (
            <div className="mt-0.5 max-w-[220px] text-[11px] text-stone-500">{p.rejectReason}</div>
          )}
        </div>
      ),
    },
    {
      key: 'actions',
      header: 'Actions',
      render: (p) =>
        p.status === 'ready' ? (
          <div className="flex gap-2">
            <button
              onClick={() => openPayModal([p])}
              className="rounded-lg bg-emerald-600 px-3 py-1.5 text-xs font-semibold text-white hover:bg-emerald-700"
            >
              Mark paid
            </button>
            <button
              onClick={() => {
                setRejectTarget(p);
                setRejectReason('');
                setRejectError(null);
              }}
              className="rounded-lg bg-stone-700 px-3 py-1.5 text-xs font-semibold text-white hover:bg-stone-800"
            >
              Reject
            </button>
          </div>
        ) : p.status === 'pending_details' ? (
          <span className="text-xs text-stone-500">Waiting for UPI ID</span>
        ) : (
          <span className="text-sm text-stone-400">Done</span>
        ),
    },
  ];

  const referralColumns: Column<Referral>[] = [
    {
      key: 'referrer',
      header: 'Referrer',
      render: (r) => <span className="text-sm font-medium text-stone-900">{r.referrerName}</span>,
    },
    {
      key: 'invitee',
      header: 'Invited user',
      render: (r) => <span className="text-sm text-stone-800">{r.inviteeName}</span>,
    },
    {
      key: 'code',
      header: 'Code',
      render: (r) => <span className="font-mono text-xs text-stone-700">{r.code || 'none'}</span>,
    },
    {
      key: 'status',
      header: 'Status',
      render: (r) => (
        <div>
          <StatusBadge value={r.status} />
          {r.status === 'blocked' && r.blockReason && (
            <div className="mt-0.5 max-w-[240px] text-[11px] text-red-700">{r.blockReason}</div>
          )}
        </div>
      ),
    },
    {
      key: 'order',
      header: 'Qualifying order',
      render: (r) =>
        r.qualifyingOrderId ? (
          <Link
            to={`/orders?order=${r.qualifyingOrderId}`}
            className="text-sm font-semibold text-trega-700 underline hover:text-trega-800"
          >
            Order {r.qualifyingOrderId.slice(0, 8)}
          </Link>
        ) : (
          <span className="text-stone-400">none yet</span>
        ),
    },
    {
      key: 'when',
      header: 'Attributed',
      render: (r) => (
        <span title={formatDateTime(r.createdAt)} className="text-stone-600">
          {timeAgo(r.createdAt)}
        </span>
      ),
    },
  ];

  return (
    <div className="space-y-5">
      <div>
        <h1 className="text-2xl font-bold text-stone-900">Referrals</h1>
        <p className="text-sm text-stone-500">
          Rs 100 UPI rewards for the referrer and the invited user, earned after the
          invited user first order clears. Pay by UPI outside the system, then record
          the UTR here. UPI IDs are visible to admins only.
        </p>
      </div>

      {payouts.error && (
        <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
          {payouts.error}
        </div>
      )}
      {totalsQ.error && (
        <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
          {totalsQ.error}
        </div>
      )}
      {actionNote && (
        <div className="rounded-xl border border-emerald-200 bg-emerald-50 p-4 text-sm text-emerald-800">
          {actionNote}
        </div>
      )}

      <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 xl:grid-cols-4">
        <StatCard
          label="Paid total"
          value={totalsQ.loading || !totals ? '-' : formatINR(totals.paidTotal)}
          sub={totals ? `${totals.paidCount} payouts paid` : 'Referral rewards sent'}
          icon="₹"
          accent
        />
        <StatCard
          label="Pending total"
          value={totalsQ.loading || !totals ? '-' : formatINR(totals.pendingTotal)}
          sub={
            totals
              ? `${totals.readyCount} ready, ${totals.pendingDetailsCount} waiting for UPI ID`
              : 'Ready plus pending details'
          }
          icon="◷"
        />
        <StatCard
          label="Ready to pay"
          value={totalsQ.loading || !totals ? '-' : formatINR(totals.readyTotal)}
          sub={totals ? `${totals.readyCount} payouts with a UPI ID` : 'Can be paid now'}
          icon="✓"
        />
        <StatCard
          label="Flagged payouts"
          value={totalsQ.loading || !totals ? '-' : String(totals.flaggedCount)}
          sub={
            totals
              ? `${totals.rejectedCount} rejected so far. Check flags before paying.`
              : 'Fraud flags need a look'
          }
          icon="⚑"
        />
      </div>
      {totals?.truncated && (
        <p className="text-xs text-amber-700">
          Totals cover the newest 1000 payouts. Older payouts exist beyond this read.
        </p>
      )}

      <div className="flex flex-wrap items-center gap-2">
        {PAYOUT_TABS.map((t) => (
          <button
            key={t.key}
            onClick={() => {
              setTab(t.key);
              setPage(1);
              setSelectedIds(new Set());
            }}
            className={`rounded-full px-4 py-1.5 text-sm font-medium transition-colors ${
              tab === t.key
                ? 'bg-trega-600 text-white'
                : 'bg-white text-stone-600 ring-1 ring-stone-300 hover:bg-stone-100'
            }`}
          >
            {t.label}
          </button>
        ))}
        {tab === 'ready' && (
          <button
            onClick={() => openPayModal(selectedRows)}
            disabled={selectedRows.length === 0}
            className="ml-auto rounded-lg bg-emerald-600 px-4 py-2 text-sm font-semibold text-white hover:bg-emerald-700 disabled:opacity-50"
          >
            Mark selected paid ({selectedRows.length})
          </button>
        )}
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
          placeholder="Search user, UPI ID or order…"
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
        columns={payoutColumns}
        rows={payouts.rows}
        keyOf={(p) => p.id}
        loading={payouts.loading}
        emptyMessage="No payouts in this tab."
        pagination={{
          page,
          totalPages: Math.max(1, Math.ceil(payouts.total / PAGE_SIZE)),
          total: payouts.total,
          onPage: setPage,
        }}
      />

      <div className="space-y-3">
        <div>
          <h2 className="text-base font-bold text-stone-900">Referral attributions</h2>
          <p className="text-sm text-stone-500">
            Who invited whom, and why a referral was blocked when it was.
          </p>
        </div>
        {referrals.error && (
          <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
            {referrals.error}
          </div>
        )}
        <div className="flex flex-wrap gap-2">
          {REFERRAL_TABS.map((t) => (
            <button
              key={t.key}
              onClick={() => {
                setRefTab(t.key);
                setRefPage(1);
              }}
              className={`rounded-full px-4 py-1.5 text-sm font-medium transition-colors ${
                refTab === t.key
                  ? 'bg-trega-600 text-white'
                  : 'bg-white text-stone-600 ring-1 ring-stone-300 hover:bg-stone-100'
              }`}
            >
              {t.label}
            </button>
          ))}
        </div>
        <DataTable
          columns={referralColumns}
          rows={referrals.rows}
          keyOf={(r) => r.id}
          loading={referrals.loading}
          emptyMessage="No referrals found."
          pagination={{
            page: refPage,
            totalPages: Math.max(1, Math.ceil(referrals.total / PAGE_SIZE)),
            total: referrals.total,
            onPage: setRefPage,
          }}
        />
      </div>

      {payTargets && (
        <Modal
          title={payTargets.length === 1 ? 'Mark payout paid' : `Mark ${payTargets.length} payouts paid`}
          onClose={() => {
            if (!paying) setPayTargets(null);
          }}
        >
          <div className="space-y-4">
            <p className="text-sm text-stone-600">
              Send each UPI payment from the bank app first, then enter the UTR from
              that transfer. One UTR per payout.
            </p>
            <div className="max-h-80 space-y-3 overflow-y-auto pr-1">
              {payTargets.map((t) => (
                <div key={t.id} className="rounded-lg border border-stone-200 bg-stone-50 p-3">
                  <div className="flex flex-wrap items-center justify-between gap-2 text-sm">
                    <span className="font-medium text-stone-900">{t.userName}</span>
                    <span className="font-semibold text-stone-900">{formatINR(t.amount)}</span>
                  </div>
                  <div className="mt-0.5 font-mono text-xs text-stone-600">
                    {t.upiId ?? 'No UPI ID on record'}
                  </div>
                  {t.fraudFlags.length > 0 && (
                    <div className="mt-1.5">
                      <FraudFlags flags={t.fraudFlags} />
                    </div>
                  )}
                  <input
                    value={utrById[t.id] ?? ''}
                    onChange={(e) => setUtrById((prev) => ({ ...prev, [t.id]: e.target.value }))}
                    placeholder="UTR from the UPI transfer"
                    className="mt-2 w-full rounded-lg border border-stone-300 bg-white px-3 py-2 text-sm outline-none focus:border-trega-500 focus:ring-2 focus:ring-trega-100"
                  />
                </div>
              ))}
            </div>
            {payError && (
              <div className="rounded-lg border border-red-200 bg-red-50 px-3 py-2.5 text-sm text-red-700">
                {payError}
              </div>
            )}
            <div className="flex justify-end gap-2">
              <button
                onClick={() => setPayTargets(null)}
                disabled={paying}
                className="rounded-lg border border-stone-300 bg-white px-4 py-2 text-sm font-medium text-stone-700 hover:bg-stone-100 disabled:opacity-60"
              >
                Cancel
              </button>
              <button
                onClick={() => void confirmPay()}
                disabled={paying}
                className="rounded-lg bg-emerald-600 px-4 py-2 text-sm font-semibold text-white hover:bg-emerald-700 disabled:opacity-60"
              >
                {paying ? 'Saving…' : 'Confirm paid'}
              </button>
            </div>
          </div>
        </Modal>
      )}

      {rejectTarget && (
        <Modal
          title="Reject payout"
          onClose={() => {
            if (!rejecting) setRejectTarget(null);
          }}
        >
          <div className="space-y-4">
            <p className="text-sm text-stone-600">
              Reject the {formatINR(rejectTarget.amount)} payout for {rejectTarget.userName}.
              The reason is shown to the user.
            </p>
            {rejectTarget.fraudFlags.length > 0 && (
              <FraudFlags flags={rejectTarget.fraudFlags} />
            )}
            <textarea
              value={rejectReason}
              onChange={(e) => setRejectReason(e.target.value)}
              rows={3}
              placeholder="Reason, in plain words"
              className="w-full rounded-lg border border-stone-300 bg-white px-3 py-2 text-sm outline-none focus:border-trega-500 focus:ring-2 focus:ring-trega-100"
            />
            {rejectError && (
              <div className="rounded-lg border border-red-200 bg-red-50 px-3 py-2.5 text-sm text-red-700">
                {rejectError}
              </div>
            )}
            <div className="flex justify-end gap-2">
              <button
                onClick={() => setRejectTarget(null)}
                disabled={rejecting}
                className="rounded-lg border border-stone-300 bg-white px-4 py-2 text-sm font-medium text-stone-700 hover:bg-stone-100 disabled:opacity-60"
              >
                Cancel
              </button>
              <button
                onClick={() => void confirmReject()}
                disabled={rejecting}
                className="rounded-lg bg-stone-700 px-4 py-2 text-sm font-semibold text-white hover:bg-stone-800 disabled:opacity-60"
              >
                {rejecting ? 'Rejecting…' : 'Reject payout'}
              </button>
            </div>
          </div>
        </Modal>
      )}
    </div>
  );
}
