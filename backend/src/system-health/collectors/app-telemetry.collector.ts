import { Injectable } from '@nestjs/common';
import type {
  SourceFreshnessInput,
  TrafficLatencyInput,
} from '../system-health-indicators.util';

export const APP_TELEMETRY_SOURCE_ID = 'app-telemetry';
export const DEFAULT_TELEMETRY_WINDOW_MS = 60_000;
export const DEFAULT_TELEMETRY_MAX_SAMPLES = 500;
export const DEFAULT_TELEMETRY_MAX_AGE_MS = 120_000;
const CLOCK_SKEW_RETENTION_MS = 5_000;
const MAX_RING_WINDOW_MS = 120_000;

interface LatencySample {
  measuredAtMs: number;
  durationMs: number;
}

export interface AppTelemetryConfig {
  windowMs?: number;
  maxSamples?: number;
  maxAgeMs?: number;
  /** Retained for backward-compatible config shape; exact circular counter requires no eviction cap. */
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

/**
 * Fixed-memory, O(1)-increment per-millisecond circular counter.
 * For the default 60s window (+5s skew buffer), uses a single Uint32Array(65_001) (~260 KB)
 * regardless of request volume — zero GC, zero array growth, exact 1 ms boundary precision.
 */
class ExactMsRingCounter {
  private readonly ringSize: number;
  private readonly counts: Uint32Array;
  private headMs: number | null = null;

  constructor(windowMs: number, skewMs: number = CLOCK_SKEW_RETENTION_MS) {
    this.ringSize = windowMs + skewMs + 1;
    this.counts = new Uint32Array(this.ringSize);
  }

  private slot(ms: number): number {
    const mod = ms % this.ringSize;
    return mod < 0 ? mod + this.ringSize : mod;
  }

  private advance(targetMs: number): void {
    if (this.headMs === null) {
      this.headMs = targetMs;
      return;
    }
    if (targetMs <= this.headMs) return;
    const gap = targetMs - this.headMs;
    if (gap >= this.ringSize) {
      this.counts.fill(0);
    } else {
      for (let t = this.headMs + 1; t <= targetMs; t += 1) {
        this.counts[this.slot(t)] = 0;
      }
    }
    this.headMs = targetMs;
  }

  increment(rawMs: number): void {
    const ms = Math.floor(rawMs);
    if (this.headMs === null) {
      this.headMs = ms;
      this.counts[this.slot(ms)] = 1;
      return;
    }
    if (ms > this.headMs) {
      this.advance(ms);
      this.counts[this.slot(ms)] = 1;
      return;
    }
    // Minor backward clock skew within ring retention: update slot without dropping newer entries.
    if (ms >= this.headMs - this.ringSize + 1) {
      this.counts[this.slot(ms)] += 1;
    }
  }

  sumWindow(rawEvalMs: number, windowMs: number): number {
    if (this.headMs === null) return 0;
    const evalMs = Math.floor(rawEvalMs);
    const cutoffMs = evalMs - windowMs;
    const oldestRetained = this.headMs - this.ringSize + 1;
    const start = Math.max(cutoffMs, oldestRetained);
    const end = Math.min(evalMs, this.headMs);
    if (start > end) return 0;
    let total = 0;
    const startSlot = this.slot(start);
    const count = end - start + 1;
    const firstLeg = Math.min(count, this.ringSize - startSlot);
    for (let i = startSlot; i < startSlot + firstLeg; i += 1) {
      total += this.counts[i];
    }
    const remaining = count - firstLeg;
    for (let i = 0; i < remaining; i += 1) {
      total += this.counts[i];
    }
    return total;
  }

  reset(): void {
    this.counts.fill(0);
    this.headMs = null;
  }
}

/**
 * Lightweight, privacy-safe in-memory telemetry collector for GMS business API latency.
 *
 * Uses fixed-size per-millisecond circular counters (`ExactMsRingCounter`) for both
 * business and probe traffic alongside a bounded latency sample buffer (`maxSamples = 500`).
 * Strictly NEVER stores request/response bodies, passwords, tokens, cookies, user IDs,
 * vehicle plate numbers, transaction IDs, or any PII.
 */
@Injectable()
export class AppTelemetryCollector {
  private readonly windowMs: number;
  private readonly maxSamples: number;
  private readonly maxAgeMs: number;
  private readonly clock: () => number;

  private readonly businessCounter: ExactMsRingCounter;
  private readonly probeCounter: ExactMsRingCounter;
  private businessSamples: LatencySample[] = [];
  private maintenanceActive = false;
  private sequence = 0;

  constructor(config: AppTelemetryConfig = {}) {
    this.windowMs =
      typeof config.windowMs === 'number' && config.windowMs >= 1_000
        ? Math.min(MAX_RING_WINDOW_MS, Math.floor(config.windowMs))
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
    this.businessCounter = new ExactMsRingCounter(this.windowMs);
    this.probeCounter = new ExactMsRingCounter(this.windowMs);
  }

  private pruneSamples(nowMs: number): void {
    if (this.businessSamples.length === 0) return;
    const cutoffMs = nowMs - this.windowMs;
    const maxRetainMs = nowMs + CLOCK_SKEW_RETENTION_MS;
    this.businessSamples = this.businessSamples.filter(
      (s) => s.measuredAtMs >= cutoffMs && s.measuredAtMs <= maxRetainMs,
    );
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
      this.probeCounter.increment(nowMs);
      return;
    }
    if (category === 'MONITORING' || category === 'SYNTHETIC') {
      return;
    }

    // Exact fixed-memory millisecond count is NEVER capped by maxSamples!
    this.businessCounter.increment(nowMs);

    // Bounded latency sample buffer (retains latest maxSamples samples)
    this.businessSamples.push({
      measuredAtMs: Math.floor(nowMs),
      durationMs: input.durationMs,
    });
    if (this.businessSamples.length > this.maxSamples) {
      this.businessSamples = this.businessSamples.slice(-this.maxSamples);
    }
  }

  readSnapshot(evaluationNowMs: number = this.clock()): AppTelemetryReading {
    const evalMs = Math.floor(evaluationNowMs);
    this.pruneSamples(evalMs);
    this.sequence += 1;

    const cutoffMs = evalMs - this.windowMs;
    const businessCount = this.businessCounter.sumWindow(evalMs, this.windowMs);
    const probeCount = this.probeCounter.sumWindow(evalMs, this.windowMs);
    const activeSamples = this.businessSamples.filter(
      (s) => s.measuredAtMs >= cutoffMs && s.measuredAtMs <= evalMs,
    );
    const sampleCount = activeSamples.length;
    const p95Ms =
      businessCount === 0
        ? null
        : computeP95(activeSamples.map((s) => s.durationMs));
    const measuredAtIso = new Date(evalMs).toISOString();
    const validUntilIso = new Date(evalMs + this.maxAgeMs).toISOString();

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
    this.businessCounter.reset();
    this.probeCounter.reset();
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
