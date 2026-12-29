import { Injectable } from '@nestjs/common';
import { parseStrictUtcTimestamp } from './system-health-indicators.util';
import {
  SYSTEM_HEALTH_DEFAULT_RETENTION_DAYS,
  SYSTEM_HEALTH_MAX_EVENTS,
  SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES,
  type SystemHealthEventRecord,
  type SystemHealthHistoryStore,
  type SystemHealthTrendSeriesRecord,
} from './system-health.types';
import type {
  EventPriorityFilter,
  EventStatusFilter,
  TrendRange,
} from './dto/system-health-query.dto';

const RANGE_TO_MS: Record<TrendRange, number> = {
  '1h': 60 * 60 * 1000,
  '6h': 6 * 60 * 60 * 1000,
  '24h': 24 * 60 * 60 * 1000,
  '7d': 7 * 24 * 60 * 60 * 1000,
};

const PRIORITY_RANK: Record<string, number> = {
  P1: 0,
  P2: 1,
  INFO: 2,
};

const MS_PER_DAY = 24 * 60 * 60 * 1000;

/**
 * Isolated in-memory event & trend store — strictly separate from the summary cache
 * and completely decoupled from PostgreSQL/Prisma business tables (zero migration in PR-2).
 *
 * Enforces retention window and hard memory caps so monitoring history can never grow unbounded.
 */
@Injectable()
export class InMemorySystemHealthHistoryStore implements SystemHealthHistoryStore {
  private readonly retentionDays = SYSTEM_HEALTH_DEFAULT_RETENTION_DAYS;
  private events: SystemHealthEventRecord[] = [];
  private seriesMap = new Map<string, SystemHealthTrendSeriesRecord>();

  seedEventsForIsolatedUse(records: SystemHealthEventRecord[]): void {
    this.events = records.slice(0, SYSTEM_HEALTH_MAX_EVENTS);
  }

  seedSeriesForIsolatedUse(series: SystemHealthTrendSeriesRecord[]): void {
    this.seriesMap.clear();
    for (const entry of series) {
      this.seriesMap.set(entry.logicalId, {
        logicalId: entry.logicalId,
        label: entry.label,
        unit: entry.unit,
        storageLayer: entry.storageLayer,
        sourceId: entry.sourceId,
        points: entry.points.slice(-SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES),
      });
    }
  }

  private getRetainedEvents(
    evaluationNowMs: number,
  ): SystemHealthEventRecord[] {
    const cutoffMs = evaluationNowMs - this.retentionDays * MS_PER_DAY;
    return this.events
      .filter((event) => {
        // Always retain OPEN events regardless of age so proven P1/P2 incidents are never silently dropped.
        if (event.state === 'OPEN') return true;
        const parsed = parseStrictUtcTimestamp(
          event.detectedAtUtc,
          evaluationNowMs,
        );
        return parsed.ok && parsed.ms >= cutoffMs;
      })
      .slice(0, SYSTEM_HEALTH_MAX_EVENTS);
  }

  async getOpenEvents(
    evaluationNowMs: number,
  ): Promise<SystemHealthEventRecord[]> {
    return this.getRetainedEvents(evaluationNowMs)
      .filter((e) => e.state === 'OPEN')
      .sort((a, b) => {
        const pDiff =
          (PRIORITY_RANK[a.priority] ?? 9) - (PRIORITY_RANK[b.priority] ?? 9);
        if (pDiff !== 0) return pDiff;
        return b.detectedAtUtc.localeCompare(a.detectedAtUtc);
      });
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
  }> {
    const filtered = this.getRetainedEvents(evaluationNowMs)
      .filter((e) => {
        if (query.status !== 'ALL' && e.state !== query.status) return false;
        if (query.priority && e.priority !== query.priority) return false;
        return true;
      })
      .sort((a, b) => {
        if (a.state !== b.state) return a.state === 'OPEN' ? -1 : 1;
        const pDiff =
          (PRIORITY_RANK[a.priority] ?? 9) - (PRIORITY_RANK[b.priority] ?? 9);
        if (pDiff !== 0) return pDiff;
        return b.detectedAtUtc.localeCompare(a.detectedAtUtc);
      });

    const totalItems = filtered.length;
    const start = (query.page - 1) * query.limit;
    const items = filtered.slice(start, start + query.limit);

    return {
      items,
      totalItems,
      retentionDays: this.retentionDays,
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
  }> {
    const windowMs = RANGE_TO_MS[range] ?? RANGE_TO_MS['24h'];
    const retentionCutoffMs = evaluationNowMs - this.retentionDays * MS_PER_DAY;
    const fromMs = Math.max(evaluationNowMs - windowMs, retentionCutoffMs);

    let minMs: number | null = null;
    let maxMs: number | null = null;
    const resultSeries: SystemHealthTrendSeriesRecord[] = [];

    for (const entry of this.seriesMap.values()) {
      const validPoints = entry.points
        .filter((pt) => {
          const parsed = parseStrictUtcTimestamp(
            pt.measuredAtUtc,
            evaluationNowMs,
          );
          if (!parsed.ok) return false;
          if (parsed.ms < fromMs || parsed.ms > evaluationNowMs) return false;
          if (minMs === null || parsed.ms < minMs) minMs = parsed.ms;
          if (maxMs === null || parsed.ms > maxMs) maxMs = parsed.ms;
          return true;
        })
        .slice(-SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES);

      resultSeries.push({
        logicalId: entry.logicalId,
        label: entry.label,
        unit: entry.unit,
        storageLayer: entry.storageLayer,
        sourceId: entry.sourceId,
        points: validPoints,
      });
    }

    return {
      series: resultSeries,
      availableFromUtc: minMs !== null ? new Date(minMs).toISOString() : null,
      availableToUtc: maxMs !== null ? new Date(maxMs).toISOString() : null,
      retentionDays: this.retentionDays,
    };
  }
}
