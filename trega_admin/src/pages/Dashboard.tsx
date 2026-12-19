import { useState } from 'react';
import { Link } from 'react-router-dom';
import {
  ackAdminAlert,
  recomputeMetrics,
  useAdminAlerts,
  useAttentionCounts,
  useDashboard,
  useMetrics30d,
  useMetricsCounters,
  useSettlementRecon,
} from '../lib/firestore';
import type { SettlementRow } from '../api/types';
import DataTable from '../components/DataTable';
import type { Column } from '../components/DataTable';
import { FlagChip } from '../components/ReviewFlags';
import StatCard from '../components/StatCard';
import StatusBadge, { prettyStatus } from '../components/StatusBadge';
import { alertRefLink } from './Alerts';
import { downloadCsv, settlementCsv } from '../utils/csv';
import { durationSince, formatDateTime, formatINR, timeAgo } from '../utils/format';

function pct(numerator: number, denominator: number): string {
  if (denominator <= 0) return 'n/a';
  return `${((numerator / denominator) * 100).toFixed(1)}%`;
}

export default function Dashboard() {
  const { stats, pending, orders, loading, error } = useDashboard();
  const attention = useAttentionCounts();
  const ac = attention.counts;
  const alerts = useAdminAlerts('open');
  const metricsQ = useMetricsCounters();
  const metrics30 = useMetrics30d();
  const recon = useSettlementRecon();
  const [ackingId, setAckingId] = useState<string | null>(null);
  const [alertError, setAlertError] = useState<string | null>(null);
  const [recomputing, setRecomputing] = useState(false);
  const [recomputeError, setRecomputeError] = useState<string | null>(null);
  const [recomputeNote, setRecomputeNote] = useState<string | null>(null);

  const counters = metricsQ.counters;
  const m30 = metrics30.metrics;
  // All-time dispute rate: maintained counters when the paid orders
  // counter exists, else the bounded orders read when it covers
  // every order, else not available (the 30 day rate still shows).
  const paidOrdersCounter = counters?.paidOrders;
  const disputeRateAllTime =
    counters && paidOrdersCounter !== undefined
      ? {
          value: pct(counters.disputesTotal, paidOrdersCounter),
          sub: `${counters.disputesTotal} disputes on ${paidOrdersCounter} paid orders, maintained counters`,
        }
      : m30 && m30.sampledOrders < 1000
        ? {
            value: pct(m30.sampledDisputes, m30.sampledPaidOrders),
            sub: `${m30.sampledDisputes} disputes on ${m30.sampledPaidOrders} paid orders, bounded read of all orders`,
          }
        : {
            value: 'n/a',
            sub: 'Paid orders counter not maintained yet. See the 30 day rate below.',
          };

  const acknowledge = async (alertId: string) => {
    setAckingId(alertId);
    setAlertError(null);
    try {
      await ackAdminAlert(alertId);
      alerts.refresh();
    } catch (err) {
      setAlertError(err instanceof Error ? err.message : 'Acknowledge failed.');
    } finally {
      setAckingId(null);
    }
  };

  const runRecompute = async () => {
    setRecomputing(true);
    setRecomputeError(null);
    setRecomputeNote(null);
    try {
      await recomputeMetrics();
      setRecomputeNote('Counters recomputed. The numbers above refresh on their own.');
    } catch (err) {
      setRecomputeError(err instanceof Error ? err.message : 'Recompute failed.');
    } finally {
      setRecomputing(false);
    }
  };

  const downloadReconCsv = () => {
    const stamp = new Date().toISOString().slice(0, 10);
    downloadCsv(`trega-settlements-${stamp}.csv`, settlementCsv(recon.rows));
  };

  const reconColumns: Column<SettlementRow>[] = [
    {
      key: 'seller',
      header: 'Seller',
      render: (r) => (
        <div>
          <div className="text-sm font-medium text-stone-900">{r.sellerName}</div>
          <div className="text-[11px] text-stone-400">{r.sellerId.slice(0, 12)}</div>
        </div>
      ),
    },
    {
      key: 'order',
      header: 'Order',
      render: (r) => (
        <Link
          to={`/orders?order=${r.orderId}`}
          className="text-sm font-semibold text-trega-700 underline hover:text-trega-800"
        >
          Order {r.orderId.slice(0, 8)}
        </Link>
      ),
    },
    {
      key: 'amount',
      header: 'Amount',
      render: (r) => <span className="font-semibold text-stone-900">{formatINR(r.amount)}</span>,
    },
    {
      key: 'upi',
      header: 'UPI ID',
      render: (r) =>
        r.upiId ? (
          <span className="font-mono text-xs text-stone-800">{r.upiId}</span>
        ) : (
          <span className="text-sm text-amber-700">Not saved by the seller</span>
        ),
    },
    {
      key: 'status',
      header: 'Status',
      render: (r) => <StatusBadge value={r.status} />,
    },
    {
      key: 'paid',
      header: 'Paid at',
      render: (r) =>
        r.paidAt ? (
          <span title={formatDateTime(r.paidAt)} className="text-stone-600">
            {timeAgo(r.paidAt)}
          </span>
        ) : (
          <span className="text-stone-400">not paid yet</span>
        ),
    },
    {
      key: 'utr',
      header: 'UTR',
      render: (r) =>
        r.utr ? (
          <span className="font-mono text-xs text-stone-800">{r.utr}</span>
        ) : (
          <span className="text-stone-400">none</span>
        ),
    },
  ];

  const attentionItems: Array<{
    label: string;
    count: number | undefined;
    to: string;
    tone: string;
  }> = [
    {
      label: 'Flagged listings',
      count: ac?.flaggedPending,
      to: '/review',
      tone: 'bg-red-100 text-red-800 ring-red-200',
    },
    {
      label: 'Payment expiring',
      count: ac?.paymentExpiring,
      to: '/orders?attention=payment_expiring',
      tone: 'bg-red-100 text-red-800 ring-red-200',
    },
    {
      label: 'Shipment failed',
      count: ac?.shipmentFailed,
      to: '/orders?attention=shipment_failed',
      tone: 'bg-red-100 text-red-800 ring-red-200',
    },
    {
      label: 'Parcel overdue',
      count: ac?.parcelOverdue,
      to: '/orders?attention=parcel_overdue',
      tone: 'bg-amber-100 text-amber-800 ring-amber-200',
    },
    {
      label: 'Disputes open',
      count: ac?.disputeOpen,
      to: '/orders?attention=dispute_open',
      tone: 'bg-orange-100 text-orange-800 ring-orange-200',
    },
    {
      label: 'Settlement ready',
      count: ac?.settlementReady,
      to: '/orders?attention=settlement_ready',
      tone: 'bg-emerald-100 text-emerald-800 ring-emerald-200',
    },
  ];

  if (error) {
    return (
      <div className="rounded-xl border border-red-200 bg-red-50 p-6 text-sm text-red-700">
        <p className="font-semibold">Could not load dashboard data.</p>
        <p className="mt-1">{error}</p>
        <p className="mt-2 text-xs">
          Check that your <code>.env</code> has the Firebase web config (see README) and that
          Firestore rules are deployed.
        </p>
      </div>
    );
  }

  return (
    <div className="space-y-6">
      <div>
        <h1 className="text-2xl font-bold text-stone-900">Dashboard</h1>
        <p className="text-sm text-stone-500">Marketplace health at a glance</p>
      </div>

      <div className="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h2 className="text-base font-bold text-stone-900">
            Needs attention{' '}
            <span
              className={`ml-1 inline-flex items-center rounded-full px-2.5 py-0.5 text-sm font-bold ring-1 ring-inset ${
                ac && ac.total > 0
                  ? 'bg-red-100 text-red-800 ring-red-200'
                  : 'bg-emerald-100 text-emerald-800 ring-emerald-200'
              }`}
            >
              {attention.loading || !ac ? '…' : ac.total}
            </span>
          </h2>
          <button
            onClick={attention.refresh}
            className="text-sm font-medium text-trega-600 hover:underline"
          >
            Refresh
          </button>
        </div>
        {attention.error ? (
          <p className="mt-2 text-sm text-red-700">{attention.error}</p>
        ) : ac && ac.total === 0 ? (
          <p className="mt-2 text-sm text-stone-500">
            All clear. No flagged listings or orders need action right now.
          </p>
        ) : (
          <div className="mt-3 flex flex-wrap gap-2">
            {attentionItems
              .filter((item) => (item.count ?? 0) > 0)
              .map((item) => (
                <Link
                  key={item.label}
                  to={item.to}
                  className={`inline-flex items-center gap-1.5 rounded-full px-3 py-1.5 text-sm font-semibold ring-1 ring-inset hover:opacity-80 ${item.tone}`}
                >
                  {item.label}
                  <span className="rounded-full bg-white/70 px-1.5 py-0.5 text-xs font-bold">
                    {item.count}
                  </span>
                </Link>
              ))}
            {attention.loading && (
              <span className="text-sm text-stone-500">Counting…</span>
            )}
          </div>
        )}
        <p className="mt-2 text-xs text-stone-400">
          Flagged listings waiting in review, plus orders with expiring
          payments, failed shipments, overdue parcels, open disputes, or
          settlements ready to pay. Tap a count to open the filtered view.
        </p>
      </div>

      <div className="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <h2 className="text-base font-bold text-stone-900">
            Ops alerts{' '}
            <span
              className={`ml-1 inline-flex items-center rounded-full px-2.5 py-0.5 text-sm font-bold ring-1 ring-inset ${
                alerts.openCount > 0
                  ? 'bg-red-100 text-red-800 ring-red-200'
                  : 'bg-emerald-100 text-emerald-800 ring-emerald-200'
              }`}
            >
              {alerts.loading ? '…' : alerts.openCount}
            </span>
          </h2>
          <Link to="/alerts" className="text-sm font-medium text-trega-600 hover:underline">
            View all alerts →
          </Link>
        </div>
        {alerts.error ? (
          <p className="mt-2 text-sm text-red-700">{alerts.error}</p>
        ) : alerts.loading ? (
          <p className="mt-2 text-sm text-stone-500">Loading alerts…</p>
        ) : alerts.rows.length === 0 ? (
          <p className="mt-2 text-sm text-stone-500">
            No open alerts. The hourly ops sweep found nothing stuck.
          </p>
        ) : (
          <ul className="mt-3 divide-y divide-stone-100">
            {alerts.rows.slice(0, 5).map((a) => (
              <li key={a.id} className="flex flex-wrap items-center gap-3 py-3">
                <StatusBadge value={a.severity} />
                <div className="min-w-0 flex-1">
                  <div className="text-sm font-medium text-stone-900">
                    {prettyStatus(a.type)}
                    <span className="ml-2 text-xs font-normal text-stone-500">
                      {durationSince(a.createdAt)} old
                    </span>
                  </div>
                  <div className="truncate text-sm text-stone-600">{a.message}</div>
                </div>
                <span className="text-sm">{alertRefLink(a)}</span>
                <button
                  onClick={() => void acknowledge(a.id)}
                  disabled={ackingId === a.id}
                  className="rounded-lg bg-trega-600 px-3 py-1.5 text-xs font-semibold text-white hover:bg-trega-700 disabled:opacity-60"
                >
                  {ackingId === a.id ? 'Working…' : 'Acknowledge'}
                </button>
              </li>
            ))}
          </ul>
        )}
        {alertError && <p className="mt-2 text-sm text-red-700">{alertError}</p>}
        <p className="mt-2 text-xs text-stone-400">
          Latest five open alerts from the hourly sweep. Acknowledge here or open the
          alerts page for the full list.
        </p>
      </div>

      <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 xl:grid-cols-4">
        <StatCard
          label="Pending review"
          value={loading || !stats ? '-' : String(stats.pendingReview)}
          sub="Listings waiting for approval"
          icon="✓"
          accent
        />
        <StatCard
          label="Live listings"
          value={loading || !stats ? '-' : String(stats.liveListings)}
          sub="Currently visible in the app"
          icon="▤"
        />
        <StatCard
          label="Sold this month"
          value={loading || !stats ? '-' : String(stats.soldThisMonth)}
          sub="Completed sales"
          icon="◈"
        />
        <StatCard
          label="GMV this month"
          value={loading || !stats ? '-' : formatINR(stats.gmvThisMonth)}
          sub="Paid orders (Cashfree)"
          icon="₹"
        />
        <StatCard
          label="Total users"
          value={loading || !stats ? '-' : String(stats.totalUsers)}
          sub="Buyers + sellers"
          icon="◉"
        />
        <StatCard
          label="Orders in transit"
          value={loading || !stats ? '-' : String(stats.ordersInTransit)}
          sub="Pickup / delivery in progress"
          icon="▣"
        />
        <StatCard
          label="Bids today"
          value={loading || !stats ? '-' : String(stats.bidsToday)}
          sub="Bids & offers placed today"
          icon="◈"
        />
      </div>

      <div className="space-y-4">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div>
            <h2 className="text-base font-bold text-stone-900">Metrics</h2>
            <p className="text-sm text-stone-500">
              All time, maintained counters.
              {counters?.recomputedAt
                ? ` Recomputed ${formatDateTime(counters.recomputedAt)}.`
                : ' Not recomputed yet.'}
            </p>
          </div>
          <button
            onClick={() => void runRecompute()}
            disabled={recomputing}
            className="rounded-lg bg-trega-600 px-4 py-2 text-sm font-semibold text-white hover:bg-trega-700 disabled:opacity-60"
          >
            {recomputing ? 'Recomputing…' : 'Recompute'}
          </button>
        </div>
        {metricsQ.error && (
          <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
            {metricsQ.error}
          </div>
        )}
        {recomputeError && (
          <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
            {recomputeError}
          </div>
        )}
        {recomputeNote && (
          <div className="rounded-xl border border-emerald-200 bg-emerald-50 p-4 text-sm text-emerald-800">
            {recomputeNote}
          </div>
        )}
        {!metricsQ.loading && !metricsQ.exists && !metricsQ.error && (
          <div className="rounded-xl border border-amber-200 bg-amber-50 p-4 text-sm text-amber-800">
            No counters document yet. Run Recompute once to build it from the current
            data; after that the counters update as orders, listings and disputes move.
          </div>
        )}
        <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 xl:grid-cols-4">
          <StatCard
            label="Listings live"
            value={metricsQ.loading || !counters ? '-' : String(counters.listingsLive)}
            sub="All time, maintained counters"
            icon="▤"
          />
          <StatCard
            label="Listings pending"
            value={metricsQ.loading || !counters ? '-' : String(counters.listingsPending)}
            sub="All time, maintained counters"
            icon="◷"
          />
          <StatCard
            label="Offers total"
            value={metricsQ.loading || !counters ? '-' : String(counters.offersTotal)}
            sub="All time, maintained counters"
            icon="◈"
          />
          <StatCard
            label="GMV paid"
            value={metricsQ.loading || !counters ? '-' : formatINR(counters.gmvPaid)}
            sub="Paid orders, all time, maintained counters"
            icon="₹"
            accent
          />
          <StatCard
            label="Disputes"
            value={metricsQ.loading || !counters ? '-' : String(counters.disputesTotal)}
            sub={counters ? `${counters.disputesOpen} open right now` : 'All time, maintained counters'}
            icon="⚑"
          />
          <StatCard
            label="Dispute rate"
            value={metricsQ.loading && metrics30.loading ? '-' : disputeRateAllTime.value}
            sub={disputeRateAllTime.sub}
            icon="%"
          />
          <StatCard
            label="Settlements pending"
            value={metricsQ.loading || !counters ? '-' : formatINR(counters.settlementsPendingTotal)}
            sub="Owed to sellers, maintained counters"
            icon="◷"
          />
          <StatCard
            label="Settlements paid"
            value={metricsQ.loading || !counters ? '-' : formatINR(counters.settlementsPaidTotal)}
            sub="Sent to sellers, maintained counters"
            icon="✓"
          />
        </div>
        {counters && Object.keys(counters.ordersByStatus).length > 0 && (
          <div className="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
            <h3 className="text-sm font-bold text-stone-900">Orders by status</h3>
            <p className="mt-0.5 text-xs text-stone-400">All time, maintained counters.</p>
            <div className="mt-3 flex flex-wrap gap-2">
              {Object.entries(counters.ordersByStatus)
                .sort((a, b) => b[1] - a[1])
                .map(([status, count]) => (
                  <span
                    key={status}
                    className="inline-flex items-center gap-1.5 rounded-full bg-stone-100 px-3 py-1.5 text-sm font-semibold text-stone-700 ring-1 ring-inset ring-stone-200"
                  >
                    {prettyStatus(status)}
                    <span className="rounded-full bg-white px-1.5 py-0.5 text-xs font-bold">
                      {count}
                    </span>
                  </span>
                ))}
            </div>
          </div>
        )}
      </div>

      <div className="space-y-4">
        <div>
          <h2 className="text-base font-bold text-stone-900">Last 30 days</h2>
          <p className="text-sm text-stone-500">
            Orders created in the last 30 days, from a bounded read of the newest 1000
            orders.
            {m30?.truncated
              ? ' The read filled up inside the window, so older orders in the window may be missing.'
              : ''}
          </p>
        </div>
        {metrics30.error && (
          <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
            {metrics30.error}
          </div>
        )}
        <div className="grid grid-cols-1 gap-4 sm:grid-cols-2 xl:grid-cols-4">
          <StatCard
            label="Orders, 30 days"
            value={metrics30.loading || !m30 ? '-' : String(m30.orders)}
            sub={m30 ? `${m30.paidOrders} of them paid` : 'Last 30 days, bounded read'}
            icon="▣"
          />
          <StatCard
            label="GMV, 30 days"
            value={metrics30.loading || !m30 ? '-' : formatINR(m30.gmv)}
            sub="Paid orders created in the last 30 days"
            icon="₹"
          />
          <StatCard
            label="Disputes, 30 days"
            value={metrics30.loading || !m30 ? '-' : String(m30.disputes)}
            sub="Orders in the window with a dispute"
            icon="⚑"
          />
          <StatCard
            label="Dispute rate, 30 days"
            value={metrics30.loading || !m30 ? '-' : pct(m30.disputes, m30.paidOrders)}
            sub={
              m30
                ? `${m30.disputes} disputes on ${m30.paidOrders} paid orders in the window`
                : 'Last 30 days, bounded read'
            }
            icon="%"
          />
        </div>
      </div>

      <div className="space-y-4">
        <div className="flex flex-wrap items-center justify-between gap-2">
          <div>
            <h2 className="text-base font-bold text-stone-900">Payout reconciliation</h2>
            <p className="text-sm text-stone-500">
              Settlements eligible or paid, newest orders first.
              {recon.rows.length > 0
                ? ` Eligible ${formatINR(recon.eligibleTotal)}, paid ${formatINR(recon.paidTotal)}.`
                : ''}
              {recon.truncated ? ' Covers the newest 1000 orders.' : ''}
            </p>
          </div>
          <button
            onClick={downloadReconCsv}
            disabled={recon.loading || recon.rows.length === 0}
            className="rounded-lg bg-trega-600 px-4 py-2 text-sm font-semibold text-white hover:bg-trega-700 disabled:opacity-50"
          >
            Download CSV
          </button>
        </div>
        {recon.error && (
          <div className="rounded-xl border border-red-200 bg-red-50 p-4 text-sm text-red-700">
            {recon.error}
          </div>
        )}
        <DataTable
          columns={reconColumns}
          rows={recon.rows}
          keyOf={(r) => r.orderId}
          loading={recon.loading}
          emptyMessage="No eligible or paid settlements yet."
        />
        <p className="text-xs text-stone-400">
          CSV columns: orderId, seller, amount, upiId, status, paidAt, utr. Amount is
          the seller payout. Pay from the Orders page, then the row moves to paid here.
        </p>
      </div>

      <div className="grid grid-cols-1 gap-6 xl:grid-cols-2">
        <div className="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
          <div className="mb-4 flex items-center justify-between">
            <h2 className="text-base font-bold text-stone-900">Awaiting review</h2>
            <Link to="/review" className="text-sm font-medium text-trega-600 hover:underline">
              View queue →
            </Link>
          </div>
          {loading ? (
            <p className="py-6 text-center text-sm text-stone-500">Loading…</p>
          ) : pending.length === 0 ? (
            <p className="py-6 text-center text-sm text-stone-500">Queue is clear. 🎉</p>
          ) : (
            <ul className="divide-y divide-stone-100">
              {pending.map((l) => (
                <li key={l.id}>
                  <Link
                    to={`/review/${l.id}`}
                    className="flex items-center gap-3 py-3 hover:bg-trega-50 rounded-lg px-2"
                  >
                    <div className="h-12 w-12 shrink-0 overflow-hidden rounded-lg bg-stone-200">
                      {l.photos[0] && (
                        <img src={l.photos[0]} alt="" className="h-full w-full object-cover" />
                      )}
                    </div>
                    <div className="min-w-0 flex-1">
                      <div className="truncate text-sm font-medium text-stone-900">{l.title}</div>
                      <div className="text-xs text-stone-500">
                        {l.seller.name} · {timeAgo(l.submittedAt || l.createdAt)}
                      </div>
                      {l.reviewFlags && l.reviewFlags.length > 0 && (
                        <div className="mt-1 flex flex-wrap gap-1">
                          {l.reviewFlags.map((f) => (
                            <FlagChip key={f} flag={f} />
                          ))}
                        </div>
                      )}
                    </div>
                    <div className="text-sm font-semibold text-trega-700">{formatINR(l.price)}</div>
                  </Link>
                </li>
              ))}
            </ul>
          )}
        </div>

        <div className="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
          <div className="mb-4 flex items-center justify-between">
            <h2 className="text-base font-bold text-stone-900">Recent orders</h2>
            <Link to="/orders" className="text-sm font-medium text-trega-600 hover:underline">
              View all →
            </Link>
          </div>
          {loading ? (
            <p className="py-6 text-center text-sm text-stone-500">Loading…</p>
          ) : orders.length === 0 ? (
            <p className="py-6 text-center text-sm text-stone-500">No orders yet.</p>
          ) : (
            <ul className="divide-y divide-stone-100">
              {orders.map((o) => (
                <li key={o.id} className="flex items-center gap-3 py-3">
                  <div className="min-w-0 flex-1">
                    <div className="truncate text-sm font-medium text-stone-900">
                      {o.listingTitle}
                    </div>
                    <div className="text-xs text-stone-500">
                      {o.buyerName} → {formatINR(o.amount)} · {timeAgo(o.createdAt)}
                    </div>
                  </div>
                  <StatusBadge value={o.status} />
                </li>
              ))}
            </ul>
          )}
        </div>
      </div>
    </div>
  );
}
