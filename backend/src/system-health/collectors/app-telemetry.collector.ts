import { Injectable } from '@nestjs/common';
import type {
  SourceFreshnessInput,
  TrafficLatencyInput,
} from '../system-health-indicators.util';

export const APP_TELEMETRY_SOURCE_ID = 'app-telemetry';
export const DEFAULT_TELEMETRY_WINDOW_MS = 60_000;
export const DEFAULT_TELEMETRY_MAX_SAMPLES = 500;
export const DEFAULT_TELEMETRY_MAX_AGE_MS = 120_000;
export const DEFAULT_TELEMETRY_MAX_EXACT_TIMESTAMPS = 5_000;
const CLOCK_SKEW_RETENTION_MS = 5_000;

interface LatencySample {
  measuredAtMs: number;
  durationMs: number;
}

interface SecondBucket {
  secEpoch: number;
  minMs: number;
  maxMs: number;
  count: number;
}

export interface AppTelemetryConfig {
  windowMs?: number;
  maxSamples?: number;
  maxAgeMs?: number;
  maxExactTimestamps?: number;
  clock?: () => number;
}

export interface AppTelemetryReading {
  source: SourceFreshnessInput;
  traffic: TrafficLatencyInput & {
    latencySampleCount: number;
    p95Sampled: boolean;
  };
  maintenanceActive: boolean;
  sequence: number;
}

const PROBE_PATH_RE = /^\/(?:api\/)?health(?:\/|$)/i;
const MONITORING_PATH_RE = /^\/(?:api\/)?admin\/system-health(?:\/|$)/i;

export function classifyTelemetryRequestPath(
  rawPath: string | undefined,
  isSynthetic = false,
): 'BUSINESS' | 'PROBE' | 'MONITORING' | 'SYNTHETIC' {
  if (isSynthetic) return 'SYNTHETIC';
  const cleanPath = typeof rawPath === 'string' ? rawPath.split('?')[0] : '';
  if (PROBE_PATH_RE.test(cleanPath)) return 'PROBE';
  if (MONITORING_PATH_RE.test(cleanPath)) return 'MONITORING';
  return 'BUSINESS';
}

function computeP95(values: number[]): number | null {
  if (values.length === 0) return null;
  const sorted = [...values].sort((a, b) => a - b);
  const idx = Math.min(
    sorted.length - 1,
    Math.max(0, Math.ceil(0.95 * sorted.length) - 1),
  );
  return Math.round(sorted[idx] * 100) / 100;
}

function addOverflowBucket(buckets: SecondBucket[], ms: number): void {
  const sec = Math.floor(ms / 1000);
  const existing = buckets.find((b) => b.secEpoch === sec);
  if (existing) {
    existing.count += 1;
    if (ms < existing.minMs) existing.minMs = ms;
    if (ms > existing.maxMs) existing.maxMs = ms;
  } else {
    buckets.push({ secEpoch: sec, minMs: ms, maxMs: ms, count: 1 });
  }
}

function sumExactOverflowBuckets(
  buckets: SecondBucket[],
  cutoffMs: number,
  nowMs: number,
): number {
  let total = 0;
  for (const b of buckets) {
    // Include buckets whose actual observed [minMs, maxMs] sits inside [cutoffMs, nowMs]
    // (prevents overcounting expired requests AND prevents dropping current-second requests).
    if (b.minMs >= cutoffMs && b.maxMs <= nowMs) {
      total += b.count;
    }
  }
  return total;
}

/**
 * Lightweight, privacy-safe in-memory telemetry collector for GMS business API latency.
 *
 * Aligns request counters AND latency samples to the exact same millisecond rolling window
 * `[evaluationNowMs - windowMs, evaluationNowMs]`, keeping memory strictly bounded via
 * `maxExactTimestamps` (default 5,000) + overflow 1-second buckets and `maxSamples` (default 500).
 * Minor backward clock skew within 5s never prematurely drops valid observations.
 */
