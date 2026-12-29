import { Inject, Injectable, NotFoundException } from '@nestjs/common';
import {
  evaluateBackupMonitoring,
  evaluateDetectionTiming,
  evaluateOverallSystemHealth,
  evaluateSourceFreshness,
  evaluateTrafficLatency,
  parseStrictUtcTimestamp,
  type HealthStatus,
  type SourceFreshnessResult,
} from './system-health-indicators.util';
import {
  SYSTEM_HEALTH_CLOCK,
  SYSTEM_HEALTH_DEFAULT_CACHE_TTL_MS,
  SYSTEM_HEALTH_DEFAULT_CRITICAL_SOURCES,
  SYSTEM_HEALTH_DEFAULT_SOURCE_TIMEOUT_MS,
  SYSTEM_HEALTH_HISTORY_STORE,
  SYSTEM_HEALTH_SOURCE_PROVIDER,
  type SystemHealthEventRecord,
  type SystemHealthHistoryStore,
  type SystemHealthSnapshot,
  type SystemHealthSourceProvider,
  type SystemHealthTrendPointRecord,
  type SystemHealthTrendSeriesRecord,
} from './system-health.types';
import type {
  SystemHealthEventsQueryDto,
  SystemHealthTrendsQueryDto,
} from './dto/system-health-query.dto';

const ALLOWED_HEALTH_STATUSES = new Set<string>([
  'HEALTHY',
  'WARNING',
  'CRITICAL',
  'STALE',
  'UNKNOWN',
]);

const ALLOWED_JOB_STATUSES = new Set<string>([
  'COMPLETED',
  'RUNNING',
  'FAILED',
  'UNKNOWN',
]);

const ALLOWED_PRIORITIES = new Set<string>(['P1', 'P2', 'INFO']);

function clampEnvInt(
  raw: string | undefined,
  fallback: number,
  min: number,
  max: number,
): number {
  const parsed = Number(raw);
  if (!Number.isFinite(parsed)) return fallback;
  const intVal = Math.floor(parsed);
  if (intVal < min) return min;
  if (intVal > max) return max;
  return intVal;
}

