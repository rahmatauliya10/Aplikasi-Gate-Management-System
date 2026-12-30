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
  type SystemHealthTrendPointRecord,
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
  const resolvedByFingerprint = new Map<string, SystemHealthEventRecord>();

  for (const raw of rawRecords) {
    const normalized = validateAndNormalizeEventRecord(raw, evaluationNowMs);
    if (!normalized) {
      corruptRecordCount += 1;
      continue;
    }

    const fp = normalized.fingerprint;
    if (normalized.state === 'OPEN') {
      const existingResolved = resolvedByFingerprint.get(fp);
      // If a newer/equal RESOLVED already closed this fingerprint, do not re-open it.
      if (
        existingResolved &&
        existingResolved.detectedAtUtc >= normalized.detectedAtUtc
      ) {
        continue;
      }
      if (existingResolved) {
        resolvedByFingerprint.delete(fp);
      }

      const existing = openByFingerprint.get(fp);
      if (!existing) {
        openByFingerprint.set(fp, normalized);
      } else {
        // Deduplicate by fingerprint: preserve earliest firstDetectedAtUtc & highest priority.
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
        const latestDetected =
          normalized.detectedAtUtc >= existing.detectedAtUtc
            ? normalized.detectedAtUtc
            : existing.detectedAtUtc;

        openByFingerprint.set(fp, {
          ...winning,
          firstDetectedAtUtc: keepFirst,
          incidentStartedAtUtc:
            existing.incidentStartedAtUtc ?? normalized.incidentStartedAtUtc,
          detectedAtUtc: latestDetected,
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
      const existingOpen = openByFingerprint.get(fp);
      if (
        existingOpen &&
        normalized.detectedAtUtc >= existingOpen.detectedAtUtc
      ) {
        // Transition OPEN -> RESOLVED: remove OPEN and preserve earliest firstDetectedAtUtc
        openByFingerprint.delete(fp);
        const keepFirst =
          (existingOpen.firstDetectedAtUtc as string) <=
          (normalized.firstDetectedAtUtc as string)
            ? (existingOpen.firstDetectedAtUtc as string)
            : (normalized.firstDetectedAtUtc as string);
        resolvedByFingerprint.set(fp, {
          ...normalized,
          firstDetectedAtUtc: keepFirst,
          incidentStartedAtUtc:
            existingOpen.incidentStartedAtUtc ??
            normalized.incidentStartedAtUtc,
          repeatCount: Math.max(
            existingOpen.repeatCount,
            normalized.repeatCount,
          ),
        });
      } else if (!existingOpen) {
        const prevResolved = resolvedByFingerprint.get(fp);
        if (
          !prevResolved ||
          normalized.detectedAtUtc >= prevResolved.detectedAtUtc
        ) {
          resolvedByFingerprint.set(fp, {
            ...normalized,
            firstDetectedAtUtc: prevResolved
              ? (prevResolved.firstDetectedAtUtc as string) <=
                (normalized.firstDetectedAtUtc as string)
                ? prevResolved.firstDetectedAtUtc
                : normalized.firstDetectedAtUtc
              : normalized.firstDetectedAtUtc,
            repeatCount: prevResolved
              ? Math.max(prevResolved.repeatCount, normalized.repeatCount)
              : normalized.repeatCount,
          });
        }
      }
    }
  }

  const resolved: SystemHealthEventRecord[] = [];
  for (const item of resolvedByFingerprint.values()) {
    const parsed = parseStrictUtcTimestamp(item.detectedAtUtc, evaluationNowMs);
    if (parsed.ok && parsed.ms >= cutoffMs) {
      resolved.push(item);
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
  protected diskCorruptRecordCount = 0;
  protected lastOpenEventsCorruptCount = 0;

  getIntegrityState(): HistoryStoreState {
    return this.resolveIntegrityState(
      this.lastOpenEventsCorruptCount + this.diskCorruptRecordCount,
    );
  }

  getLastReadCorruptCount(): number {
    return this.lastOpenEventsCorruptCount + this.diskCorruptRecordCount;
  }

  protected resolveIntegrityState(
    totalCorruptCount: number,
  ): HistoryStoreState {
    if (this.integrityState === 'CORRUPT_STATE') {
      return 'CORRUPT_STATE';
    }
    if (totalCorruptCount > 0) {
      return 'INVALID_DATA';
    }
    return this.integrityState;
  }

  recordEvent(
    rawEvent: SystemHealthEventRecord,
    evaluationNowMs: number,
  ): SystemHealthEventRecord | null {
    const normalized = validateAndNormalizeEventRecord(
      rawEvent,
      evaluationNowMs,
    );
    if (!normalized) return null;

    const { events, capacityInfo } = deduplicateAndCapEvents(
      [...this.events, normalized],
      evaluationNowMs,
      this.retentionDays,
    );
    this.events = events;
    if (capacityInfo.corruptRecordCount > 0) {
      this.diskCorruptRecordCount += capacityInfo.corruptRecordCount;
      if (this.integrityState !== 'CORRUPT_STATE') {
        this.integrityState = 'INVALID_DATA';
      }
    }
    return (
      this.events.find(
        (e) =>
          e.fingerprint === normalized.fingerprint &&
          e.state === normalized.state,
      ) ?? normalized
    );
  }

  seedEventsForIsolatedUse(records: SystemHealthEventRecord[]): void {
    this.events = Array.isArray(records) ? [...records] : [];
    this.lastOpenEventsCorruptCount = 0;
  }

  recordTrendPoint(
    seriesMeta: Omit<SystemHealthTrendSeriesRecord, 'points'>,
    point: SystemHealthTrendPointRecord,
    evaluationNowMs: number,
  ): void {
    if (!seriesMeta || typeof seriesMeta.logicalId !== 'string') return;
    const cutoffMs = evaluationNowMs - this.retentionDays * MS_PER_DAY;
    const existing = this.seriesMap.get(seriesMeta.logicalId);
    const nextPoints = existing ? [...existing.points, point] : [point];
    const bounded = nextPoints
      .filter((pt) => {
        const parsed = parseStrictUtcTimestamp(
          pt.measuredAtUtc,
          evaluationNowMs,
        );
        return parsed.ok && parsed.ms >= cutoffMs;
      })
      .slice(-SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES);
    this.seriesMap.set(seriesMeta.logicalId, {
      ...seriesMeta,
      points: bounded,
    });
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
    const { events, capacityInfo } = deduplicateAndCapEvents(
      this.events,
      evaluationNowMs,
      this.retentionDays,
    );
    this.lastOpenEventsCorruptCount = capacityInfo.corruptRecordCount;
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
    const totalCorruptCount =
      capacityInfo.corruptRecordCount + this.diskCorruptRecordCount;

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
      integrityState: this.resolveIntegrityState(totalCorruptCount),
      capacityInfo: {
        ...capacityInfo,
        corruptRecordCount: totalCorruptCount,
      },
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
