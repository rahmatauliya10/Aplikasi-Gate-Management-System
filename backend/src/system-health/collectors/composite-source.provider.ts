import {
  Injectable,
  Logger,
  type OnModuleDestroy,
  type OnModuleInit,
} from '@nestjs/common';
import {
  evaluateSourceFreshness,
  type SourceFreshnessInput,
} from '../system-health-indicators.util';
import type {
  SystemHealthHistoryStore,
  SystemHealthSnapshot,
  SystemHealthSourceProvider,
} from '../system-health.types';
import { AppTelemetryCollector } from './app-telemetry.collector';
import {
  ExternalUserProbeCollector,
  type ProbeObserverPerspective,
} from './external-user-probe.collector';
import {
  DEFAULT_HOST_SNAPSHOT_FILENAME,
  FileSnapshotReader,
  type ParsedHostSnapshot,
} from './file-snapshot.reader';
import {
  buildOperationalFindings,
  evaluateBackupMonitoring,
  findingToEventRecord,
} from './monitoring-findings.util';

export const DEFAULT_COLLECTOR_INTERVAL_MS = 60_000;
export const DEFAULT_HOST_MAX_AGE_MS = 180_000;

export interface CompositeCollectorOptions {
  enabled?: boolean;
  intervalMs?: number;
  telemetry?: AppTelemetryCollector;
  hostReader?: FileSnapshotReader | null;
  externalProbe?: ExternalUserProbeCollector | null;
  historyStore?: SystemHealthHistoryStore | null;
  clock?: () => number;
}

function emptyUnknownSnapshot(): SystemHealthSnapshot {
  return {
    sources: [],
    servicesStatus: 'UNKNOWN',
    coreServicesRunning: null,
    coreServicesHealthy: null,
    coreServicesTotal: 4,
    serviceDetails: [],
    oneShotJobs: [],
    traffic: null,
    uploadReadinessEvidence: null,
    storage: null,
    externalProbe: null,
    collectorErrors: [],
    maintenanceActive: false,
    backup: {
      backups: null,
      evidenceComplete: false,
      independentCopyProof: null,
      restoreDrill: null,
    },
    backupInvalidRecordCount: 0,
    release: null,
  };
}

function buildProbeFromEnv(clock: () => number): ExternalUserProbeCollector {
  const targetUrl = process.env.SYSTEM_HEALTH_PROBE_URL?.trim() || null;
  const allowedTargets = (process.env.SYSTEM_HEALTH_PROBE_ALLOWED_URLS || '')
    .split(',')
    .map((u) => u.trim())
    .filter(Boolean);
  const rawPerspective =
    process.env.SYSTEM_HEALTH_PROBE_PERSPECTIVE?.trim().toUpperCase() || '';
  const observerPerspective: ProbeObserverPerspective =
    rawPerspective === 'EXTERNAL_INDEPENDENT' ||
    rawPerspective === 'LOCAL_SAME_HOST'
      ? rawPerspective
      : 'UNCONFIGURED';
  return new ExternalUserProbeCollector({
    targetUrl,
    allowedTargets,
    observerPerspective,
    clock,
  });
}

/**
 * Isolated read-only SystemHealthSourceProvider combining:
 * 1. `app-telemetry` (in-memory, exact counts + bounded samples, PII-free)
 * 2. `windows-host-collector` (containment-safe file snapshot reader)
 * 3. `external-user-probe` (strict allowlist read-only probe, bounded streaming read)
 *
 * Guarantees:
 * - `readSnapshot()` returns ONLY the latest immutable in-memory snapshot (zero I/O inside GET!).
 * - `collectOnce()` never rejects and isolates failures across sources, trend writes, and event writes.
 * - Background timer runs ONLY when BOTH SYSTEM_HEALTH_ENABLED and SYSTEM_HEALTH_COLLECTOR_ENABLED are 'true'.
 * - `stop()` / `onModuleDestroy()` abort in-flight probes and increment lifecycle generation so late
 *   operations never overwrite snapshots or write history after shutdown.
 */