@Injectable()
export class AppTelemetryCollector {
  private readonly windowMs: number;
  private readonly maxSamples: number;
  private readonly maxAgeMs: number;
  private readonly maxExactTimestamps: number;
  private readonly clock: () => number;

  private businessTimestamps: number[] = [];
  private probeTimestamps: number[] = [];
  private overflowBusinessBuckets: SecondBucket[] = [];
  private overflowProbeBuckets: SecondBucket[] = [];
  private businessSamples: LatencySample[] = [];
  private maintenanceActive = false;
  private sequence = 0;

  constructor(config: AppTelemetryConfig = {}) {
    this.windowMs =
      typeof config.windowMs === 'number' && config.windowMs >= 1_000
        ? Math.floor(config.windowMs)
        : DEFAULT_TELEMETRY_WINDOW_MS;
    this.maxSamples =
      typeof config.maxSamples === 'number' && config.maxSamples >= 10
        ? Math.min(5_000, Math.floor(config.maxSamples))
        : DEFAULT_TELEMETRY_MAX_SAMPLES;
    this.maxAgeMs =
      typeof config.maxAgeMs === 'number' && config.maxAgeMs >= 5_000
        ? Math.floor(config.maxAgeMs)
        : DEFAULT_TELEMETRY_MAX_AGE_MS;
    this.maxExactTimestamps =
      typeof config.maxExactTimestamps === 'number' &&
      config.maxExactTimestamps >= 10
        ? Math.min(20_000, Math.floor(config.maxExactTimestamps))
        : DEFAULT_TELEMETRY_MAX_EXACT_TIMESTAMPS;
    this.clock = config.clock ?? (() => Date.now());
  }

  private prune(nowMs: number): void {
    const cutoffMs = nowMs - this.windowMs;
    const maxRetainMs = nowMs + CLOCK_SKEW_RETENTION_MS;
    const minOverflowSec = Math.floor(cutoffMs / 1000);
    const maxOverflowSec = Math.floor(maxRetainMs / 1000);

    if (this.businessTimestamps.length > 0) {
      this.businessTimestamps = this.businessTimestamps.filter(
        (ts) => ts >= cutoffMs && ts <= maxRetainMs,
      );
    }
    if (this.probeTimestamps.length > 0) {
      this.probeTimestamps = this.probeTimestamps.filter(
        (ts) => ts >= cutoffMs && ts <= maxRetainMs,
      );
    }
    if (this.overflowBusinessBuckets.length > 0) {
      this.overflowBusinessBuckets = this.overflowBusinessBuckets.filter(
        (b) => b.secEpoch >= minOverflowSec && b.secEpoch <= maxOverflowSec,
      );
    }
    if (this.overflowProbeBuckets.length > 0) {
      this.overflowProbeBuckets = this.overflowProbeBuckets.filter(
        (b) => b.secEpoch >= minOverflowSec && b.secEpoch <= maxOverflowSec,
      );
    }
    if (this.businessSamples.length > 0) {
      this.businessSamples = this.businessSamples.filter(
        (s) => s.measuredAtMs >= cutoffMs && s.measuredAtMs <= maxRetainMs,
      );
    }
  }

  private recordTimestamp(
    list: number[],
    overflow: SecondBucket[],
    nowMs: number,
  ): void {
    const cutoffMs = nowMs - this.windowMs;
    if (list.length > 0 && list[0] < cutoffMs) {
      let drop = 0;
      while (drop < list.length && list[drop] < cutoffMs) drop += 1;
      if (drop > 0) list.splice(0, drop);
    }
    list.push(nowMs);
    if (list.length > this.maxExactTimestamps) {
      const evicted = list.shift();
      if (evicted !== undefined) addOverflowBucket(overflow, evicted);
    }
  }

  setMaintenanceActive(active: boolean): void {
    this.maintenanceActive = active === true;
  }

