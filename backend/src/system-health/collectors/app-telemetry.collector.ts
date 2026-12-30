import { Injectable } from '@nestjs/common';
import type {
  SourceFreshnessInput,
  TrafficLatencyInput,
} from '../system-health-indicators.util';

export const APP_TELEMETRY_SOURCE_ID = 'app-telemetry';
export const DEFAULT_TELEMETRY_WINDOW_MS = 60_000;
export const DEFAULT_TELEMETRY_MAX_SAMPLES = 500;
export const DEFAULT_TELEMETRY_MAX_AGE_MS = 120_000;

interface LatencySample {
  measuredAtMs: number;
  durationMs: number;
}

interface SecondBucket {
  secEpoch: number;
  count: number;
}

export interface AppTelemetryConfig {
  windowMs?: number;
  maxSamples?: number;
  maxAgeMs?: number;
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

/**
 * Nearest-rank P95 percentile calculation over finite latency samples.
 * Returns null when empty; preserves genuine numeric 0.
 */
function computeP95(values: number[]): number | null {
  if (values.length === 0) return null;
  const sorted = [...values].sort((a, b) => a - b);
  const idx = Math.min(
    sorted.length - 1,
    Math.max(0, Math.ceil(0.95 * sorted.length) - 1),
  );
  return Math.round(sorted[idx] * 100) / 100;
}

function incrementBucket(
  buckets: SecondBucket[],
  nowSec: number,
  minSec: number,
): SecondBucket[] {
  const pruned =
    buckets.length > 0 && buckets[0].secEpoch < minSec
      ? buckets.filter((b) => b.secEpoch >= minSec)
      : buckets;
  const last = pruned[pruned.length - 1];
  if (last && last.secEpoch === nowSec) {
    last.count += 1;
    return pruned;
  }
  const existing = pruned.find((b) => b.secEpoch === nowSec);
  if (existing) {
    existing.count += 1;
    return pruned;
  }
  pruned.push({ secEpoch: nowSec, count: 1 });
  return pruned;
}

function sumBuckets(
  buckets: SecondBucket[],
  minSec: number,
  nowSec: number,
): number {
  let total = 0;
  for (const b of buckets) {
    if (b.secEpoch >= minSec && b.secEpoch <= nowSec) {
      total += b.count;
    }
  }
  return total;
}

/**
 * Lightweight, privacy-safe in-memory telemetry collector for GMS business API latency.
 *
 * Separates EXACT rolling-window request counters (1-second buckets, O(windowSec) memory)
 * from bounded latency sample ring buffer (capped at `maxSamples`, default 500).
 * Strictly NEVER stores request/response bodies, passwords, tokens, cookies, user IDs,
 * vehicle plate numbers, transaction IDs, or any PII.
 * Preserves real numeric `0` latency and reports `p95Ms: null` on `NO_TRAFFIC`.
 */
@Injectable()
export class AppTelemetryCollector {
  private readonly windowMs: number;
  private readonly maxSamples: number;
  private readonly maxAgeMs: number;
  private readonly clock: () => number;

  private businessBuckets: SecondBucket[] = [];
  private probeBuckets: SecondBucket[] = [];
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
    this.clock = config.clock ?? (() => Date.now());
  }

  private minValidSec(nowMs: number): number {
    return Math.floor((nowMs - this.windowMs) / 1000);
  }

  private prune(nowMs: number): void {
    const cutoffMs = nowMs - this.windowMs;
    const minSec = this.minValidSec(nowMs);
    const nowSec = Math.floor(nowMs / 1000);

    if (this.businessBuckets.length > 0) {
      this.businessBuckets = this.businessBuckets.filter(
        (b) => b.secEpoch >= minSec && b.secEpoch <= nowSec,
      );
    }
    if (this.probeBuckets.length > 0) {
      this.probeBuckets = this.probeBuckets.filter(
        (b) => b.secEpoch >= minSec && b.secEpoch <= nowSec,
      );
    }
    if (this.businessSamples.length > 0) {
      this.businessSamples = this.businessSamples.filter(
        (s) => s.measuredAtMs >= cutoffMs && s.measuredAtMs <= nowMs,
      );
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
    const nowSec = Math.floor(nowMs / 1000);
    const minSec = this.minValidSec(nowMs);

    const category = classifyTelemetryRequestPath(
      input.path,
      input.isSynthetic === true,
    );
    if (category === 'PROBE') {
      this.probeBuckets = incrementBucket(this.probeBuckets, nowSec, minSec);
      return;
    }
    if (category === 'MONITORING' || category === 'SYNTHETIC') {
      return;
    }

    // Exact business count is NEVER capped by maxSamples!
    this.businessBuckets = incrementBucket(
      this.businessBuckets,
      nowSec,
      minSec,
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

    const minSec = this.minValidSec(evaluationNowMs);
    const nowSec = Math.floor(evaluationNowMs / 1000);
    const businessCount = sumBuckets(this.businessBuckets, minSec, nowSec);
    const probeCount = sumBuckets(this.probeBuckets, minSec, nowSec);
    const sampleCount = this.businessSamples.length;
    const p95Ms =
      businessCount === 0
        ? null
        : computeP95(this.businessSamples.map((s) => s.durationMs));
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
    this.businessBuckets = [];
    this.probeBuckets = [];
    this.businessSamples = [];
    this.maintenanceActive = false;
    this.sequence = 0;
  }

  /**
   * Lightweight Express middleware capturing ONLY path category and high-resolution duration.
   */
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