@Injectable()
export class CompositeSystemHealthSourceProvider
  implements SystemHealthSourceProvider, OnModuleInit, OnModuleDestroy
{
  private readonly logger = new Logger(
    CompositeSystemHealthSourceProvider.name,
  );
  private readonly enabled: boolean;
  private readonly intervalMs: number;
  private readonly telemetry: AppTelemetryCollector;
  private readonly hostReader: FileSnapshotReader | null;
  private readonly externalProbe: ExternalUserProbeCollector | null;
  private readonly historyStore: SystemHealthHistoryStore | null;
  private readonly clock: () => number;

  private currentSnapshot: SystemHealthSnapshot = emptyUnknownSnapshot();
  private timer: NodeJS.Timeout | null = null;
  private collecting = false;
  private lifecycleGen = 0;
  private stoppedExplicitly = false;
  private activeProbeAbort: AbortController | null = null;
  private eventSeq = 0;

  constructor(options: CompositeCollectorOptions = {}) {
    this.enabled =
      typeof options.enabled === 'boolean'
        ? options.enabled
        : process.env.SYSTEM_HEALTH_ENABLED === 'true' &&
          process.env.SYSTEM_HEALTH_COLLECTOR_ENABLED === 'true';
    this.intervalMs =
      typeof options.intervalMs === 'number' && options.intervalMs >= 5_000
        ? Math.floor(options.intervalMs)
        : DEFAULT_COLLECTOR_INTERVAL_MS;
    this.clock = options.clock ?? (() => Date.now());
    this.telemetry =
      options.telemetry ?? new AppTelemetryCollector({ clock: this.clock });

    const snapshotDir = process.env.SYSTEM_HEALTH_SNAPSHOT_DIR?.trim();
    const snapshotFile =
      process.env.SYSTEM_HEALTH_SNAPSHOT_FILE?.trim() ||
      DEFAULT_HOST_SNAPSHOT_FILENAME;
    this.hostReader =
      options.hostReader !== undefined
        ? options.hostReader
        : snapshotDir
          ? new FileSnapshotReader(snapshotDir, snapshotFile, {
              expectedSourceId: 'windows-host-collector',
            })
          : null;

    this.externalProbe =
      options.externalProbe !== undefined
        ? options.externalProbe
        : buildProbeFromEnv(this.clock);

    this.historyStore = options.historyStore ?? null;
  }

  onModuleInit(): void {
    if (!this.enabled) return;
    this.start();
  }

  onModuleDestroy(): void {
    this.stop();
  }

  isEnabled(): boolean {
    return this.enabled;
  }

  isRunning(): boolean {
    return this.timer !== null;
  }

  start(): void {
    if (!this.enabled || this.timer !== null) return;
    this.stoppedExplicitly = false;
    this.lifecycleGen += 1;
    this.timer = setInterval(() => {
      void this.collectOnce().catch(() => {
        // Guaranteed zero unhandled promise rejections from background timer.
      });
    }, this.intervalMs);
    if (typeof this.timer.unref === 'function') {
      this.timer.unref();
    }
  }

  stop(): void {
    this.stoppedExplicitly = true;
    this.lifecycleGen += 1;
    if (this.timer !== null) {
      clearInterval(this.timer);
      this.timer = null;
    }
    if (this.activeProbeAbort) {
      try {
        this.activeProbeAbort.abort();
      } catch {
        // ignore abort errors
      }
      this.activeProbeAbort = null;
    }
  }

  /**
   * Read-only snapshot access for GET endpoints (zero filesystem scan, zero OS command, zero history write).
   */
  async readSnapshot(): Promise<SystemHealthSnapshot> {
    if (!this.enabled) {
      return emptyUnknownSnapshot();
    }
    return this.currentSnapshot;
  }

  private recordEvaluatedIncidentsAndTrends(
    snapshot: SystemHealthSnapshot,
    nowMs: number,
    expectedGen: number,
    includeHostFindings: boolean,
  ): string[] {
    const errors: string[] = [];
    const store = this.historyStore;
    if (!store || this.stoppedExplicitly || expectedGen !== this.lifecycleGen) {
      return errors;
    }

    const nowIso = new Date(nowMs).toISOString();

    // 1. Trend recording — isolated so a trend write failure NEVER skips P1 event recording!
    if (typeof store.recordTrendPoint === 'function' && snapshot.traffic) {
      try {
        const hasTraffic =
          typeof snapshot.traffic.businessRequestCount === 'number' &&
          snapshot.traffic.businessRequestCount > 0;
        store.recordTrendPoint(
          {
            logicalId: 'api-latency-p95',
            label: 'Latensi API Bisnis (P95)',
            unit: 'ms',
            storageLayer: 'APPLICATION',
            sourceId: 'app-telemetry',
          },
          {
            measuredAtUtc: nowIso,
            receivedAtUtc: nowIso,
            value: hasTraffic ? (snapshot.traffic.p95Ms ?? null) : null,
            trafficState: hasTraffic ? 'ACTIVE' : 'NO_TRAFFIC',
            isProbe: false,
            sampleCount: snapshot.traffic.businessRequestCount ?? 0,
          },
          nowMs,
        );
      } catch {
        errors.push('HISTORY_TREND_WRITE_FAILED');
        this.logger.warn(
          'Gagal mencatat tren monitoring; evaluasi insiden tetap dilanjutkan.',
        );
      }
    }

    if (this.stoppedExplicitly || expectedGen !== this.lifecycleGen) {
      return errors;
    }

    // 2. Distinct incident recording (shared single policy helper; preserves ALL P1 + P2 simultaneously!)
    if (typeof store.recordEvent === 'function') {
      let backupEval;
      try {
        backupEval = evaluateBackupMonitoring(
          snapshot.backup ?? { backups: null, evidenceComplete: false },
          nowMs,
        );
      } catch {
        errors.push('BACKUP_EVAL_FAILED');
        return errors;
      }

      const findings = buildOperationalFindings(snapshot, backupEval, nowMs, {
        includeHostFindings,
      });
      for (const finding of findings) {
        if (this.stoppedExplicitly || expectedGen !== this.lifecycleGen) break;
        try {
          const record = findingToEventRecord(
            finding,
            `EVT-COL-${nowMs}-${++this.eventSeq}`,
            nowIso,
          );
          store.recordEvent(record, nowMs);
        } catch {
          errors.push('HISTORY_EVENT_WRITE_FAILED');
          this.logger.warn(`Gagal mencatat insiden ${finding.logicalId}.`);
        }
      }
    }

    return errors;
  }

  /**
   * Executes one isolated collection cycle outside GET requests.
   * Never throws or leaves unhandled rejections. Respects stop()/onModuleDestroy() lifecycle generation.
   */
  async collectOnce(): Promise<SystemHealthSnapshot> {
    if (!this.enabled || this.stoppedExplicitly || this.collecting) {
      return this.currentSnapshot;
    }
    const gen = this.lifecycleGen;
    this.collecting = true;
    const nowMs = this.clock();
    const nowIso = new Date(nowMs).toISOString();
    const collectorErrors: string[] = [];

    try {
      const sources: SourceFreshnessInput[] = [];

      // 1. app-telemetry
      let traffic: SystemHealthSnapshot['traffic'] = null;
      let maintenanceActive = false;
      try {
        const tel = this.telemetry.readSnapshot(nowMs);
        sources.push(tel.source);
        traffic = tel.traffic;
        maintenanceActive = tel.maintenanceActive;
      } catch {
        collectorErrors.push('TELEMETRY_READ_FAILED');
        sources.push({
          sourceId: 'app-telemetry',
          measuredAt: null,
          receivedAt: nowIso,
          validUntil: null,
        });
      }

      // 2. windows-host-collector (separates latest read state from preserved snapshot freshness!)
      let hostSnap: ParsedHostSnapshot | null = null;
      let hostReadSucceeded = false;
      let hostSourceInput: SourceFreshnessInput | null = null;
      if (this.hostReader) {
        try {
          const readRes = this.hostReader.read(nowMs);
          if (readRes.ok) {
            hostReadSucceeded = true;
            hostSnap = readRes.snapshot;
            hostSourceInput = {
              sourceId: 'windows-host-collector',
              measuredAt: hostSnap.measuredAtUtc,
              receivedAt: nowIso,
              validUntil: hostSnap.validUntilUtc,
              maxAgeMs: hostSnap.maxAgeMs ?? DEFAULT_HOST_MAX_AGE_MS,
            };
            sources.push(hostSourceInput);
          } else {
            collectorErrors.push(`HOST_SNAPSHOT_${readRes.reason}`);
            hostSnap = readRes.previousSnapshot;
            sources.push({
              sourceId: 'windows-host-collector',
              measuredAt: hostSnap ? hostSnap.measuredAtUtc : null,
              receivedAt: nowIso,
              validUntil: hostSnap ? hostSnap.validUntilUtc : null,
              maxAgeMs: hostSnap?.maxAgeMs ?? DEFAULT_HOST_MAX_AGE_MS,
            });
          }
        } catch {
          collectorErrors.push('HOST_SNAPSHOT_READ_ERROR');
          sources.push({
            sourceId: 'windows-host-collector',
            measuredAt: null,
            receivedAt: nowIso,
            validUntil: null,
          });
        }
      } else {
        sources.push({
          sourceId: 'windows-host-collector',
          measuredAt: null,
          receivedAt: nowIso,
          validUntil: null,
        });
      }

      // 3. external-user-probe (abortable on stop()/shutdown!)
      let externalProbe: SystemHealthSnapshot['externalProbe'] = null;
      if (this.externalProbe) {
        const probeController = new AbortController();
        this.activeProbeAbort = probeController;
        try {
          const probeRes = await this.externalProbe.runProbe(
            probeController.signal,
          );
          if (this.stoppedExplicitly || gen !== this.lifecycleGen) {
            return this.currentSnapshot;
          }
          sources.push(probeRes.source);
          externalProbe = {
            status: probeRes.status,
            observerPerspective: probeRes.observerPerspective,
            measuredAt: probeRes.source.measuredAt,
            validUntil: probeRes.source.validUntil,
            httpStatus: probeRes.httpStatus,
            latencyMs: probeRes.latencyMs,
            reason: probeRes.reason,
            failureCode: probeRes.failureCode,
          };
        } catch {
          if (this.stoppedExplicitly || gen !== this.lifecycleGen) {
            return this.currentSnapshot;
          }
          collectorErrors.push('EXTERNAL_PROBE_ERROR');
          sources.push({
            sourceId: 'external-user-probe',
            measuredAt: null,
            receivedAt: nowIso,
            validUntil: null,
          });
          externalProbe = {
            status: 'UNKNOWN',
            observerPerspective: 'UNCONFIGURED',
            measuredAt: null,
            validUntil: null,
            httpStatus: null,
            latencyMs: null,
            reason: 'Adapter probe mengalami kegagalan internal.',
            failureCode: 'PROBE_EXCEPTION',
          };
        } finally {
          if (this.activeProbeAbort === probeController) {
            this.activeProbeAbort = null;
          }
        }
      } else {
        sources.push({
          sourceId: 'external-user-probe',
          measuredAt: null,
          receivedAt: nowIso,
          validUntil: null,
        });
      }

      // Re-check lifecycle guard after async probe before publishing snapshot or writing history!
      if (this.stoppedExplicitly || gen !== this.lifecycleGen) {
        return this.currentSnapshot;
      }

      // Finding 06: use actual completion timestamp AFTER external probe finishes
      // so detectedAtUtc never precedes probe measurement or incident start!
      const postProbeNowMs = Math.max(nowMs, this.clock());
      const hostFreshAtEval =
        hostReadSucceeded &&
        hostSourceInput !== null &&
        evaluateSourceFreshness(hostSourceInput, postProbeNowMs).status ===
          'HEALTHY';

      const candidateSnapshot: SystemHealthSnapshot = {
        sources: Object.freeze(sources) as SourceFreshnessInput[],
        servicesStatus: hostSnap?.servicesStatus ?? 'UNKNOWN',
        servicesObservationState: hostSnap?.servicesObservationState,
        coreServicesRunning: hostSnap?.coreServicesRunning ?? null,
        coreServicesHealthy: hostSnap?.coreServicesHealthy ?? null,
        coreServicesTotal: hostSnap?.coreServicesTotal ?? 4,
        serviceDetails: hostSnap?.serviceDetails ?? [],
        oneShotJobs: hostSnap?.oneShotJobs ?? [],
        traffic,
        uploadReadinessEvidence: hostSnap?.uploadReadinessEvidence ?? null,
        storage: hostSnap?.storage ?? null,
        externalProbe,
        collectorErrors: [...collectorErrors],
        maintenanceActive,
        backup: hostSnap?.backup ?? {
          backups: null,
          evidenceComplete: false,
          independentCopyProof: null,
          restoreDrill: null,
        },
        backupInvalidRecordCount: hostSnap?.backupInvalidRecordCount ?? 0,
        release: hostSnap?.release ?? null,
      };

      const historyErrors = this.recordEvaluatedIncidentsAndTrends(
        candidateSnapshot,
        postProbeNowMs,
        gen,
        hostFreshAtEval,
      );
      if (this.stoppedExplicitly || gen !== this.lifecycleGen) {
        return this.currentSnapshot;
      }

      const mergedErrors = [...collectorErrors, ...historyErrors];
      const finalSnapshot: SystemHealthSnapshot = Object.freeze({
        ...candidateSnapshot,
        collectorErrors: Object.freeze(mergedErrors) as string[],
      });

      this.currentSnapshot = finalSnapshot;
      return finalSnapshot;
    } finally {
      this.collecting = false;
    }
  }
}
