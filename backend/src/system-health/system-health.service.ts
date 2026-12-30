import {
  Inject,
  Injectable,
  NotFoundException,
  type OnModuleInit,
} from '@nestjs/common';
import {
  RPO_POLICY_MS,
  evaluateBackupMonitoring,
  evaluateDetectionTiming,
  evaluateOverallSystemHealth,
  evaluateSourceFreshness,
  evaluateTrafficLatency,
  parseStrictUtcTimestamp,
  type HealthStatus,
  type PriorityLevel,
  type SourceFreshnessResult,
} from './system-health-indicators.util';
import { PRIORITY_RANK } from './system-health-history.store';
import {
  evaluateCoreServicesAssessment,
  evaluateExternalProbeStatus,
} from './collectors/monitoring-findings.util';
import {
  ALLOWED_JOB_STATUSES,
  isPlainObject,
  safeFiniteNumber,
  sanitizeBackupArray,
  sanitizeCapacityInfo,
  sanitizeControlledText,
  sanitizeGitSha,
  sanitizeHealthStatus,
  sanitizeHistoryStoreState,
  sanitizeIdentifier,
  sanitizePic,
  sanitizeRunbookRef,
  validateAndNormalizeEventRecord,
  validateAndNormalizeTrendSeries,
} from './system-health-sanitizer.util';
import {
  SYSTEM_HEALTH_CLOCK,
  SYSTEM_HEALTH_DEFAULT_CACHE_TTL_MS,
  SYSTEM_HEALTH_DEFAULT_CRITICAL_SOURCES,
  SYSTEM_HEALTH_DEFAULT_SOURCE_TIMEOUT_MS,
  SYSTEM_HEALTH_HISTORY_STORE,
  SYSTEM_HEALTH_SOURCE_PROVIDER,
  type HistoryStoreState,
  type SystemHealthEventRecord,
  type SystemHealthHistoryStore,
  type SystemHealthSnapshot,
  type SystemHealthSourceProvider,
  type SystemHealthTrendSeriesRecord,
} from './system-health.types';
import type {
  SystemHealthEventsQueryDto,
  SystemHealthTrendsQueryDto,
} from './dto/system-health-query.dto';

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

const STATUS_SEVERITY_RANK: Record<HealthStatus, number> = {
  HEALTHY: 0,
  STALE: 1,
  UNKNOWN: 2,
  WARNING: 3,
  CRITICAL: 4,
};

function worstHealthStatus(a: HealthStatus, b: HealthStatus): HealthStatus {
  return STATUS_SEVERITY_RANK[b] > STATUS_SEVERITY_RANK[a] ? b : a;
}

