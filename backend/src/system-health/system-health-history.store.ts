import { Injectable } from '@nestjs/common';
import { parseStrictUtcTimestamp } from './system-health-indicators.util';
import {
  validateAndNormalizeEventRecord,
  validateAndNormalizeTrendSeries,
} from './system-health-sanitizer.util';
import {
  SYSTEM_HEALTH_DEFAULT_RETENTION_DAYS,
  SYSTEM_HEALTH_MAX_OPEN_EVENTS,
  SYSTEM_HEALTH_MAX_RESOLVED_EVENTS,
  SYSTEM_HEALTH_MAX_TOTAL_TREND_POINTS,
  SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES,
  SYSTEM_HEALTH_MAX_TREND_SERIES,
  type HistoryStoreState,
  type SystemHealthEventRecord,
  type SystemHealthHistoryCapacityInfo,
  type SystemHealthHistoryStore,
  type SystemHealthTrendSeriesRecord,
} from './system-health.types';
import type {
  EventPriorityFilter,
  EventStatusFilter,
  TrendRange,
} from './dto/system-health-query.dto';

export const RANGE_TO_MS: Record<TrendRange, number> = {
  '1h': 60 * 60 * 1000,
  '6h': 6 * 60 * 60 * 1000,
  '24h': 24 * 60 * 60 * 1000,
  '7d': 7 * 24 * 60 * 60 * 1000,
};

export const PRIORITY_RANK: Record<string, number> = {
  P1: 0,
  P2: 1,
  INFO: 2,
};

export const MS_PER_DAY = 24 * 60 * 60 * 1000;

export function deduplicateAndCapEvents(
  rawRecords: SystemHealthEventRecord[],
  evaluationNowMs: number,
  retentionDays: number,
): {
  events: SystemHealthEventRecord[];
  capacityInfo: SystemHealthHistoryCapacityInfo;
} {
  const cutoffMs = evaluationNowMs - retentionDays * MS_PER_DAY;
  let corruptRecordCount = 0;
  const openByFingerprint = new Map<string, SystemHealthEventRecord>();
  const resolved: SystemHealthEventRecord[] = [];

  for (const raw of rawRecords) {
    const normalized = validateAndNormalizeEventRecord(raw, evaluationNowMs);
    if (!normalized) {
      corruptRecordCount += 1;
      continue;
    }

    if (normalized.state === 'OPEN') {
      const existing = openByFingerprint.get(normalized.fingerprint);
      if (!existing) {
        openByFingerprint.set(normalized.fingerprint, normalized);
      } else {
        // Deduplicate by fingerprint: preserve earliest firstDetectedAtUtc & highest priority.
        // validateAndNormalizeEventRecord guarantees firstDetectedAtUtc, priority, and repeatCount >= 0.
        const existingFirst = existing.firstDetectedAtUtc as string;
        const nextFirst = normalized.firstDetectedAtUtc as string;
        const keepFirst =
          existingFirst <= nextFirst ? existingFirst : nextFirst;
        const winning =
          PRIORITY_RANK[normalized.priority] < PRIORITY_RANK[existing.priority]
            ? normalized
            : existing;
        const latestMeasured =
          (normalized.measuredAtUtc ?? '') >= (existing.measuredAtUtc ?? '')
            ? normalized
            : existing;

        openByFingerprint.set(normalized.fingerprint, {
          ...winning,
          firstDetectedAtUtc: keepFirst,
          incidentStartedAtUtc:
            existing.incidentStartedAtUtc ?? normalized.incidentStartedAtUtc,
          measuredAtUtc: latestMeasured.measuredAtUtc,
          receivedAtUtc: latestMeasured.receivedAtUtc,
          validUntilUtc: latestMeasured.validUntilUtc,
          metricValue: latestMeasured.metricValue,
          repeatCount:
            Math.max(1, existing.repeatCount) +
            Math.max(1, normalized.repeatCount),
        });
      }
    } else {
      const parsed = parseStrictUtcTimestamp(
        normalized.detectedAtUtc,
        evaluationNowMs,
      );
      if (parsed.ok && parsed.ms >= cutoffMs) {
        resolved.push(normalized);
      }
    }
  }

  // Prioritize ALL OPEN incidents before RESOLVED; NEVER silently drop P1!
  const allOpen = Array.from(openByFingerprint.values()).sort((a, b) => {
    const pDiff = PRIORITY_RANK[a.priority] - PRIORITY_RANK[b.priority];
    if (pDiff !== 0) return pDiff;
    return b.detectedAtUtc.localeCompare(a.detectedAtUtc);
  });

  const p1Open = allOpen.filter((e) => e.priority === 'P1');
  const nonP1Open = allOpen.filter((e) => e.priority !== 'P1');
  let keptOpen: SystemHealthEventRecord[];
  let capacityOverflow = false;

  if (allOpen.length <= SYSTEM_HEALTH_MAX_OPEN_EVENTS) {
    keptOpen = allOpen;
  } else {
    capacityOverflow = true;
    // Keep ALL P1 events unconditionally; cap P2/INFO in remaining budget.
    const remaining = Math.max(
      0,
      SYSTEM_HEALTH_MAX_OPEN_EVENTS - p1Open.length,
    );
    keptOpen = [...p1Open, ...nonP1Open.slice(0, remaining)];
  }

  resolved.sort((a, b) => b.detectedAtUtc.localeCompare(a.detectedAtUtc));
  const droppedResolvedCount = Math.max(
    0,
    resolved.length - SYSTEM_HEALTH_MAX_RESOLVED_EVENTS,
  );
  const keptResolved = resolved.slice(0, SYSTEM_HEALTH_MAX_RESOLVED_EVENTS);

  return {
    events: [...keptOpen, ...keptResolved],
    capacityInfo: {
      openCount: keptOpen.length,
      resolvedCount: keptResolved.length,
      droppedResolvedCount,
      capacityOverflow,
      corruptRecordCount,
    },
  };
}

