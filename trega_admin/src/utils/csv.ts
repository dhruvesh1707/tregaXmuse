import type { SettlementRow } from '../api/types';

/** Escapes one CSV cell. Cells with a comma, quote or newline are
 * wrapped in double quotes and inner quotes are doubled. */
export function csvCell(value: string | number | undefined | null): string {
  const s = value === undefined || value === null ? '' : String(value);
  const needsQuotes =
    s.includes(',') || s.includes('"') || s.includes('\n') || s.includes('\r');
  return needsQuotes ? '"' + s.split('"').join('""') + '"' : s;
}

/** Builds the payout reconciliation CSV: one row per eligible or paid
 * settlement. Columns: orderId, seller, amount, upiId, status,
 * paidAt, utr. paidAt and utr stay empty on eligible rows. */
export function settlementCsv(rows: SettlementRow[]): string {
  const header = ['orderId', 'seller', 'amount', 'upiId', 'status', 'paidAt', 'utr'];
  const lines = rows.map((r) =>
    [
      csvCell(r.orderId),
      csvCell(r.sellerName),
      csvCell(r.amount),
      csvCell(r.upiId),
      csvCell(r.status),
      csvCell(r.paidAt ?? ''),
      csvCell(r.utr ?? ''),
    ].join(','),
  );
  return [header.join(','), ...lines].join('\n');
}

/** Downloads CSV text as a file through a temporary Blob URL. The
 * file never leaves the browser; no upload happens. */
export function downloadCsv(filename: string, csv: string): void {
  const blob = new Blob([csv], { type: 'text/csv;charset=utf-8' });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  URL.revokeObjectURL(url);
}
