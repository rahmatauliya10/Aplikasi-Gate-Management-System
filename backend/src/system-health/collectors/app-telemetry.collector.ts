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

export interface AppTelemetryConfig {
  windowMs?: number;
  maxSamples?: number;
  maxAgeMs?: number;
  clock?: () => number;
}

export interface AppTelemetryReading {
  source: SourceFreshnessInput;
  traffic: TrafficLatencyInput;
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
 * Lightweight, privacy-safe in-memory telemetry collector for GMS business API latency.
 *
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

  private businessSamples: LatencySample[] = [];
  private probeTimestamps: number[] = [];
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

  private prune(nowMs: number): void {
    const cutoff = nowMs - this.windowMs;
    if (this.businessSamples.length > 0) {
      this.businessSamples = this.businessSamples.filter(
        (s) => s.measuredAtMs >= cutoff && s.measuredAtMs <= nowMs,
      );
    }
    if (this.probeTimestamps.length > 0) {
      this.probeTimestamps = this.probeTimestamps.filter(
        (t) => t >= cutoff && t <= nowMs,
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
    this.prune(nowMs);

    const category = classifyTelemetryRequestPath(
      input.path,
      input.isSynthetic === true,
    );
    if (category === 'PROBE') {
      this.probeTimestamps.push(nowMs);
      if (this.probeTimestamps.length > this.maxSamples) {
        this.probeTimestamps = this.probeTimestamps.slice(-this.maxSamples);
      }
      return;
    }
    if (category === 'MONITORING' || category === 'SYNTHETIC') {
      return;
    }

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

    const businessCount = this.businessSamples.length;
    const probeCount = this.probeTimestamps.length;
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
        maintenanceActive: this.maintenanceActive,
      },
      maintenanceActive: this.maintenanceActive,
      sequence: this.sequence,
    };
  }

  reset(): void {
    this.businessSamples = [];
    this.probeTimestamps = [];
    this.maintenanceActive = false;
    this.sequence = 0;
  }

  /**
   * Optional lightweight Express middleware (only registered when collector flag is explicitly true).
   * Captures ONLY path category and high-resolution duration.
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