/**
 * Isolated in-memory event & trend store — strictly separate from the summary cache
 * and completely decoupled from PostgreSQL/Prisma business tables (zero migration in PR-2).
 */
@Injectable()
export class InMemorySystemHealthHistoryStore implements SystemHealthHistoryStore {
  protected readonly retentionDays = SYSTEM_HEALTH_DEFAULT_RETENTION_DAYS;
  protected events: SystemHealthEventRecord[] = [];
  protected seriesMap = new Map<string, SystemHealthTrendSeriesRecord>();
  protected integrityState: HistoryStoreState = 'OK';

  seedEventsForIsolatedUse(records: SystemHealthEventRecord[]): void {
    this.events = Array.isArray(records) ? [...records] : [];
  }

  seedSeriesForIsolatedUse(series: SystemHealthTrendSeriesRecord[]): void {
    this.seriesMap.clear();
    if (!Array.isArray(series)) return;
    for (const entry of series) {
      if (entry && typeof entry.logicalId === 'string') {
        this.seriesMap.set(entry.logicalId, {
          ...entry,
          points: Array.isArray(entry.points) ? [...entry.points] : [],
        });
      }
    }
  }

  async getOpenEvents(
    evaluationNowMs: number,
  ): Promise<SystemHealthEventRecord[]> {
    const { events } = deduplicateAndCapEvents(
      this.events,
      evaluationNowMs,
      this.retentionDays,
    );
    return events.filter((e) => e.state === 'OPEN');
  }

