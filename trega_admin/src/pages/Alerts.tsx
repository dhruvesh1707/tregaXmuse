import { useState } from 'react';
import { Link } from 'react-router-dom';
import { ackAdminAlert, useAdminAlerts } from '../lib/firestore';
import type { AdminAlert } from '../api/types';
import DataTable from '../components/DataTable';
import type { Column } from '../components/DataTable';
import StatusBadge, { prettyStatus } from '../components/StatusBadge';
import { durationSince, formatDateTime } from '../utils/format';

const PAGE_SIZE = 20;
const TABS: Array<{ key: 'open' | 'acknowledged' | 'all'; label: string }> = [
  { key: 'open', label: 'Open' },
  { key: 'acknowledged', label: 'Acknowledged' },
  { key: 'all', label: 'All' },
];

/** Order-linked alert types: their refId is an order id. */
const ORDER_REF_TYPES = new Set([
  'shipment_failed',
  'payment_stuck',
  'webhook_silent',
  'dispute_ageing',
]);

export function alertRefLink(alert: AdminAlert) {
  if (!alert.refId) return null;
  if (ORDER_REF_TYPES.has(alert.type)) {
    return (
      <Link
        to={`/orders?order=${alert.refId}`}
        className="font-semibold text-trega-700 underline hover:text-trega-800"
      >
        Order {alert.refId.slice(0, 8)}
      </Link>
    );
  }
  if (alert.type === 'referral_fraud') {
    return (
      <Link to="/referrals" className="font-semibold text-trega-700 underline hover:text-trega-800">
        Referrals
      </Link>
    );
  }
  return <span className="text-stone-600">{alert.refId.slice(0, 12)}</span>;
}

export default function Alerts() {
  const [tab, setTab] = useState<'open' | 'acknowledged' | 'all'>('open');
  const [page, setPage] = useState(1);
  const [actingId, setActingId] = useState<string | null>(null);
  const [actionError, setActionError] = useState<string | null>(null);
  const { rows, openCount, loading, error, refresh } = useAdminAlerts(tab);

  const acknowledge = async (a: AdminAlert) => {
    setActingId(a.id);
    setActionError(null);
    try {
      await ackAdminAlert(a.id);
      refresh();
    } catch (err) {
      setActionError(err instanceof Error ? err.message : 'Acknowledge failed.');
    } finally {
      setActingId(null);
    }
  };

  const pageRows = rows.slice((page - 1) * PAGE_SIZE, page * PAGE_SIZE);

  const columns: Column<AdminAlert>[] = [
    {
      key: 'type',
      header: 'Type',
      render: (a) => (
        <div>
          <div className="text-sm font-medium text-stone-900">{prettyStatus(a.type)}</div>
          <div className="mt-0.5">
            <StatusBadge value={a.severity} />
          </div>
        </div>
      ),
    },
    {
      key: 'message',
      header: 'Message',
      render: (a) => <span className="block max-w-md text-sm text-stone-700">{a.message}</span>,
    },
    {
      key: 'ref',
      header: 'Reference',
      render: (a) => <span className="text-sm">{alertRefLink(a) ?? <span className="text-stone-400">none</span>}</span>,
    },
    {
      key: 'age',
      header: 'Age',
      render: (a) => (
        <span title={formatDateTime(a.createdAt)} className="whitespace-nowrap text-stone-600">
          {durationSince(a.createdAt)}
        </span>
      ),
    },
    {
      key: 'status',
      header: 'Status',
      render: (a) => (
        <div>
          <StatusBadge value={a.status} />
          {a.acknowledgedAt && (
            <div className="mt-0.5 text-[11px] text-stone-400">
              {formatDateTime(a.acknowledgedAt)}
            </div>
          )}
        </div>
      ),
    },
    {
      key: 'actions',
      header: 'Actions',
      render: (a) =>
        a.status !== 'open' ? (
          <span className="text-sm text-stone-400">Done</span>
        ) : actingId === a.id ? (
          <span className="text-sm text-stone-500">Working…</span>
        ) : (
          <button
            onClick={() => void acknowledge(a)}
            className="rounded-lg bg-trega-600 px-3 py-1.5 text-xs font-semibold text-white hover:bg-trega-700"
          >
            Acknowledge
          </button>
        ),
    },
  ];

  return (
    <div className="space-y-5">
      <div>
        <h1 className="text-2xl font-bold text-stone-900">Ops alerts</h1>
        <p className="text-sm text-stone-500">
          Written by the hourly ops sweep: failed shipments, stuck payments, silent
          payment webhooks, ageing disputes and referral fraud flags.{' '}
          {openCount > 0 ? `${openCount} open right now.` : 'Nothing open right now.'}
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
              setTab(t.key);
              setPage(1);
            }}
            className={`rounded-full px-4 py-1.5 text-sm font-medium transition-colors ${
              tab === t.key
                ? 'bg-trega-600 text-white'
                : 'bg-white text-stone-600 ring-1 ring-stone-300 hover:bg-stone-100'
            }`}
          >
            {t.label}
            {t.key === 'open' && openCount > 0 ? ` (${openCount})` : ''}
          </button>
        ))}
      </div>

      <DataTable
        columns={columns}
        rows={pageRows}
        keyOf={(a) => a.id}
        loading={loading}
        emptyMessage={tab === 'open' ? 'No open alerts. The sweep found nothing stuck.' : 'No alerts found.'}
        pagination={{
          page,
          totalPages: Math.max(1, Math.ceil(rows.length / PAGE_SIZE)),
          total: rows.length,
          onPage: setPage,
        }}
      />
      <p className="text-xs text-stone-400">
        Showing the newest 200 alerts in this tab. Acknowledging an alert closes it;
        if the problem happens again the sweep writes a fresh alert.
      </p>
    </div>
  );
}