function isPlainObject(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function safeString(value: unknown, maxLen = 256): string | null {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  if (!trimmed) return null;
  return trimmed.slice(0, maxLen);
}

function safeFiniteNumber(value: unknown): number | null {
  return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

function safeHealthStatus(value: unknown): HealthStatus {
  return typeof value === 'string' && ALLOWED_HEALTH_STATUSES.has(value)
    ? (value as HealthStatus)
    : 'UNKNOWN';
}

function sanitizeEventRecord(
  event: SystemHealthEventRecord,
  evaluationNowMs: number,
) {
  const timing = evaluateDetectionTiming(
    {
      incidentStartedAt: event.incidentStartedAtUtc,
      detectedAt: event.detectedAtUtc,
      acknowledgedAt: event.acknowledgedAtUtc,
    },
    evaluationNowMs,
  );
  const priority = ALLOWED_PRIORITIES.has(event.priority)
    ? event.priority
    : 'INFO';
  const state = event.state === 'RESOLVED' ? 'RESOLVED' : 'OPEN';

  // Strict allowlist — drops any unexpected keys (secrets, paths, raw logs, PII).
  return {
    eventId: safeString(event.eventId, 80) ?? 'UNKNOWN',
    fingerprint: safeString(event.fingerprint, 128) ?? 'UNKNOWN',
    logicalId: safeString(event.logicalId, 80) ?? 'UNKNOWN',
    priority,
    state,
    metricValue: safeFiniteNumber(event.metricValue),
    unit: safeString(event.unit, 32) ?? 'none',
    reason: safeString(event.reason, 400) ?? 'Tidak ada keterangan.',
    incidentStartedAtUtc: safeString(event.incidentStartedAtUtc, 40),
    detectedAtUtc: safeString(event.detectedAtUtc, 40) ?? '',
    measuredAtUtc: safeString(event.measuredAtUtc, 40),
    receivedAtUtc: safeString(event.receivedAtUtc, 40),
    validUntilUtc: safeString(event.validUntilUtc, 40),
    detectionDelaySec: {
      value: timing.detectionDelaySec,
      unit: 'seconds' as const,
      known: timing.detectionDelaySec !== null,
      note:
        timing.detectionDelaySec === null
          ? 'Waktu mulai gangguan tidak diketahui'
          : undefined,
    },
    officerResponseSec: {
      value: timing.officerResponseSec,
      unit: 'seconds' as const,
      known: timing.officerResponseSec !== null,
      note:
        timing.officerResponseSec === null
          ? 'Aksi pengakuan UI ditunda'
          : undefined,
    },
    repeatCount:
      typeof event.repeatCount === 'number' &&
      Number.isInteger(event.repeatCount) &&
      event.repeatCount >= 0
        ? event.repeatCount
        : 0,
    pic: safeString(event.pic, 80) ?? 'IT Infrastructure',
    firstAction: safeString(event.firstAction, 300) ?? 'Tinjau kondisi sistem.',
    runbookRef: safeString(event.runbookRef, 80) ?? 'UNASSIGNED',
  };
}

function sanitizeTrendSeries(
  seriesList: SystemHealthTrendSeriesRecord[],
): SystemHealthTrendSeriesRecord[] {
  return seriesList.map((series) => ({
    logicalId: safeString(series.logicalId, 80) ?? 'UNKNOWN',
    label: safeString(series.label, 120) ?? 'Metrik',
    unit: safeString(series.unit, 32) ?? 'none',
    storageLayer:
      series.storageLayer === 'WINDOWS_PHYSICAL' ||
      series.storageLayer === 'DOCKER_WSL_VIRTUAL' ||
      series.storageLayer === 'APPLICATION'
        ? series.storageLayer
        : undefined,
    sourceId: safeString(series.sourceId, 80) ?? 'UNKNOWN',
    points: series.points.map((pt): SystemHealthTrendPointRecord => ({
      measuredAtUtc: safeString(pt.measuredAtUtc, 40) ?? '',
      receivedAtUtc: safeString(pt.receivedAtUtc, 40),
      validUntilUtc: safeString(pt.validUntilUtc, 40),
      value: safeFiniteNumber(pt.value),
      trafficState:
        pt.trafficState === 'ACTIVE' ||
        pt.trafficState === 'NO_TRAFFIC' ||
        pt.trafficState === 'UNKNOWN'
          ? pt.trafficState
          : undefined,
      sampleCount: safeFiniteNumber(pt.sampleCount),
      note: safeString(pt.note, 200),
    })),
  }));
}

async function withTimeout<T>(
  promise: Promise<T>,
  timeoutMs: number,
): Promise<
  { ok: true; value: T } | { ok: false; reason: 'TIMEOUT' | 'ERROR' }
> {
  let timer: NodeJS.Timeout | undefined;
  try {
    const timeoutPromise = new Promise<never>((_, reject) => {
      timer = setTimeout(() => {
        reject(new Error('SOURCE_TIMEOUT'));
      }, timeoutMs);
    });
    const value = await Promise.race([promise, timeoutPromise]);
    return { ok: true, value };
  } catch (err) {
    const isTimeout = err instanceof Error && err.message === 'SOURCE_TIMEOUT';
    return { ok: false, reason: isTimeout ? 'TIMEOUT' : 'ERROR' };
  } finally {
    if (timer) clearTimeout(timer);
  }
}

@Injectable()
export class SystemHealthService {
  // Strictly isolated summary cache — NEVER shared with historyStore, backup service, or business workflows.
  private summaryCache: {
    expiresAtMs: number;
    generatedAtUtc: string;
    payload: Record<string, unknown>;
  } | null = null;

  constructor(
    @Inject(SYSTEM_HEALTH_SOURCE_PROVIDER)
    private readonly sourceProvider: SystemHealthSourceProvider,
    @Inject(SYSTEM_HEALTH_HISTORY_STORE)
    private readonly historyStore: SystemHealthHistoryStore,
    @Inject(SYSTEM_HEALTH_CLOCK)
    private readonly clock: () => number,
  ) {}

  isEnabled(): boolean {
    return process.env.SYSTEM_HEALTH_ENABLED === 'true';
  }

  private assertEnabled(): void {
    if (!this.isEnabled()) {
      throw new NotFoundException({
        success: false,
        code: 'SYSTEM_HEALTH_DISABLED',
        message: 'Fitur Kesehatan Sistem sedang dinonaktifkan.',
      });
    }
  }

  private getCacheTtlMs(): number {
    return clampEnvInt(
      process.env.SYSTEM_HEALTH_CACHE_TTL_MS,
      SYSTEM_HEALTH_DEFAULT_CACHE_TTL_MS,
      1_000,
      300_000,
    );
  }

  private getSourceTimeoutMs(): number {
    return clampEnvInt(
      process.env.SYSTEM_HEALTH_SOURCE_TIMEOUT_MS,
      SYSTEM_HEALTH_DEFAULT_SOURCE_TIMEOUT_MS,
      100,
      5_000,
    );
  }

  private normalizeSnapshot(raw: unknown): SystemHealthSnapshot | null {
    if (!isPlainObject(raw)) return null;
    const obj = raw;
    const normalized: SystemHealthSnapshot = {
      servicesStatus: safeHealthStatus(obj.servicesStatus),
      coreServicesRunning: safeFiniteNumber(obj.coreServicesRunning),
      coreServicesTotal: safeFiniteNumber(obj.coreServicesTotal) ?? 4,
      maintenanceActive: obj.maintenanceActive === true,
    };

    if (Array.isArray(obj.sources)) {
      normalized.sources = obj.sources
        .filter(isPlainObject)
        .map((s) => ({
          sourceId: safeString(s.sourceId, 80) ?? '',
          measuredAt: s.measuredAt as any,
          receivedAt: s.receivedAt as any,
          validUntil: s.validUntil as any,
          maxAgeMs: safeFiniteNumber(s.maxAgeMs) ?? undefined,
          maxFutureSkewMs: safeFiniteNumber(s.maxFutureSkewMs) ?? undefined,
          maxReceiveSkewMs: safeFiniteNumber(s.maxReceiveSkewMs) ?? undefined,
          previousAcceptedMeasuredAt: s.previousAcceptedMeasuredAt as any,
        }))
        .filter((s) => s.sourceId.length > 0);
    }

    if (Array.isArray(obj.oneShotJobs)) {
      normalized.oneShotJobs = obj.oneShotJobs
        .filter(isPlainObject)
        .map((j) => ({
          logicalId: safeString(j.logicalId, 80) ?? 'UNKNOWN',
          status: (typeof j.status === 'string' &&
          ALLOWED_JOB_STATUSES.has(j.status)
            ? j.status
            : 'UNKNOWN') as 'COMPLETED' | 'RUNNING' | 'FAILED' | 'UNKNOWN',
          exitCode: safeFiniteNumber(j.exitCode),
          expectedOneShot: j.expectedOneShot === true,
        }));
    }

    if (isPlainObject(obj.traffic)) {
      normalized.traffic = {
        businessRequestCount: safeFiniteNumber(
          obj.traffic.businessRequestCount,
        ),
        probeRequestCount: safeFiniteNumber(obj.traffic.probeRequestCount),
        p95Ms: safeFiniteNumber(obj.traffic.p95Ms),
        maintenanceActive: obj.traffic.maintenanceActive === true,
      };
    }

    if (isPlainObject(obj.uploadReadinessEvidence)) {
      normalized.uploadReadinessEvidence = {
        status: safeHealthStatus(obj.uploadReadinessEvidence.status),
        writable:
          typeof obj.uploadReadinessEvidence.writable === 'boolean'
            ? obj.uploadReadinessEvidence.writable
            : null,
        measuredAt: obj.uploadReadinessEvidence.measuredAt as any,
        validUntil: obj.uploadReadinessEvidence.validUntil as any,
      };
    }

    if (isPlainObject(obj.backup)) {
      const b = obj.backup;
      normalized.backup = {
        backups: Array.isArray(b.backups)
          ? (b.backups.filter(isPlainObject).map((r) => ({
              backupId: safeString(r.backupId, 100) ?? '',
              backupType: r.backupType as any,
              createdAt: r.createdAt as any,
              localStatus:
                r.localStatus === 'VERIFIED' || r.localStatus === 'FAILED'
                  ? r.localStatus
                  : 'UNKNOWN',
              checksumValid:
                typeof r.checksumValid === 'boolean' ? r.checksumValid : null,
              hmacValid: typeof r.hmacValid === 'boolean' ? r.hmacValid : null,
              hmacScope: safeString(r.hmacScope, 120),
              copyAttemptAt: r.copyAttemptAt as any,
              copyTransferStatus:
                r.copyTransferStatus === 'COPIED' ||
                r.copyTransferStatus === 'ALREADY_VERIFIED' ||
                r.copyTransferStatus === 'FAILED' ||
                r.copyTransferStatus === 'PENDING'
                  ? r.copyTransferStatus
                  : null,
            })) as any)
          : null,
        evidenceComplete: b.evidenceComplete === true,
        independentCopyProof: isPlainObject(b.independentCopyProof)
          ? {
              backupId: safeString(b.independentCopyProof.backupId, 100),
              sourceCreatedAt: b.independentCopyProof.sourceCreatedAt as any,
              itLocationClassification:
                b.independentCopyProof.itLocationClassification ===
                  'SEPARATE_PHYSICAL_LOCATION' ||
                b.independentCopyProof.itLocationClassification === 'SAME_HOST'
                  ? b.independentCopyProof.itLocationClassification
                  : 'UNKNOWN',
              destinationIntegrityStatus:
                b.independentCopyProof.destinationIntegrityStatus ===
                  'VERIFIED' ||
                b.independentCopyProof.destinationIntegrityStatus ===
                  'FAILED' ||
                b.independentCopyProof.destinationIntegrityStatus === 'PENDING'
                  ? b.independentCopyProof.destinationIntegrityStatus
                  : 'UNKNOWN',
              verifiedAt: b.independentCopyProof.verifiedAt as any,
            }
          : null,
        restoreDrill: isPlainObject(b.restoreDrill)
          ? {
              status:
                b.restoreDrill.status === 'PASSED' ||
                b.restoreDrill.status === 'FAILED'
                  ? b.restoreDrill.status
                  : 'UNKNOWN',
              actualDurationSeconds: safeFiniteNumber(
                b.restoreDrill.actualDurationSeconds,
              ),
              testedAt: b.restoreDrill.testedAt as any,
            }
          : null,
        maxFutureSkewMs: safeFiniteNumber(b.maxFutureSkewMs) ?? undefined,
      };
    }

    if (isPlainObject(obj.release)) {
      normalized.release = {
        activePointerSha: safeString(obj.release.activePointerSha, 64),
        releaseManifestSha: safeString(obj.release.releaseManifestSha, 64),
        runningDigestMatch:
          obj.release.runningDigestMatch === 'MATCH' ||
          obj.release.runningDigestMatch === 'MISMATCH'
            ? obj.release.runningDigestMatch
            : 'UNKNOWN',
      };
    }

    return normalized;
  }

  async getSummary() {
    this.assertEnabled();
    const evaluationNowMs = this.clock();

    if (this.summaryCache && evaluationNowMs < this.summaryCache.expiresAtMs) {
      return {
        ...this.summaryCache.payload,
        meta: {
          ...(this.summaryCache.payload.meta as Record<string, unknown>),
          cached: true,
        },
      };
    }

    const timeoutMs = this.getSourceTimeoutMs();
    const [snapshotRes, openEventsRes] = await Promise.all([
      withTimeout(this.sourceProvider.readSnapshot(), timeoutMs),
      withTimeout(this.historyStore.getOpenEvents(evaluationNowMs), timeoutMs),
    ]);

    const snapshotError = !snapshotRes.ok ? snapshotRes.reason : null;
    const snapshot = snapshotRes.ok
      ? this.normalizeSnapshot(snapshotRes.value)
      : null;

    const evaluatedSources: SourceFreshnessResult[] = (
      snapshot?.sources ?? []
    ).map((src) => evaluateSourceFreshness(src, evaluationNowMs));

    const openEvents = openEventsRes.ok ? openEventsRes.value : [];
    const sanitizedOpenEvents = openEvents.map((e) =>
      sanitizeEventRecord(e, evaluationNowMs),
    );

    const backupResult = evaluateBackupMonitoring(
      snapshot?.backup ?? {
        backups: null,
        evidenceComplete: false,
      },
      evaluationNowMs,
    );

    const trafficResult = evaluateTrafficLatency(
      snapshot?.traffic ?? { businessRequestCount: null },
    );

    const overall = evaluateOverallSystemHealth(
      {
        servicesStatus: snapshot?.servicesStatus ?? 'UNKNOWN',
        backup: backupResult,
        sources: evaluatedSources,
        criticalSourceIds: [...SYSTEM_HEALTH_DEFAULT_CRITICAL_SOURCES],
        openEvents: sanitizedOpenEvents.map((e) => ({
          priority: e.priority,
          reason: e.reason,
          pic: e.pic,
          firstAction: e.firstAction,
        })),
        maintenanceActive: snapshot?.maintenanceActive === true,
      },
      evaluationNowMs,
    );

    const uploadEvidence = snapshot?.uploadReadinessEvidence;
    const uploadMeasured = uploadEvidence?.measuredAt
      ? parseStrictUtcTimestamp(uploadEvidence.measuredAt, evaluationNowMs)
      : null;
    const uploadValidUntil = uploadEvidence?.validUntil
      ? parseStrictUtcTimestamp(uploadEvidence.validUntil, evaluationNowMs, {
          allowFuture: true,
        })
      : null;

    const generatedAtUtc = overall.evaluationNowUtc;
    const topEvent = sanitizedOpenEvents[0] ?? null;

    const payload = {
      success: true,
      meta: {
        schemaVersion: '1.0.0',
        generatedAtUtc,
        cached: false,
        readOnly: true,
        sourceState:
          snapshotError !== null
            ? snapshotError
            : snapshot === null
              ? 'INVALID_SNAPSHOT'
              : 'OK',
        dataQuality: {
          overall: overall.dimensions.sourceQuality,
          missingCriticalSourceIds: overall.missingCriticalSourceIds,
          sources: evaluatedSources.map((s) => ({
            sourceId: s.sourceId,
            status: s.status,
            failureReason: s.failureReason,
            measuredAtUtc: s.measuredAtUtc,
            receivedAtUtc: s.receivedAtUtc,
            validUntilUtc: s.validUntilUtc,
            ageMs: s.ageMs,
          })),
        },
      },
      data: {
        overallStatus: overall.overallStatus,
        overallReason: overall.reason,
        priority: overall.priority,
        topImpact:
          overall.priority !== 'NONE'
            ? {
                priority: overall.priority,
                summary: overall.reason,
                sinceUtc: topEvent?.incidentStartedAtUtc ?? null,
                pic: overall.pic,
                firstAction: overall.firstAction,
                runbookRef: topEvent?.runbookRef ?? null,
              }
            : null,
        dimensions: {
          services: {
            status: overall.dimensions.services,
            coreServicesRunning: {
              value: snapshot?.coreServicesRunning ?? null,
              total: snapshot?.coreServicesTotal ?? 4,
              unit: 'service',
            },
            oneShotJobs: snapshot?.oneShotJobs ?? [],
            apiLatencyP95: {
              value: trafficResult.p95Ms,
              unit: 'ms',
              trafficState: trafficResult.trafficState,
              label: trafficResult.label,
              businessRequestCount: trafficResult.businessRequestCount,
              probeRequestCount: trafficResult.probeRequestCount,
            },
            uploadReadinessEvidence: {
              status: uploadEvidence?.status ?? 'UNKNOWN',
              writable: uploadEvidence?.writable ?? null,
              measuredAtUtc: uploadMeasured?.ok ? uploadMeasured.isoUtc : null,
              validUntilUtc: uploadValidUntil?.ok
                ? uploadValidUntil.isoUtc
                : null,
            },
            maintenanceActive: overall.maintenanceActive,
          },
          dataProtection: {
            status: backupResult.overallStatus,
            priority: backupResult.priority,
            noAutoRestore: backupResult.noAutoRestore,
            automaticSchedule: backupResult.automaticSchedule,
            latestValidLocalPoint: backupResult.latestValidLocalPoint,
            backupFailure: backupResult.backupFailure,
            integrity: backupResult.integrity,
            independentCopy: backupResult.independentCopy,
            rtoGovernance: backupResult.rtoGovernance,
            selectionWindowNote: backupResult.selectionWindowNote,
            rejectedRecordCount: backupResult.rejectedRecordCount,
          },
          releaseIdentity: {
            activePointerSha: snapshot?.release?.activePointerSha ?? null,
            releaseManifestSha: snapshot?.release?.releaseManifestSha ?? null,
            runningDigestMatch:
              snapshot?.release?.runningDigestMatch ?? 'UNKNOWN',
            backupManifestVersionIgnored: true,
          },
        },
      },
    };

    // Only cache summary response inside isolated memory slot.
    this.summaryCache = {
      expiresAtMs: evaluationNowMs + this.getCacheTtlMs(),
      generatedAtUtc,
      payload,
    };

    return payload;
  }

  async getTrends(query: SystemHealthTrendsQueryDto) {
    this.assertEnabled();
    const evaluationNowMs = this.clock();
    const range = query.range ?? '24h';
    const timeoutMs = this.getSourceTimeoutMs();

    // Reads directly from separate history store (never from summary cache).
    const res = await withTimeout(
      this.historyStore.getTrends(range, evaluationNowMs),
      timeoutMs,
    );

    if (!res.ok) {
      return {
        success: true,
        meta: {
          schemaVersion: '1.0.0',
          generatedAtUtc: new Date(evaluationNowMs).toISOString(),
          requestedRange: range,
          availableFromUtc: null,
          availableToUtc: null,
          sourceState: res.reason,
          probeTrafficExcluded: true,
          readOnly: true,
        },
        data: { series: [] },
      };
    }

    return {
      success: true,
      meta: {
        schemaVersion: '1.0.0',
        generatedAtUtc: new Date(evaluationNowMs).toISOString(),
        requestedRange: range,
        availableFromUtc: res.value.availableFromUtc,
        availableToUtc: res.value.availableToUtc,
        retentionDays: res.value.retentionDays,
        sourceState: 'OK',
        probeTrafficExcluded: true,
        readOnly: true,
      },
      data: {
        series: sanitizeTrendSeries(res.value.series),
      },
    };
  }

  async getEvents(query: SystemHealthEventsQueryDto) {
    this.assertEnabled();
    const evaluationNowMs = this.clock();
    const page = query.page ?? 1;
    const limit = query.limit ?? 20;
    const status = query.status ?? 'ALL';
    const timeoutMs = this.getSourceTimeoutMs();

    // Reads directly from separate history store (never from summary cache).
    const res = await withTimeout(
      this.historyStore.getEvents(
        { page, limit, status, priority: query.priority },
        evaluationNowMs,
      ),
      timeoutMs,
    );

    if (!res.ok) {
      return {
        success: true,
        meta: {
          schemaVersion: '1.0.0',
          generatedAtUtc: new Date(evaluationNowMs).toISOString(),
          pagination: {
            page,
            limit,
            maxLimit: 100,
            totalItems: 0,
            totalPages: 0,
          },
          sourceState: res.reason,
          readOnly: true,
          actionsDeferred: ['ACKNOWLEDGE', 'RESOLVE'],
        },
        data: { items: [] },
      };
    }

    const totalPages =
      res.value.totalItems === 0 ? 0 : Math.ceil(res.value.totalItems / limit);

    return {
      success: true,
      meta: {
        schemaVersion: '1.0.0',
        generatedAtUtc: new Date(evaluationNowMs).toISOString(),
        pagination: {
          page,
          limit,
          maxLimit: 100,
          totalItems: res.value.totalItems,
          totalPages,
        },
        retentionDays: res.value.retentionDays,
        sourceState: 'OK',
        readOnly: true,
        actionsDeferred: ['ACKNOWLEDGE', 'RESOLVE'],
      },
      data: {
        items: res.value.items.map((item) =>
          sanitizeEventRecord(item, evaluationNowMs),
        ),
      },
    };
  }
}