  async getEvents(
    query: {
      page: number;
      limit: number;
      status: EventStatusFilter;
      priority?: EventPriorityFilter;
    },
    evaluationNowMs: number,
  ): Promise<{
    items: SystemHealthEventRecord[];
    totalItems: number;
    retentionDays: number;
    integrityState: HistoryStoreState;
    capacityInfo: SystemHealthHistoryCapacityInfo;
  }> {
    const { events, capacityInfo } = deduplicateAndCapEvents(
      this.events,
      evaluationNowMs,
      this.retentionDays,
    );

    const filtered = events.filter((e) => {
      if (query.status !== 'ALL' && e.state !== query.status) return false;
      if (query.priority && e.priority !== query.priority) return false;
      return true;
    });

    const totalItems = filtered.length;
    const start = (query.page - 1) * query.limit;
    const items = filtered.slice(start, start + query.limit);

    return {
      items,
      totalItems,
      retentionDays: this.retentionDays,
      integrityState:
        capacityInfo.corruptRecordCount > 0
          ? 'INVALID_DATA'
          : this.integrityState,
      capacityInfo,
    };
  }

  async getTrends(
    range: TrendRange,
    evaluationNowMs: number,
  ): Promise<{
    series: SystemHealthTrendSeriesRecord[];
    availableFromUtc: string | null;
    availableToUtc: string | null;
    retentionDays: number;
    integrityState: HistoryStoreState;
    capacityInfo: SystemHealthHistoryCapacityInfo;
  }> {
    const windowMs = RANGE_TO_MS[range] ?? RANGE_TO_MS['24h'];
    const retentionCutoffMs = evaluationNowMs - this.retentionDays * MS_PER_DAY;
    const fromMs = Math.max(evaluationNowMs - windowMs, retentionCutoffMs);

    const rawList = Array.from(this.seriesMap.values());
    const droppedTrendSeriesCount = Math.max(
      0,
      rawList.length - SYSTEM_HEALTH_MAX_TREND_SERIES,
    );
    const boundedRaw = rawList.slice(0, SYSTEM_HEALTH_MAX_TREND_SERIES);

    let minMs: number | null = null;
    let maxMs: number | null = null;
    let corruptPointCount = 0;
    let totalTrendPoints = 0;
    let droppedTrendPointsCount = 0;
    const resultSeries: SystemHealthTrendSeriesRecord[] = [];

    for (const rawEntry of boundedRaw) {
      const normalized = validateAndNormalizeTrendSeries(
        rawEntry,
        evaluationNowMs,
        fromMs,
      );
      corruptPointCount += normalized.corruptPointCount;
      if (!normalized.series) continue;

      let points = normalized.series.points;
      if (points.length > SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES) {
        droppedTrendPointsCount +=
          points.length - SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES;
        points = points.slice(-SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES);
      }

      const remainingGlobal = Math.max(
        0,
        SYSTEM_HEALTH_MAX_TOTAL_TREND_POINTS - totalTrendPoints,
      );
      if (points.length > remainingGlobal) {
        droppedTrendPointsCount += points.length - remainingGlobal;
        points = remainingGlobal === 0 ? [] : points.slice(-remainingGlobal);
      }
      if (points.length === 0) continue;
      totalTrendPoints += points.length;

      for (const pt of points) {
        const parsed = parseStrictUtcTimestamp(
          pt.measuredAtUtc,
          evaluationNowMs,
        );
        if (parsed.ok) {
          if (minMs === null || parsed.ms < minMs) minMs = parsed.ms;
          if (maxMs === null || parsed.ms > maxMs) maxMs = parsed.ms;
        }
      }

      resultSeries.push({
        ...normalized.series,
        points,
      });
    }

    return {
      series: resultSeries,
      availableFromUtc: minMs !== null ? new Date(minMs).toISOString() : null,
      availableToUtc: maxMs !== null ? new Date(maxMs).toISOString() : null,
      retentionDays: this.retentionDays,
      integrityState:
        corruptPointCount > 0 ? 'INVALID_DATA' : this.integrityState,
      capacityInfo: {
        openCount: 0,
        resolvedCount: 0,
        droppedResolvedCount: 0,
        capacityOverflow:
          droppedTrendSeriesCount > 0 || droppedTrendPointsCount > 0,
        corruptRecordCount: corruptPointCount,
        trendSeriesCount: resultSeries.length,
        totalTrendPoints,
        droppedTrendSeriesCount,
        droppedTrendPointsCount,
      },
    };
  }
}
