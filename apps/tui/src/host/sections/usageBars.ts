const HOUR_MS = 3_600_000;
const DAY_MS = 24 * HOUR_MS;
const HEIGHTS = "▁▂▃▄▅▆▇█";

/** The window the bars are drawn over, as a usage read asks for it. */
interface BarsWindow {
  readonly days: number;
  readonly sinceDay: string;
  readonly sinceTime?: string;
  readonly untilTime?: string;
}

/**
 * What a window's buckets come to in even steps from its first to its last: hours for the
 * past 24 hours, else days, or three days each past 30 days so the line fits a pane. Null
 * when an hourly window's buckets do not say their hour.
 */
export function usageSteps(
  window: BarsWindow,
  buckets: ReadonlyArray<{ readonly day: string; readonly hourStart?: string | undefined }>,
  amounts: ReadonlyArray<number>,
): { readonly label: string; readonly values: number[] } | null {
  const hourly = window.days === 1;
  if (hourly && buckets.some((bucket) => bucket.hourStart === undefined)) return null;
  const every = window.days > 30 ? 3 : 1;
  const step = hourly ? HOUR_MS : every * DAY_MS;
  const from = hourly
    ? Math.floor(Date.parse(window.sinceTime!) / HOUR_MS) * HOUR_MS
    : Date.parse(window.sinceDay);
  const count = hourly
    ? Math.ceil((Date.parse(window.untilTime!) - from) / HOUR_MS)
    : Math.ceil(window.days / every);
  const values = Array.from({ length: count }, () => 0);
  buckets.forEach((bucket, index) => {
    const at = Math.floor((Date.parse(bucket.hourStart ?? bucket.day) - from) / step);
    if (at >= 0 && at < count) values[at]! += amounts[index]!;
  });
  return { label: hourly ? "By hour" : every === 1 ? "By day" : `Every ${every} days`, values };
}

/** One character per value, its height against the largest; a dot is a step without any. */
export function bars(values: ReadonlyArray<number>): string {
  const most = Math.max(...values);
  return values
    .map((value) =>
      value > 0 ? HEIGHTS[Math.min(HEIGHTS.length - 1, Math.floor((value / most) * 8))]! : "·",
    )
    .join("");
}