function presentEventForApi(
  event: SystemHealthEventRecord,
  evaluationNowMs: number,
) {
  const firstDetectedAtUtc = event.firstDetectedAtUtc ?? event.detectedAtUtc;
  const timing = evaluateDetectionTiming(
    {
      incidentStartedAt: event.incidentStartedAtUtc,
      detectedAt: firstDetectedAtUtc,
      acknowledgedAt: event.acknowledgedAtUtc,
    },
    evaluationNowMs,
  );

  const safeReason =
    sanitizeControlledText(
      event.reason,
      event.reasonCode ?? null,
      'Keterangan disanitasi atau belum tersedia.',
      300,
    ) ?? 'Keterangan disanitasi atau belum tersedia.';
  const safeFirstAction =
    sanitizeControlledText(
      event.firstAction,
      null,
      'Tinjau kondisi sistem berdasarkan panduan operasional.',
      250,
    ) ?? 'Tinjau kondisi sistem berdasarkan panduan operasional.';

  return {
    eventId: event.eventId,
    fingerprint: event.fingerprint,
    logicalId: event.logicalId,
    priority: event.priority,
    state: event.state,
    metricValue: event.metricValue,
    unit: event.unit,
    reason: safeReason,
    reasonCode: event.reasonCode ?? null,
    firstDetectedAtUtc,
    incidentStartedAtUtc: event.incidentStartedAtUtc,
    detectedAtUtc: event.detectedAtUtc,
    measuredAtUtc: event.measuredAtUtc,
    receivedAtUtc: event.receivedAtUtc,
    validUntilUtc: event.validUntilUtc,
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
    repeatCount: event.repeatCount,
    pic: sanitizePic(event.pic),
    firstAction: safeFirstAction,
    runbookRef: sanitizeRunbookRef(event.runbookRef),
  };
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

type SnapshotSourceState = 'OK' | 'TIMEOUT' | 'ERROR' | 'INVALID_SNAPSHOT';

interface CachedSnapshotEntry {
  generation: number;
  fetchedAtMs: number;
  expiresAtMs: number;
  sourceState: SnapshotSourceState;
  snapshot: SystemHealthSnapshot | null;
}

interface CompositeServiceFinding {
  status: HealthStatus;
  priority: PriorityLevel;
  reason: string;
  pic: string | null;
  firstAction: string | null;
  sinceUtc: string | null;
  runbookRef: string | null;
}

@Injectable()
export class SystemHealthService implements OnModuleInit {
  // Strictly isolated SNAPSHOT cache (NOT precomputed summary response!).
  // Time-dependent indicators (RPO 6h, validUntil, upload expiry) and open P1 events
  // are ALWAYS re-evaluated fresh on every getSummary() call.
  private snapshotCache: CachedSnapshotEntry | null = null;
  private inFlightSnapshotFetch: {
    generation: number;
    promise: Promise<CachedSnapshotEntry>;
  } | null = null;
  private snapshotGeneration = 0;

  // Preserved last-known-good open P1 events so a history store outage never hides proven P1.
  private lastKnownOpenP1Events: SystemHealthEventRecord[] = [];

  constructor(
    @Inject(SYSTEM_HEALTH_SOURCE_PROVIDER)
    private readonly sourceProvider: SystemHealthSourceProvider,
    @Inject(SYSTEM_HEALTH_HISTORY_STORE)
    private readonly historyStore: SystemHealthHistoryStore,
    @Inject(SYSTEM_HEALTH_CLOCK)
    private readonly clock: () => number,
  ) {}

  onModuleInit(): void {
    // Recovery runs strictly at module startup (NEVER inside GET endpoints).
    if (typeof this.historyStore.loadFromDisk === 'function') {
      this.historyStore.loadFromDisk(this.clock());
    }
  }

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

  private normalizeSnapshot(
    raw: unknown,
    evaluationNowMs: number,
  ): SystemHealthSnapshot | null {
    if (!isPlainObject(raw)) return null;
    const obj = raw;

    const rawObsState =
      typeof obj.servicesObservationState === 'string'
        ? obj.servicesObservationState.trim().toUpperCase()
        : '';
    const servicesObservationState =
      rawObsState === 'OBSERVED' ||
      rawObsState === 'PARTIAL' ||
      rawObsState === 'FAILED' ||
      rawObsState === 'UNKNOWN'
        ? rawObsState
        : undefined;

    const normalized: SystemHealthSnapshot = {
      servicesStatus: sanitizeHealthStatus(obj.servicesStatus),
      servicesObservationState,
      coreServicesRunning: safeFiniteNumber(obj.coreServicesRunning),
      coreServicesHealthy: safeFiniteNumber(obj.coreServicesHealthy),
      coreServicesTotal: safeFiniteNumber(obj.coreServicesTotal),
      serviceDetails: Array.isArray(obj.serviceDetails)
        ? obj.serviceDetails
            .filter(isPlainObject)
            .slice(0, 8)
            .map((svc) => ({
              logicalId:
                sanitizeIdentifier(svc.logicalId, 'service', 64) ?? 'service',
              name:
                typeof svc.name === 'string' && svc.name.trim()
                  ? svc.name.trim().slice(0, 40)
                  : 'service',
              state: (typeof svc.state === 'string'
                ? svc.state.trim().toUpperCase()
                : 'UNKNOWN') as NonNullable<
                SystemHealthSnapshot['serviceDetails']
              >[number]['state'],
              health: (typeof svc.health === 'string'
                ? svc.health.trim().toUpperCase()
                : 'UNKNOWN') as NonNullable<
                SystemHealthSnapshot['serviceDetails']
              >[number]['health'],
              status: sanitizeHealthStatus(svc.status),
              exitCode: safeFiniteNumber(svc.exitCode),
            }))
        : [],
      collectorErrors: Array.isArray(obj.collectorErrors)
        ? obj.collectorErrors
            .filter(
              (e): e is string => typeof e === 'string' && e.trim().length > 0,
            )
            .slice(0, 20)
        : [],
      maintenanceActive: obj.maintenanceActive === true,
    };

    if (Array.isArray(obj.sources)) {
      normalized.sources = obj.sources
        .filter(isPlainObject)
        .map((s) => ({
          sourceId: sanitizeIdentifier(s.sourceId, '', 80) ?? '',
          measuredAt: s.measuredAt as string | number | Date | null | undefined,
          receivedAt: s.receivedAt as string | number | Date | null | undefined,
          validUntil: s.validUntil as string | number | Date | null | undefined,
          maxAgeMs: safeFiniteNumber(s.maxAgeMs) ?? undefined,
          maxFutureSkewMs: safeFiniteNumber(s.maxFutureSkewMs) ?? undefined,
          maxReceiveSkewMs: safeFiniteNumber(s.maxReceiveSkewMs) ?? undefined,
          previousAcceptedMeasuredAt: s.previousAcceptedMeasuredAt as
            string | number | Date | null | undefined,
        }))
        .filter((s) => s.sourceId.length > 0);
    }

    if (Array.isArray(obj.oneShotJobs)) {
      normalized.oneShotJobs = obj.oneShotJobs
        .filter(isPlainObject)
        .map((j) => ({
          logicalId:
            sanitizeIdentifier(j.logicalId, 'UNKNOWN', 80) ?? 'UNKNOWN',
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
        latencySampleCount: safeFiniteNumber(obj.traffic.latencySampleCount),
        p95Sampled: obj.traffic.p95Sampled === true,
        maintenanceActive: obj.traffic.maintenanceActive === true,
      };
    }

    if (isPlainObject(obj.storage)) {
      const freePct = safeFiniteNumber(obj.storage.freePercent);
      const freeBytes = safeFiniteNumber(obj.storage.freeBytes);
      normalized.storage = {
        status:
          obj.storage.status === 'KNOWN' &&
          (freePct !== null || freeBytes !== null)
            ? 'KNOWN'
            : 'UNKNOWN',
        freePercent: freePct,
        freeBytes,
      };
    }

    if (isPlainObject(obj.externalProbe)) {
      const ep = obj.externalProbe;
      const persp =
        ep.observerPerspective === 'EXTERNAL_INDEPENDENT' ||
        ep.observerPerspective === 'LOCAL_SAME_HOST'
          ? ep.observerPerspective
          : 'UNCONFIGURED';
      normalized.externalProbe = {
        status: sanitizeHealthStatus(ep.status),
        observerPerspective: persp,
        measuredAt: ep.measuredAt as string | number | Date | null | undefined,
        validUntil: ep.validUntil as string | number | Date | null | undefined,
        httpStatus: safeFiniteNumber(ep.httpStatus),
        latencyMs: safeFiniteNumber(ep.latencyMs),
        reason:
          typeof ep.reason === 'string' && ep.reason.trim()
            ? sanitizeControlledText(
                ep.reason,
                null,
                'Probe tidak tersedia.',
                200,
              )
            : null,
        failureCode:
          typeof ep.failureCode === 'string' && ep.failureCode.trim()
            ? sanitizeIdentifier(ep.failureCode, null, 64)
            : null,
      };
    }

    if (isPlainObject(obj.uploadReadinessEvidence)) {
      normalized.uploadReadinessEvidence = {
        status: sanitizeHealthStatus(obj.uploadReadinessEvidence.status),
        writable:
          typeof obj.uploadReadinessEvidence.writable === 'boolean'
            ? obj.uploadReadinessEvidence.writable
            : null,
        measuredAt: obj.uploadReadinessEvidence.measuredAt as
          string | number | Date | null | undefined,
        validUntil: obj.uploadReadinessEvidence.validUntil as
          string | number | Date | null | undefined,
      };
    }

    if (isPlainObject(obj.backup)) {
      const b = obj.backup;
      const maxFutureSkewMs = safeFiniteNumber(b.maxFutureSkewMs) ?? 0;
      const sanitizedBackups = sanitizeBackupArray(
        b.backups,
        evaluationNowMs,
        maxFutureSkewMs,
      );
      const upstreamInvalid = safeFiniteNumber(obj.backupInvalidRecordCount);
      const upstreamInvalidInt =
        upstreamInvalid !== null &&
        Number.isInteger(upstreamInvalid) &&
        upstreamInvalid > 0
          ? upstreamInvalid
          : 0;
      const invalidCount =
        sanitizedBackups.invalidRecordCount + upstreamInvalidInt;
      normalized.backupInvalidRecordCount = invalidCount;
      normalized.backup = {
        backups: sanitizedBackups.backups,
        // Never allow invalid/dropped records to masquerade as complete evidence!
        evidenceComplete: b.evidenceComplete === true && invalidCount === 0,
        independentCopyProof: isPlainObject(b.independentCopyProof)
          ? {
              backupId: sanitizeIdentifier(
                b.independentCopyProof.backupId,
                null,
                100,
              ),
              sourceCreatedAt: b.independentCopyProof.sourceCreatedAt as
                string | number | Date | null | undefined,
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
              verifiedAt: b.independentCopyProof.verifiedAt as
                string | number | Date | null | undefined,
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
              testedAt: b.restoreDrill.testedAt as
                string | number | Date | null | undefined,
            }
          : null,
        maxFutureSkewMs,
      };
    }

    if (isPlainObject(obj.release)) {
      normalized.release = {
        activePointerSha: sanitizeGitSha(obj.release.activePointerSha),
        releaseManifestSha: sanitizeGitSha(obj.release.releaseManifestSha),
        runningDigestMatch:
          obj.release.runningDigestMatch === 'MATCH' ||
          obj.release.runningDigestMatch === 'MISMATCH'
            ? obj.release.runningDigestMatch
            : 'UNKNOWN',
      };
    }

    return normalized;
  }

  /**
   * Single-flight snapshot fetcher with monotonic generation guard so slow stale
   * fetches can never overwrite newer cached snapshots and failed/timed-out fetches
   * always clear `inFlightSnapshotFetch`.
   */
  private async getOrFetchSnapshot(
    evaluationNowMs: number,
  ): Promise<{ entry: CachedSnapshotEntry; cached: boolean }> {
    if (
      this.snapshotCache &&
      evaluationNowMs >= this.snapshotCache.fetchedAtMs &&
      evaluationNowMs < this.snapshotCache.expiresAtMs
    ) {
      return { entry: this.snapshotCache, cached: true };
    }

    if (this.inFlightSnapshotFetch) {
      const entry = await this.inFlightSnapshotFetch.promise;
      return { entry, cached: true };
    }

    const generation = ++this.snapshotGeneration;
    const timeoutMs = this.getSourceTimeoutMs();
    const ttlMs = this.getCacheTtlMs();

    const fetchPromise = (async (): Promise<CachedSnapshotEntry> => {
      const snapshotRes = await withTimeout(
        this.sourceProvider.readSnapshot(),
        timeoutMs,
      );
      const normalized = snapshotRes.ok
        ? this.normalizeSnapshot(snapshotRes.value, evaluationNowMs)
        : null;
      const sourceState: SnapshotSourceState = !snapshotRes.ok
        ? snapshotRes.reason
        : normalized === null
          ? 'INVALID_SNAPSHOT'
          : 'OK';

      const entry: CachedSnapshotEntry = {
        generation,
        fetchedAtMs: evaluationNowMs,
        expiresAtMs: evaluationNowMs + ttlMs,
        sourceState,
        snapshot: normalized,
      };

      // Guard against an older slow response overwriting a newer generation.
      if (
        !this.snapshotCache ||
        entry.generation >= this.snapshotCache.generation
      ) {
        this.snapshotCache = entry;
      }

      return entry;
    })();

    this.inFlightSnapshotFetch = { generation, promise: fetchPromise };

    try {
      const entry = await fetchPromise;
      return { entry, cached: false };
    } finally {
      if (this.inFlightSnapshotFetch?.generation === generation) {
        this.inFlightSnapshotFetch = null;
      }
    }
  }

  private evaluateCompositeServices(
    snapshot: SystemHealthSnapshot | null,
    evaluationNowMs: number,
  ): CompositeServiceFinding & {
    observationDegraded: boolean;
    uploadStatus: HealthStatus;
    uploadMeasuredUtc: string | null;
    uploadValidUntilUtc: string | null;
    releaseDigestStatus: HealthStatus;
    releaseReason: string | null;
  } {
    const coreAssessment = evaluateCoreServicesAssessment(snapshot);
    let status: HealthStatus = coreAssessment.status;
    const primaryCoreP1 = coreAssessment.findings.find(
      (f) => f.priority === 'P1',
    );
    const primaryCoreP2 = coreAssessment.findings.find(
      (f) => f.priority === 'P2',
    );
    const primaryCore = primaryCoreP1 ?? primaryCoreP2 ?? null;
    let topFinding: CompositeServiceFinding = primaryCore
      ? {
          status: primaryCore.priority === 'P1' ? 'CRITICAL' : 'WARNING',
          priority: primaryCore.priority,
          reason: primaryCore.reason,
          pic: primaryCore.pic,
          firstAction: primaryCore.firstAction,
          sinceUtc: primaryCore.incidentStartedAtUtc,
          runbookRef: primaryCore.runbookRef,
        }
      : {
          status,
          priority:
            status === 'CRITICAL' ? 'P1' : status === 'WARNING' ? 'P2' : 'NONE',
          reason:
            status === 'HEALTHY'
              ? 'Seluruh layanan utama terverifikasi sehat.'
              : status === 'STALE'
                ? 'Status layanan utama telah melewati masa berlaku.'
                : 'Status layanan utama belum tersedia atau gagal diamati.',
          pic: status === 'HEALTHY' ? null : 'IT Infrastructure',
          firstAction:
            status === 'HEALTHY'
              ? null
              : 'Periksa ketersediaan observasi layanan dan healthcheck container.',
          sinceUtc: null,
          runbookRef: null,
        };

    const promoteFinding = (candidate: CompositeServiceFinding) => {
      if (
        STATUS_SEVERITY_RANK[candidate.status] >
        STATUS_SEVERITY_RANK[topFinding.status]
      ) {
        topFinding = candidate;
      }
      status = worstHealthStatus(status, candidate.status);
    };

    // 2. One-shot job check: COMPLETED is normal ONLY when exitCode === 0 (integer).
    for (const job of snapshot?.oneShotJobs ?? []) {
      const failed =
        job.status === 'FAILED' ||
        (job.exitCode !== null && job.exitCode !== 0);
      if (failed) {
        promoteFinding({
          status: 'CRITICAL',
          priority: 'P1',
          reason: `Tugas satu kali ${job.logicalId} gagal (exit code ${job.exitCode ?? 'unknown'}).`,
          pic: 'DBA / SRE',
          firstAction:
            'Periksa hasil tugas migrasi tanpa menjalankan ulang secara paksa di produksi.',
          sinceUtc: null,
          runbookRef: 'RUNBOOK-MIGRATOR-01',
        });
      } else if (job.status === 'RUNNING') {
        promoteFinding({
          status: 'WARNING',
          priority: 'P2',
          reason: `Tugas satu kali ${job.logicalId} masih berjalan.`,
          pic: 'SRE / DBA',
          firstAction: 'Pantau durasi tugas migrasi hingga selesai.',
          sinceUtc: null,
          runbookRef: null,
        });
      } else if (job.status === 'COMPLETED' && job.exitCode !== 0) {
        promoteFinding({
          status: 'UNKNOWN',
          priority: 'NONE',
          reason: `Tugas satu kali ${job.logicalId} selesai tanpa bukti exit code nol yang sah.`,
          pic: 'IT Infrastructure',
          firstAction: 'Periksa bukti kode keluar tugas migrasi.',
          sinceUtc: null,
          runbookRef: null,
        });
      } else if (job.status === 'UNKNOWN') {
        promoteFinding({
          status: 'UNKNOWN',
          priority: 'NONE',
          reason: `Status tugas satu kali ${job.logicalId} belum diketahui.`,
          pic: 'IT Infrastructure',
          firstAction: 'Periksa bukti status keluar migrator.',
          sinceUtc: null,
          runbookRef: null,
        });
      }
    }

    // 3. Upload readiness evidence check (expiry, writable=false, CRITICAL/WARNING/UNKNOWN/STALE)
    const upload = snapshot?.uploadReadinessEvidence ?? null;
    let uploadStatus: HealthStatus = 'UNKNOWN';
    let uploadMeasuredUtc: string | null = null;
    let uploadValidUntilUtc: string | null = null;

    if (!upload) {
      promoteFinding({
        status: 'UNKNOWN',
        priority: 'NONE',
        reason: 'Bukti kesiapan unggah belum tersedia.',
        pic: 'IT Infrastructure',
        firstAction: 'Periksa ketersediaan sumber bukti kesiapan unggah.',
        sinceUtc: null,
        runbookRef: null,
      });
    } else {
      const measured =
        upload.measuredAt != null
          ? parseStrictUtcTimestamp(upload.measuredAt, evaluationNowMs)
          : null;
      const validUntil =
        upload.validUntil != null
          ? parseStrictUtcTimestamp(upload.validUntil, evaluationNowMs, {
              allowFuture: true,
            })
          : null;

      uploadMeasuredUtc = measured?.ok ? measured.isoUtc : null;
      uploadValidUntilUtc = validUntil?.ok ? validUntil.isoUtc : null;

      if (upload.status === 'CRITICAL' || upload.writable === false) {
        uploadStatus = 'CRITICAL';
        promoteFinding({
          status: 'CRITICAL',
          priority: 'P1',
          reason:
            'Bukti kesiapan unggah gagal atau direktori tidak dapat ditulis.',
          pic: 'SRE / IT Infrastructure',
          firstAction:
            'Periksa izin tulis penyimpanan unggah dan kapasitas disk.',
          sinceUtc: uploadMeasuredUtc,
          runbookRef: 'RUNBOOK-UPLOAD-01',
        });
      } else if (
        upload.status === 'STALE' ||
        (validUntil?.ok && evaluationNowMs > validUntil.ms)
      ) {
        uploadStatus = 'STALE';
        promoteFinding({
          status: 'STALE',
          priority: 'NONE',
          reason: 'Bukti kesiapan unggah telah melewati masa berlaku.',
          pic: 'IT Infrastructure',
          firstAction: 'Periksa jadwal pemeriksaan kesiapan unggah.',
          sinceUtc: null,
          runbookRef: null,
        });
      } else if (
        upload.status === 'UNKNOWN' ||
        upload.writable === null ||
        !validUntil?.ok ||
        (upload.measuredAt != null && !measured?.ok)
      ) {
        uploadStatus = 'UNKNOWN';
        promoteFinding({
          status: 'UNKNOWN',
          priority: 'NONE',
          reason: 'Bukti kesiapan unggah tidak lengkap atau tidak valid.',
          pic: 'IT Infrastructure',
          firstAction: 'Periksa validitas sumber bukti kesiapan unggah.',
          sinceUtc: null,
          runbookRef: null,
        });
      } else {
        uploadStatus = upload.status;
        if (upload.status === 'WARNING') {
          promoteFinding({
            status: 'WARNING',
            priority: 'P2',
            reason: 'Bukti kesiapan unggah melaporkan peringatan.',
            pic: 'IT Infrastructure',
            firstAction: 'Periksa kondisi penyimpanan unggah.',
            sinceUtc: uploadMeasuredUtc,
            runbookRef: null,
          });
        }
      }
    }

    // 4. Release digest consistency check: HEALTHY requires BOTH valid 40-hex SHAs matching + MATCH!
    const release = snapshot?.release ?? null;
    let releaseDigestStatus: HealthStatus = 'UNKNOWN';
    let releaseReason: string | null = null;
    if (release) {
      const pointerAndManifestMismatch =
        release.activePointerSha !== null &&
        release.releaseManifestSha !== null &&
        release.activePointerSha !== release.releaseManifestSha;

      if (
        release.runningDigestMatch === 'MISMATCH' ||
        pointerAndManifestMismatch
      ) {
        releaseDigestStatus = 'WARNING';
        releaseReason =
          'Digest image berjalan atau penunjuk rilis tidak sesuai manifest rilis.';
      } else if (
        release.activePointerSha !== null &&
        release.releaseManifestSha !== null &&
        release.runningDigestMatch === 'MATCH'
      ) {
        releaseDigestStatus = 'HEALTHY';
      } else {
        releaseDigestStatus = 'UNKNOWN';
        releaseReason =
          'Identitas rilis tidak lengkap atau format SHA tidak valid.';
        promoteFinding({
          status: 'UNKNOWN',
          priority: 'NONE',
          reason: releaseReason,
          pic: 'SRE / IT Infrastructure',
          firstAction:
            'Verifikasi validitas SHA penunjuk rilis dan manifest rilis.',
          sinceUtc: null,
          runbookRef: 'RUNBOOK-RELEASE-01',
        });
      }
    }

    return {
      ...topFinding,
      status,
      observationDegraded: coreAssessment.observationDegraded,
      uploadStatus,
      uploadMeasuredUtc,
      uploadValidUntilUtc,
      releaseDigestStatus,
      releaseReason,
    };
  }

  private async readOpenEventsSafely(evaluationNowMs: number): Promise<{
    historyState: HistoryStoreState;
    corruptRecordCount: number;
    events: SystemHealthEventRecord[];
  }> {
    const timeoutMs = this.getSourceTimeoutMs();
    const res = await withTimeout(
      this.historyStore.getOpenEvents(evaluationNowMs),
      timeoutMs,
    );

    if (!res.ok) {
      return {
        historyState: res.reason,
        corruptRecordCount: 0,
        events: [...this.lastKnownOpenP1Events],
      };
    }

    if (!Array.isArray(res.value)) {
      return {
        historyState: 'INVALID_DATA',
        corruptRecordCount: 1,
        events: [...this.lastKnownOpenP1Events],
      };
    }

    // Read store integrity & corrupt record count AFTER getOpenEvents() completes
    // so corrupt records dropped by the store are always propagated to /summary.
    const storeIntegrity: HistoryStoreState =
      typeof this.historyStore.getIntegrityState === 'function'
        ? sanitizeHistoryStoreState(this.historyStore.getIntegrityState())
        : 'OK';
    const rawStoreCorrupt =
      typeof this.historyStore.getLastReadCorruptCount === 'function'
        ? this.historyStore.getLastReadCorruptCount()
        : 0;
    const storeCorruptRecordCount =
      typeof rawStoreCorrupt === 'number' &&
      Number.isInteger(rawStoreCorrupt) &&
      rawStoreCorrupt > 0
        ? rawStoreCorrupt
        : 0;

    let itemCorruptCount = 0;
    const validEvents: SystemHealthEventRecord[] = [];
    for (const rawItem of res.value) {
      const normalized = validateAndNormalizeEventRecord(
        rawItem,
        evaluationNowMs,
      );
      if (!normalized) {
        itemCorruptCount += 1;
      } else {
        validEvents.push(normalized);
      }
    }

    const totalCorruptCount = storeCorruptRecordCount + itemCorruptCount;
    const degradedState: HistoryStoreState | null =
      storeIntegrity === 'CORRUPT_STATE'
        ? 'CORRUPT_STATE'
        : totalCorruptCount > 0
          ? 'INVALID_DATA'
          : storeIntegrity !== 'OK'
            ? storeIntegrity
            : null;

    if (degradedState !== null) {
      // Preserve last known P1 AND never let a partial P2/INFO read with the same
      // fingerprint downgrade or replace a proven OPEN P1 incident.
      const mergedByFp = new Map<string, SystemHealthEventRecord>();
      for (const item of validEvents) {
        const existing = mergedByFp.get(item.fingerprint);
        if (
          !existing ||
          PRIORITY_RANK[item.priority] < PRIORITY_RANK[existing.priority]
        ) {
          mergedByFp.set(item.fingerprint, item);
        }
      }

      const retainedP1Map = new Map<string, SystemHealthEventRecord>();
      for (const prevP1 of this.lastKnownOpenP1Events) {
        retainedP1Map.set(prevP1.fingerprint, prevP1);
        const current = mergedByFp.get(prevP1.fingerprint);
        if (!current || current.state !== 'OPEN' || current.priority !== 'P1') {
          mergedByFp.set(prevP1.fingerprint, prevP1);
        }
      }
      for (const item of mergedByFp.values()) {
        if (item.state === 'OPEN' && item.priority === 'P1') {
          retainedP1Map.set(item.fingerprint, item);
        }
      }
      this.lastKnownOpenP1Events = Array.from(retainedP1Map.values());
      return {
        historyState: degradedState,
        corruptRecordCount: totalCorruptCount,
        events: Array.from(mergedByFp.values()),
      };
    }

    this.lastKnownOpenP1Events = validEvents.filter(
      (e) => e.state === 'OPEN' && e.priority === 'P1',
    );
    return {
      historyState: 'OK',
      corruptRecordCount: 0,
      events: validEvents,
    };
  }

  async getSummary() {
    this.assertEnabled();
    const evaluationNowMs = this.clock();

    // Parallel: single-flight cached snapshot + ALWAYS fresh open events read!
    const [snapshotFetch, openEventsFetch] = await Promise.all([
      this.getOrFetchSnapshot(evaluationNowMs),
      this.readOpenEventsSafely(evaluationNowMs),
    ]);

    const { entry: cacheEntry, cached } = snapshotFetch;
    const {
      historyState,
      corruptRecordCount,
      events: openEvents,
    } = openEventsFetch;
    const snapshot = cacheEntry.snapshot;
    const snapshotState = cacheEntry.sourceState;

    const evaluatedSources: SourceFreshnessResult[] = (
      snapshot?.sources ?? []
    ).map((src) => evaluateSourceFreshness(src, evaluationNowMs));

    const presentedOpenEvents = openEvents.map((e) =>
      presentEventForApi(e, evaluationNowMs),
    );

    const backupResult = evaluateBackupMonitoring(
      snapshot?.backup ?? {
        backups: null,
        evidenceComplete: false,
      },
      evaluationNowMs,
    );
    const totalInvalidBackupRecords =
      (snapshot?.backupInvalidRecordCount ?? 0) +
      backupResult.rejectedRecordCount;

    const trafficResult = evaluateTrafficLatency(
      snapshot?.traffic ?? { businessRequestCount: null },
    );

    const serviceCheck = this.evaluateCompositeServices(
      snapshot,
      evaluationNowMs,
    );

    // Combine release digest mismatch event strictly for overall calculation without fabricating fake runbook.
    const extraOpenEvents: Array<{
      priority: PriorityLevel;
      reason: string;
      pic?: string | null;
      firstAction?: string | null;
      sinceUtc?: string | null;
      runbookRef?: string | null;
    }> = [];

    const externalProbeResult = evaluateExternalProbeStatus(
      snapshot?.externalProbe,
      evaluationNowMs,
    );
    const collectorErrors = snapshot?.collectorErrors ?? [];
    const hasCollectorErrors = collectorErrors.length > 0;
    const hostSourceEval = evaluatedSources.find(
      (s) => s.sourceId === 'windows-host-collector',
    );
    const hasHostReadError = collectorErrors.some((c) =>
      c.startsWith('HOST_SNAPSHOT_'),
    );
    // Single consistent host evidence eligibility policy matching collector:
    // Stale, corrupt, missing, or failed-read host snapshots NEVER fabricate new P1/P2
    // conclusions from old evidence (historical fields are preserved read-only).
    const hostEvidenceUsable =
      snapshotState === 'OK' &&
      !hasHostReadError &&
      hostSourceEval?.status === 'HEALTHY';
    const hostFallbackStatus: HealthStatus =
      hostSourceEval?.status === 'STALE' ? 'STALE' : 'UNKNOWN';

    const effectiveServicesStatus: HealthStatus = hostEvidenceUsable
      ? serviceCheck.status
      : hostFallbackStatus;
    const effectiveBackupStatus: HealthStatus = hostEvidenceUsable
      ? backupResult.overallStatus
      : hostFallbackStatus;
    const effectiveBackupForOverall = hostEvidenceUsable
      ? backupResult
      : {
          ...backupResult,
          overallStatus: hostFallbackStatus,
          priority: 'NONE' as PriorityLevel,
          pic: 'IT Infrastructure',
          reason:
            hostFallbackStatus === 'STALE'
              ? 'Bukti snapshot host telah kedaluwarsa; status backup historis tidak digunakan untuk eskalasi P1 baru.'
              : 'Bukti snapshot host gagal dibaca atau belum tersedia.',
          firstAction:
            'Periksa ketersediaan dan kesegaran kolektor snapshot host.',
        };

    if (externalProbeResult.status === 'CRITICAL') {
      extraOpenEvents.push({
        priority: 'P1',
        reason: externalProbeResult.reason,
        pic: 'SRE / Network',
        firstAction:
          'Periksa gateway eksternal, Nginx, dan konektivitas pengguna.',
        sinceUtc: externalProbeResult.measuredAtUtc,
        runbookRef: 'RUNBOOK-EXT-PROBE-01',
      });
    }

    if (
      hostEvidenceUsable &&
      serviceCheck.releaseDigestStatus === 'WARNING' &&
      serviceCheck.releaseReason
    ) {
      extraOpenEvents.push({
        priority: 'P2',
        reason: serviceCheck.releaseReason,
        pic: 'SRE / IT Infrastructure',
        firstAction:
          'Cocokkan digest image aktif terhadap release manifest resmi.',
        sinceUtc: null,
        runbookRef: 'RUNBOOK-RELEASE-01',
      });
    }

    const overall = evaluateOverallSystemHealth(
      {
        servicesStatus: effectiveServicesStatus,
        backup: effectiveBackupForOverall,
        sources: evaluatedSources,
        criticalSourceIds: [...SYSTEM_HEALTH_DEFAULT_CRITICAL_SOURCES],
        openEvents: [
          ...presentedOpenEvents.map((e) => ({
            priority: e.priority,
            reason: e.reason,
            pic: e.pic,
            firstAction: e.firstAction,
          })),
          ...extraOpenEvents,
        ],
        maintenanceActive: snapshot?.maintenanceActive === true,
      },
      evaluationNowMs,
    );

    // Enforce: history store failure OR invalid backup records can NEVER allow overall HEALTHY!
    let finalOverallStatus = overall.overallStatus;
    let finalPriority = overall.priority;
    let finalReason = overall.reason;
    let finalPic = overall.pic;
    let finalFirstAction = overall.firstAction;

    const hasHistoryDataQualityIssue =
      historyState !== 'OK' || corruptRecordCount > 0;
    const hasBackupDataQualityIssue =
      totalInvalidBackupRecords > 0 ||
      snapshot?.backup?.evidenceComplete !== true ||
      backupResult.overallStatus === 'UNKNOWN' ||
      backupResult.integrity.status === 'UNKNOWN';

    if (
      finalOverallStatus === 'HEALTHY' &&
      (hasHistoryDataQualityIssue ||
        totalInvalidBackupRecords > 0 ||
        hasCollectorErrors ||
        externalProbeResult.status === 'STALE' ||
        (externalProbeResult.status === 'UNKNOWN' &&
          snapshot?.externalProbe !== undefined))
    ) {
      finalOverallStatus =
        externalProbeResult.status === 'STALE' ? 'STALE' : 'UNKNOWN';
      finalPriority = 'NONE';
      finalPic = 'IT Infrastructure';
      finalReason = hasHistoryDataQualityIssue
        ? 'Penyimpanan riwayat kejadian gagal dibaca atau tidak valid.'
        : hasCollectorErrors
          ? 'Pembacaan atau penyimpanan terbaru dari salah satu collector mengalami gangguan.'
          : totalInvalidBackupRecords > 0
            ? 'Terdapat metadata backup yang tidak valid pada snapshot.'
            : externalProbeResult.reason;
      finalFirstAction = 'Periksa integritas dan ketersediaan sumber data.';
    }

    // Build topImpact STRICTLY from the exact winning issue (never borrow unrelated runbook/sinceUtc!).
    let topImpact: {
      priority: PriorityLevel;
      summary: string;
      sinceUtc: string | null;
      pic: string | null;
      firstAction: string | null;
      runbookRef: string | null;
    } | null = null;

    const p1OpenEvent = presentedOpenEvents.find((e) => e.priority === 'P1');
    const p2OpenEvent = presentedOpenEvents.find((e) => e.priority === 'P2');

    const findOpenP1ByLogicalId = (logicalId: string) =>
      presentedOpenEvents.find(
        (e) => e.priority === 'P1' && e.logicalId === logicalId,
      );

    if (hostEvidenceUsable && serviceCheck.status === 'CRITICAL') {
      const matchingCoreP1 =
        presentedOpenEvents.find(
          (e) =>
            e.priority === 'P1' &&
            (e.fingerprint.startsWith('fp:core-service') ||
              e.fingerprint.startsWith('fp:migrator:') ||
              e.fingerprint === 'fp:upload-readiness:failed'),
        ) ?? null;
      topImpact = {
        priority: 'P1',
        summary: serviceCheck.reason,
        sinceUtc: matchingCoreP1?.incidentStartedAtUtc ?? serviceCheck.sinceUtc,
        pic: serviceCheck.pic,
        firstAction: serviceCheck.firstAction,
        runbookRef: serviceCheck.runbookRef,
      };
    } else if (
      hostEvidenceUsable &&
      backupResult.overallStatus === 'CRITICAL'
    ) {
      let backupCritSinceUtc: string | null = null;
      if (backupResult.integrity.status === 'FAILED') {
        backupCritSinceUtc =
          findOpenP1ByLogicalId('backup-integrity')?.incidentStartedAtUtc ??
          backupResult.integrity.latestFailureAtUtc;
      } else if (backupResult.independentCopy.status === 'FAILED') {
        const proofVerified =
          snapshot?.backup?.independentCopyProof?.verifiedAt != null
            ? parseStrictUtcTimestamp(
                snapshot.backup.independentCopyProof.verifiedAt,
                evaluationNowMs,
              )
            : null;
        backupCritSinceUtc =
          findOpenP1ByLogicalId('backup-independent-integrity')
            ?.incidentStartedAtUtc ??
          (proofVerified?.ok ? proofVerified.isoUtc : null);
      } else if (
        !backupResult.latestValidLocalPoint.withinRpoWindow &&
        backupResult.latestValidLocalPoint.sourceCreatedAtUtc
      ) {
        const parsedLocal = parseStrictUtcTimestamp(
          backupResult.latestValidLocalPoint.sourceCreatedAtUtc,
          evaluationNowMs,
        );
        backupCritSinceUtc =
          findOpenP1ByLogicalId('backup-local-rpo')?.incidentStartedAtUtc ??
          (parsedLocal.ok
            ? new Date(parsedLocal.ms + RPO_POLICY_MS).toISOString()
            : null);
      } else if (backupResult.backupFailure.failureVisible) {
        backupCritSinceUtc =
          findOpenP1ByLogicalId('backup-execution')?.incidentStartedAtUtc ??
          backupResult.backupFailure.failedAtUtc;
      }
      topImpact = {
        priority: 'P1',
        summary: backupResult.reason,
        sinceUtc: backupCritSinceUtc,
        pic: backupResult.pic,
        firstAction: backupResult.firstAction,
        runbookRef: 'RUNBOOK-BKP-01',
      };
    } else if (externalProbeResult.status === 'CRITICAL') {
      topImpact = {
        priority: 'P1',
        summary: externalProbeResult.reason,
        sinceUtc:
          findOpenP1ByLogicalId('external-user-probe')?.incidentStartedAtUtc ??
          externalProbeResult.measuredAtUtc,
        pic: 'SRE / Network',
        firstAction:
          'Periksa gateway eksternal, Nginx, dan konektivitas pengguna.',
        runbookRef: 'RUNBOOK-EXT-PROBE-01',
      };
    } else if (p1OpenEvent) {
      topImpact = {
        priority: 'P1',
        summary: p1OpenEvent.reason,
        sinceUtc: p1OpenEvent.incidentStartedAtUtc,
        pic: p1OpenEvent.pic,
        firstAction: p1OpenEvent.firstAction,
        runbookRef: p1OpenEvent.runbookRef,
      };
    } else if (hostEvidenceUsable && backupResult.overallStatus === 'WARNING') {
      let warningSinceUtc: string | null = null;
      if (
        backupResult.backupFailure.failureVisible &&
        backupResult.backupFailure.failedAtUtc
      ) {
        warningSinceUtc = backupResult.backupFailure.failedAtUtc;
      } else if (
        backupResult.automaticSchedule.isOverdue &&
        backupResult.automaticSchedule.latestValidAtUtc
      ) {
        // Overdue starts strictly AFTER the 6-hour RPO deadline (e.g. 13:08 WIB -> 19:08 WIB).
        const parsedLatest = parseStrictUtcTimestamp(
          backupResult.automaticSchedule.latestValidAtUtc,
          evaluationNowMs,
        );
        if (parsedLatest.ok) {
          warningSinceUtc = new Date(
            parsedLatest.ms + RPO_POLICY_MS,
          ).toISOString();
        }
      }
      topImpact = {
        priority: 'P2',
        summary: backupResult.reason,
        sinceUtc: warningSinceUtc,
        pic: backupResult.pic,
        firstAction: backupResult.firstAction,
        runbookRef: backupResult.automaticSchedule.isOverdue
          ? 'RUNBOOK-BKP-AUTO-01'
          : null,
      };
    } else if (p2OpenEvent) {
      topImpact = {
        priority: 'P2',
        summary: p2OpenEvent.reason,
        sinceUtc: p2OpenEvent.incidentStartedAtUtc,
        pic: p2OpenEvent.pic,
        firstAction: p2OpenEvent.firstAction,
        runbookRef: p2OpenEvent.runbookRef,
      };
    } else if (
      hostEvidenceUsable &&
      serviceCheck.releaseDigestStatus === 'WARNING'
    ) {
      const releaseExtra = extraOpenEvents.find(
        (e) => e.runbookRef === 'RUNBOOK-RELEASE-01',
      );
      topImpact = {
        priority: 'P2',
        summary:
          releaseExtra?.reason ??
          serviceCheck.releaseReason ??
          'Digest image atau penunjuk rilis tidak sesuai manifest rilis.',
        sinceUtc: null,
        pic: releaseExtra?.pic ?? 'SRE / IT Infrastructure',
        firstAction:
          releaseExtra?.firstAction ??
          'Cocokkan digest image aktif terhadap release manifest resmi.',
        runbookRef: 'RUNBOOK-RELEASE-01',
      };
    } else if (hostEvidenceUsable && serviceCheck.status === 'WARNING') {
      topImpact = {
        priority: 'P2',
        summary: serviceCheck.reason,
        sinceUtc: serviceCheck.sinceUtc,
        pic: serviceCheck.pic,
        firstAction: serviceCheck.firstAction,
        runbookRef: serviceCheck.runbookRef,
      };
    } else if (finalOverallStatus !== 'HEALTHY') {
      topImpact = {
        priority: finalPriority,
        summary: finalReason,
        sinceUtc: null,
        pic: finalPic,
        firstAction: finalFirstAction,
        runbookRef: null,
      };
    }

    const combinedSourceQuality =
      snapshotState !== 'OK' ||
      hasHistoryDataQualityIssue ||
      hasBackupDataQualityIssue ||
      hasCollectorErrors ||
      serviceCheck.observationDegraded
        ? overall.dimensions.sourceQuality === 'UNKNOWN'
          ? 'UNKNOWN'
          : 'PARTIAL'
        : overall.dimensions.sourceQuality;

    return {
      success: true,
      meta: {
        schemaVersion: '1.0.0',
        generatedAtUtc: overall.evaluationNowUtc,
        cached,
        snapshotFetchedAtUtc: new Date(cacheEntry.fetchedAtMs).toISOString(),
        readOnly: true,
        sourceState: snapshotState,
        historyState,
        dataQuality: {
          overall: combinedSourceQuality,
          snapshotProvider: snapshotState,
          historyStore: historyState,
          corruptRecordCount,
          rejectedBackupRecordCount: totalInvalidBackupRecords,
          collectorErrors,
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
        overallStatus: finalOverallStatus,
        overallReason: finalReason,
        priority: finalPriority,
        topImpact,
        dimensions: {
          services: {
            status: effectiveServicesStatus,
            servicesObservationState:
              snapshot?.servicesObservationState ??
              (serviceCheck.observationDegraded ? 'UNKNOWN' : 'OBSERVED'),
            coreServicesRunning: {
              value: snapshot?.coreServicesRunning ?? null,
              total: snapshot?.coreServicesTotal ?? 4,
              unit: 'service',
            },
            coreServicesHealthy: {
              value: snapshot?.coreServicesHealthy ?? null,
              total: snapshot?.coreServicesTotal ?? 4,
              unit: 'service',
            },
            serviceDetails: snapshot?.serviceDetails ?? [],
            oneShotJobs: snapshot?.oneShotJobs ?? [],
            apiLatencyP95: {
              value: trafficResult.p95Ms,
              unit: 'ms',
              trafficState: trafficResult.trafficState,
              label: trafficResult.label,
              businessRequestCount: trafficResult.businessRequestCount,
              probeRequestCount: trafficResult.probeRequestCount,
              latencySampleCount: snapshot?.traffic?.latencySampleCount ?? null,
              p95Sampled: snapshot?.traffic?.p95Sampled === true,
            },
            uploadReadinessEvidence: {
              status: serviceCheck.uploadStatus,
              writable: snapshot?.uploadReadinessEvidence?.writable ?? null,
              measuredAtUtc: serviceCheck.uploadMeasuredUtc,
              validUntilUtc: serviceCheck.uploadValidUntilUtc,
            },
            maintenanceActive: overall.maintenanceActive,
          },
          dataProtection: {
            status: effectiveBackupStatus,
            priority: hostEvidenceUsable ? backupResult.priority : 'NONE',
            noAutoRestore: backupResult.noAutoRestore,
            automaticSchedule: backupResult.automaticSchedule,
            latestValidLocalPoint: backupResult.latestValidLocalPoint,
            backupFailure: backupResult.backupFailure,
            integrity: backupResult.integrity,
            independentCopy: backupResult.independentCopy,
            rtoGovernance: backupResult.rtoGovernance,
            selectionWindowNote: backupResult.selectionWindowNote,
            rejectedRecordCount: totalInvalidBackupRecords,
          },
          externalProbe: externalProbeResult,
          storage: snapshot?.storage ?? {
            status: 'UNKNOWN',
            freePercent: null,
            freeBytes: null,
          },
          releaseIdentity: {
            activePointerSha: snapshot?.release?.activePointerSha ?? null,
            releaseManifestSha: snapshot?.release?.releaseManifestSha ?? null,
            runningDigestMatch:
              snapshot?.release?.runningDigestMatch ?? 'UNKNOWN',
            status: serviceCheck.releaseDigestStatus,
            backupManifestVersionIgnored: true,
          },
        },
      },
    };
  }

  async getTrends(query: SystemHealthTrendsQueryDto) {
    this.assertEnabled();
    const evaluationNowMs = this.clock();
    const range = query.range ?? '24h';
    const timeoutMs = this.getSourceTimeoutMs();

    const res = await withTimeout(
      this.historyStore.getTrends(range, evaluationNowMs),
      timeoutMs,
    );

    if (
      !res.ok ||
      !isPlainObject(res.value) ||
      !Array.isArray(res.value.series)
    ) {
      return {
        success: true,
        meta: {
          schemaVersion: '1.0.0',
          generatedAtUtc: new Date(evaluationNowMs).toISOString(),
          requestedRange: range,
          availableFromUtc: null,
          availableToUtc: null,
          sourceState: !res.ok ? res.reason : 'INVALID_DATA',
          probeTrafficExcluded: true,
          readOnly: true,
        },
        data: { series: [] },
      };
    }

    let corruptCount = 0;
    const sanitizedSeries: SystemHealthTrendSeriesRecord[] = [];
    let minMs: number | null = null;
    let maxMs: number | null = null;

    for (const rawEntry of res.value.series) {
      const normalized = validateAndNormalizeTrendSeries(
        rawEntry,
        evaluationNowMs,
      );
      corruptCount += normalized.corruptPointCount;
      if (!normalized.series) continue;
      sanitizedSeries.push(normalized.series);
      for (const pt of normalized.series.points) {
        const parsed = parseStrictUtcTimestamp(
          pt.measuredAtUtc,
          evaluationNowMs,
        );
        if (parsed.ok) {
          if (minMs === null || parsed.ms < minMs) minMs = parsed.ms;
          if (maxMs === null || parsed.ms > maxMs) maxMs = parsed.ms;
        }
      }
    }

    const storeState =
      res.value.integrityState !== undefined
        ? sanitizeHistoryStoreState(res.value.integrityState)
        : 'OK';
    const finalSourceState: HistoryStoreState =
      corruptCount > 0 ? 'INVALID_DATA' : storeState;

    return {
      success: true,
      meta: {
        schemaVersion: '1.0.0',
        generatedAtUtc: new Date(evaluationNowMs).toISOString(),
        requestedRange: range,
        availableFromUtc: minMs !== null ? new Date(minMs).toISOString() : null,
        availableToUtc: maxMs !== null ? new Date(maxMs).toISOString() : null,
        retentionDays: safeFiniteNumber(res.value.retentionDays) ?? 90,
        sourceState: finalSourceState,
        capacityInfo: sanitizeCapacityInfo(res.value.capacityInfo),
        probeTrafficExcluded: true,
        readOnly: true,
      },
      data: {
        series: sanitizedSeries,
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

    const res = await withTimeout(
      this.historyStore.getEvents(
        { page, limit, status, priority: query.priority },
        evaluationNowMs,
      ),
      timeoutMs,
    );

    if (
      !res.ok ||
      !isPlainObject(res.value) ||
      !Array.isArray(res.value.items)
    ) {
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
          sourceState: !res.ok ? res.reason : 'INVALID_DATA',
          readOnly: true,
          actionsDeferred: ['ACKNOWLEDGE', 'RESOLVE'],
        },
        data: { items: [] },
      };
    }

    let corruptCount = 0;
    const validItems: SystemHealthEventRecord[] = [];
    for (const rawItem of res.value.items) {
      const normalized = validateAndNormalizeEventRecord(
        rawItem,
        evaluationNowMs,
      );
      if (!normalized) {
        corruptCount += 1;
      } else {
        validItems.push(normalized);
      }
    }

    const totalItems =
      safeFiniteNumber(res.value.totalItems) ?? validItems.length;
    const totalPages = totalItems === 0 ? 0 : Math.ceil(totalItems / limit);
    const storeState =
      res.value.integrityState !== undefined
        ? sanitizeHistoryStoreState(res.value.integrityState)
        : 'OK';
    const finalSourceState: HistoryStoreState =
      corruptCount > 0 ? 'INVALID_DATA' : storeState;

    return {
      success: true,
      meta: {
        schemaVersion: '1.0.0',
        generatedAtUtc: new Date(evaluationNowMs).toISOString(),
        pagination: {
          page,
          limit,
          maxLimit: 100,
          totalItems,
          totalPages,
        },
        retentionDays: safeFiniteNumber(res.value.retentionDays) ?? 90,
        sourceState: finalSourceState,
        capacityInfo: sanitizeCapacityInfo(res.value.capacityInfo),
        readOnly: true,
        actionsDeferred: ['ACKNOWLEDGE', 'RESOLVE'],
      },
      data: {
        items: validItems.map((item) =>
          presentEventForApi(item, evaluationNowMs),
        ),
      },
    };
  }
}

export { sanitizeControlledText, sanitizePic, sanitizeRunbookRef };