  recordRequest(input: {
    path: string | undefined;
    durationMs: number;
    isSynthetic?: boolean;
  }): void {
    if (
      typeof input.durationMs !== 'number' ||
      !Number.isFinite(input.durationMs) ||
      input.durationMs < 0
    ) {
      return;
    }
    const nowMs = this.clock();
    const category = classifyTelemetryRequestPath(
      input.path,
      input.isSynthetic === true,
    );
    if (category === 'PROBE') {
      this.recordTimestamp(
        this.probeTimestamps,
        this.overflowProbeBuckets,
        nowMs,
      );
      return;
    }
    if (category === 'MONITORING' || category === 'SYNTHETIC') {
      return;
    }

    // Exact business count is NEVER capped by maxSamples!
    this.recordTimestamp(
      this.businessTimestamps,
      this.overflowBusinessBuckets,
      nowMs,
    );

    // Bounded latency sample buffer (retains latest maxSamples samples)
    this.businessSamples.push({
      measuredAtMs: nowMs,
      durationMs: input.durationMs,
    });
    if (this.businessSamples.length > this.maxSamples) {
      this.businessSamples = this.businessSamples.slice(-this.maxSamples);
    }
  }

  readSnapshot(evaluationNowMs: number = this.clock()): AppTelemetryReading {
    this.prune(evaluationNowMs);
    this.sequence += 1;

    const cutoffMs = evaluationNowMs - this.windowMs;
    const businessCount =
      this.businessTimestamps.filter(
        (ts) => ts >= cutoffMs && ts <= evaluationNowMs,
      ).length +
      sumExactOverflowBuckets(
        this.overflowBusinessBuckets,
        cutoffMs,
        evaluationNowMs,
      );
    const probeCount =
      this.probeTimestamps.filter(
        (ts) => ts >= cutoffMs && ts <= evaluationNowMs,
      ).length +
      sumExactOverflowBuckets(
        this.overflowProbeBuckets,
        cutoffMs,
        evaluationNowMs,
      );
    const activeSamples = this.businessSamples.filter(
      (s) => s.measuredAtMs >= cutoffMs && s.measuredAtMs <= evaluationNowMs,
    );
    const sampleCount = activeSamples.length;
    const p95Ms =
      businessCount === 0
        ? null
        : computeP95(activeSamples.map((s) => s.durationMs));
    const measuredAtIso = new Date(evaluationNowMs).toISOString();
    const validUntilIso = new Date(
      evaluationNowMs + this.maxAgeMs,
    ).toISOString();

    return {
      source: {
        sourceId: APP_TELEMETRY_SOURCE_ID,
        measuredAt: measuredAtIso,
        receivedAt: measuredAtIso,
        validUntil: validUntilIso,
        maxAgeMs: this.maxAgeMs,
      },
      traffic: {
        businessRequestCount: businessCount,
        probeRequestCount: probeCount,
        p95Ms,
        latencySampleCount: sampleCount,
        p95Sampled: businessCount > sampleCount,
        maintenanceActive: this.maintenanceActive,
      },
      maintenanceActive: this.maintenanceActive,
      sequence: this.sequence,
    };
  }

  reset(): void {
    this.businessTimestamps = [];
    this.probeTimestamps = [];
    this.overflowBusinessBuckets = [];
    this.overflowProbeBuckets = [];
    this.businessSamples = [];
    this.maintenanceActive = false;
    this.sequence = 0;
  }

  createMiddleware() {
    return (
      req: {
        originalUrl?: string;
        url?: string;
        headers?: Record<string, unknown>;
      },
      res: { on: (event: string, cb: () => void) => void },
      next: () => void,
    ): void => {
      const startNs = process.hrtime.bigint();
      const targetPath = req.originalUrl || req.url;
      const isSynthetic = req.headers?.['x-gms-synthetic'] === '1';
      res.on('finish', () => {
        const elapsedMs = Number(process.hrtime.bigint() - startNs) / 1_000_000;
        this.recordRequest({
          path: targetPath,
          durationMs: elapsedMs,
          isSynthetic,
        });
      });
      next();
    };
  }
}
