import { useEffect, useState } from 'react';
import { Link, useSearchParams } from 'react-router-dom';
import {
  closeSupportTicket,
  markSupportTicketRead,
  replySupportTicket,
  useSupportMessages,
  useSupportTickets,
} from '../lib/firestore';
import type { SupportTicket, SupportTicketStatus } from '../api/types';
import StatusBadge from '../components/StatusBadge';
import { formatDateTime, timeAgo } from '../utils/format';

const PAGE_SIZE = 20;
const MAX_REPLY_CHARS = 2000;
const TABS: Array<{ key: SupportTicketStatus; label: string }> = [
  { key: 'open', label: 'Open' },
  { key: 'answered', label: 'Answered' },
  { key: 'closed', label: 'Closed' },
];

export default function Support() {
  const [searchParams] = useSearchParams();
  const [tab, setTab] = useState<SupportTicketStatus>('open');
  const [page, setPage] = useState(1);
  const [search, setSearch] = useState('');
  const [query, setQuery] = useState('');
  const [selected, setSelected] = useState<SupportTicket | null>(null);
  const [reply, setReply] = useState('');
  const [replyError, setReplyError] = useState<string | null>(null);
  const [sending, setSending] = useState(false);
  const [closing, setClosing] = useState(false);
  const [actionError, setActionError] = useState<string | null>(null);

  const { rows, total, loading, error, refresh } = useSupportTickets(tab, page, PAGE_SIZE, query);
  const thread = useSupportMessages(selected?.id ?? null);

  // Deep link support: /support?ticket=ID preselects the ticket once
  // it appears in the current tab list.
  const wantedId = searchParams.get('ticket');
  useEffect(() => {
    if (!wantedId || selected?.id === wantedId) return;
    const hit = rows.find((t) => t.id === wantedId);
    if (hit) setSelected(hit);
  }, [wantedId, rows, selected?.id]);

  // Opening a thread marks it read for the admin side.
  useEffect(() => {
    if (!selected?.id || !selected.unreadForAdmin) return;
    void markSupportTicketRead(selected.id);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [selected?.id]);

  // Keep the open thread header in step with the queue row (status
  // flips to answered after a reply, closed after a close).
  useEffect(() => {
    if (!selected) return;
    const fresh = rows.find((t) => t.id === selected.id);
    if (fresh && fresh !== selected) setSelected(fresh);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [rows]);

  const sendReply = async () => {
    if (!selected) return;
    const text = reply.trim();
    if (!text) {
      setReplyError('Write a reply first. An empty reply cannot be sent.');
      return;
    }
    if (text.length > MAX_REPLY_CHARS) {
      setReplyError(`Reply is too long. Keep it under ${MAX_REPLY_CHARS} characters.`);
      return;
    }
    setSending(true);
    setReplyError(null);
    setActionError(null);
    try {
      await replySupportTicket(selected.id, text);
      setReply('');
      // The server flips the ticket to answered; mirror it locally
      // because the ticket leaves the open tab list right away.
      if (selected.status === 'open') {
        setSelected({ ...selected, status: 'answered', unreadForAdmin: false });
      }
      refresh();
    } catch (err) {
      setReplyError(err instanceof Error ? err.message : 'Reply failed.');
    } finally {
      setSending(false);
    }
  };

  const closeTicket = async () => {
    if (!selected) return;
    if (!confirm(`Close ticket "${selected.subject}"? The user can open a new ticket if needed.`)) {
      return;
    }
    setClosing(true);
    setActionError(null);
    try {
      await closeSupportTicket(selected.id);
      setSelected({ ...selected, status: 'closed', unreadForAdmin: false });
      refresh();
    } catch (err) {
      setActionError(err instanceof Error ? err.message : 'Close failed.');
    } finally {
      setClosing(false);
    }
  };

  const totalPages = Math.max(1, Math.ceil(total / PAGE_SIZE));

  return (
    <div className="space-y-5">
      <div>
        <h1 className="text-2xl font-bold text-stone-900">Support</h1>
        <p className="text-sm text-stone-500">
          Tickets from users about orders, payments, listings, KYC and accounts.
          Replies go to the user as a support reply notification.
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

      <div className="grid grid-cols-1 gap-6 xl:grid-cols-[380px_1fr]">
        <div className="space-y-3">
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
              </button>
            ))}
          </div>

          <form
            onSubmit={(e) => {
              e.preventDefault();
              setPage(1);
              setQuery(search.trim());
            }}
            className="flex gap-2"
          >
            <input
              value={search}
              onChange={(e) => setSearch(e.target.value)}
              placeholder="Search subject, user or order…"
              className="w-full rounded-lg border border-stone-300 bg-white px-3 py-2 text-sm outline-none focus:border-trega-500 focus:ring-2 focus:ring-trega-100"
            />
            <button
              type="submit"
              className="rounded-lg bg-trega-600 px-4 py-2 text-sm font-semibold text-white hover:bg-trega-700"
            >
              Search
            </button>
          </form>

          <div className="overflow-hidden rounded-xl border border-stone-200 bg-white shadow-sm">
            {loading ? (
              <p className="px-4 py-10 text-center text-sm text-stone-500">Loading…</p>
            ) : rows.length === 0 ? (
              <p className="px-4 py-10 text-center text-sm text-stone-500">
                No {tab} tickets{query ? ' match the search' : ''}.
              </p>
            ) : (
              <ul className="divide-y divide-stone-100">
                {rows.map((t) => (
                  <li key={t.id}>
                    <button
                      onClick={() => {
                        setSelected(t);
                        setReplyError(null);
                      }}
                      className={`w-full px-4 py-3 text-left hover:bg-trega-50 ${
                        selected?.id === t.id ? 'bg-trega-50' : ''
                      }`}
                    >
                      <div className="flex items-center gap-2">
                        {t.unreadForAdmin && (
                          <span className="h-2 w-2 shrink-0 rounded-full bg-red-500" aria-label="Unread" />
                        )}
                        <span className="min-w-0 flex-1 truncate text-sm font-medium text-stone-900">
                          {t.subject || 'No subject'}
                        </span>
                        {t.contentFlagged && (
                          <span
                            className="inline-flex shrink-0 items-center rounded-full bg-red-100 px-2 py-0.5 text-[11px] font-semibold text-red-800 ring-1 ring-inset ring-red-200"
                            title={`Content filter: ${(t.contentFlagCategories ?? []).join(', ') || 'flagged text'}`}
                          >
                            Flagged text
                          </span>
                        )}
                        <StatusBadge value={t.category} />
                      </div>
                      <div className="mt-1 text-xs text-stone-500">
                        {t.userName} · {timeAgo(t.lastMessageAt || t.updatedAt || t.createdAt)}
                        {t.orderId ? ` · Order ${t.orderId.slice(0, 8)}` : ''}
                      </div>
                    </button>
                  </li>
                ))}
              </ul>
            )}
            {totalPages > 1 && (
              <div className="flex items-center justify-between border-t border-stone-200 bg-stone-50 px-4 py-3 text-sm">
                <span className="text-stone-500">
                  {total} tickets · Page {page} of {totalPages}
                </span>
                <div className="flex gap-2">
                  <button
                    disabled={page <= 1}
                    onClick={() => setPage(page - 1)}
                    className="rounded-lg border border-stone-300 bg-white px-3 py-1.5 font-medium text-stone-700 disabled:opacity-40 hover:bg-stone-100"
                  >
                    ← Prev
                  </button>
                  <button
                    disabled={page >= totalPages}
                    onClick={() => setPage(page + 1)}
                    className="rounded-lg border border-stone-300 bg-white px-3 py-1.5 font-medium text-stone-700 disabled:opacity-40 hover:bg-stone-100"
                  >
                    Next →
                  </button>
                </div>
              </div>
            )}
          </div>
        </div>

        <div className="rounded-xl border border-stone-200 bg-white p-5 shadow-sm">
          {!selected ? (
            <p className="py-16 text-center text-sm text-stone-500">
              Pick a ticket from the queue to read the thread and reply.
            </p>
          ) : (
            <div className="space-y-4">
              <div className="flex flex-wrap items-start justify-between gap-3">
                <div className="min-w-0">
                  <h2 className="text-base font-bold text-stone-900">
                    {selected.subject || 'No subject'}
                  </h2>
                  <div className="mt-1 flex flex-wrap items-center gap-2 text-xs text-stone-500">
                    <StatusBadge value={selected.status} />
                    <StatusBadge value={selected.category} />
                    {selected.contentFlagged && (
                      <span className="inline-flex items-center rounded-full bg-red-100 px-2 py-0.5 text-[11px] font-semibold text-red-800 ring-1 ring-inset ring-red-200">
                        Flagged text: {(selected.contentFlagCategories ?? []).join(', ') || 'content filter'}
                      </span>
                    )}
                    <span>{selected.userName}</span>
                    <span title={formatDateTime(selected.createdAt)}>
                      opened {timeAgo(selected.createdAt)}
                    </span>
                  </div>
                  <div className="mt-2 flex flex-wrap gap-3 text-sm">
                    {selected.orderId && (
                      <Link
                        to={`/orders?order=${selected.orderId}`}
                        className="font-semibold text-trega-700 underline hover:text-trega-800"
                      >
                        Order {selected.orderId.slice(0, 8)}
                      </Link>
                    )}
                    {selected.listingId && (
                      <Link
                        to={`/listings/${selected.listingId}`}
                        className="font-semibold text-trega-700 underline hover:text-trega-800"
                      >
                        {selected.listingTitle || 'Listing'}
                      </Link>
                    )}
                  </div>
                </div>
                {selected.status !== 'closed' && (
                  <button
                    onClick={() => void closeTicket()}
                    disabled={closing}
                    className="rounded-lg bg-stone-700 px-3 py-1.5 text-xs font-semibold text-white hover:bg-stone-800 disabled:opacity-60"
                  >
                    {closing ? 'Closing…' : 'Close ticket'}
                  </button>
                )}
              </div>

              {thread.error && (
                <div className="rounded-lg border border-red-200 bg-red-50 px-3 py-2.5 text-sm text-red-700">
                  {thread.error}
                </div>
              )}

              <div className="max-h-[480px] space-y-3 overflow-y-auto rounded-lg bg-stone-50 p-4">
                {thread.loading ? (
                  <p className="py-8 text-center text-sm text-stone-500">Loading thread…</p>
                ) : thread.messages.length === 0 ? (
                  <p className="py-8 text-center text-sm text-stone-500">No messages yet.</p>
                ) : (
                  thread.messages.map((m) => (
                    <div
                      key={m.id}
                      className={`flex ${m.fromAdmin ? 'justify-end' : 'justify-start'}`}
                    >
                      <div
                        className={`max-w-[80%] rounded-2xl px-4 py-3 text-sm shadow-sm ${
                          m.fromAdmin
                            ? 'bg-trega-600 text-white'
                            : 'bg-white text-stone-800 ring-1 ring-stone-200'
                        }`}
                      >
                        <div
                          className={`mb-1 text-[11px] font-semibold ${
                            m.fromAdmin ? 'text-trega-100' : 'text-stone-500'
                          }`}
                        >
                          {m.fromAdmin ? 'Trega support' : selected.userName} ·{' '}
                          <span title={formatDateTime(m.createdAt)}>{timeAgo(m.createdAt)}</span>
                        </div>
                        {m.text && <p className="whitespace-pre-wrap">{m.text}</p>}
                        {m.photoUrl && (
                          <a href={m.photoUrl} target="_blank" rel="noreferrer" className="mt-2 block">
                            <img
                              src={m.photoUrl}
                              alt="Photo attached to this message"
                              className="max-h-64 rounded-lg object-cover"
                            />
                          </a>
                        )}
                      </div>
                    </div>
                  ))
                )}
              </div>

              {selected.status === 'closed' ? (
                <p className="rounded-lg bg-stone-100 px-4 py-3 text-sm text-stone-600">
                  This ticket is closed. The user can open a new ticket from the help centre.
                </p>
              ) : (
                <div className="space-y-2">
                  <textarea
                    value={reply}
                    onChange={(e) => setReply(e.target.value)}
                    rows={4}
                    placeholder="Write a reply to the user…"
                    className="w-full rounded-lg border border-stone-300 bg-white px-3 py-2 text-sm outline-none focus:border-trega-500 focus:ring-2 focus:ring-trega-100"
                  />
                  <div className="flex flex-wrap items-center justify-between gap-2">
                    <span
                      className={`text-xs ${
                        reply.trim().length > MAX_REPLY_CHARS ? 'font-semibold text-red-600' : 'text-stone-400'
                      }`}
                    >
                      {reply.trim().length} / {MAX_REPLY_CHARS} characters
                    </span>
                    <button
                      onClick={() => void sendReply()}
                      disabled={sending}
                      className="rounded-lg bg-trega-600 px-4 py-2 text-sm font-semibold text-white hover:bg-trega-700 disabled:opacity-60"
                    >
                      {sending ? 'Sending…' : 'Send reply'}
                    </button>
                  </div>
                  {replyError && (
                    <div className="rounded-lg border border-red-200 bg-red-50 px-3 py-2.5 text-sm text-red-700">
                      {replyError}
                    </div>
                  )}
                </div>
              )}
            </div>
          )}
        </div>
      </div>
    </div>
  );
}
