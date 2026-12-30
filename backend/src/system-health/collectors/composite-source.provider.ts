import {
  Injectable,
  type OnModuleDestroy,
  type OnModuleInit,
} from '@nestjs/common';
import {
  evaluateBackupMonitoring,
  evaluateOverallSystemHealth,
  evaluateSourceFreshness,
  type SourceFreshnessInput,
} from '../system-health-indicators.util';
import {
  SYSTEM_HEALTH_DEFAULT_CRITICAL_SOURCES,
  type SystemHealthEventRecord,
  type SystemHealthHistoryStore,
  type SystemHealthSnapshot,
  type SystemHealthSourceProvider,
} from '../system-health.types';
import { AppTelemetryCollector } from './app-telemetry.collector';
import { ExternalUserProbeCollector } from './external-user-probe.collector';
import {
  DEFAULT_HOST_SNAPSHOT_FILENAME,
  FileSnapshotReader,
  type ParsedHostSnapshot,
} from './file-snapshot.reader';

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
    coreServicesTotal: 4,
    oneShotJobs: [],
    traffic: null,
    uploadReadinessEvidence: null,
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

function makeIncidentFingerprint(logicalId: string, priority: string): string {
  return `fp:${logicalId}:${priority}`;
}

/**
 * Isolated read-only SystemHealthSourceProvider combining:
 * 1. `app-telemetry` (in-memory, PII-free)
 * 2. `windows-host-collector` (containment-safe file snapshot reader)
 * 3. `external-user-probe` (strict allowlist read-only probe)
 *
 * Critical guarantees:
 * - `readSnapshot()` returns ONLY the latest immutable in-memory snapshot (zero I/O inside GET!).
 * - `collectOnce()` runs outside GET endpoints and NEVER crashes backend startup on failure.
 * - Background timer is disabled unless `SYSTEM_HEALTH_COLLECTOR_ENABLED === 'true'` and cleaned up on destroy.
 * - Missing/failed sources NEVER auto-close existing OPEN P1 incidents.
 */
@Injectable()
export class CompositeSystemHealthSourceProvider
  implements SystemHealthSourceProvider, OnModuleInit, OnModuleDestroy
{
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
  private eventSeq = 0;

  constructor(options: CompositeCollectorOptions = {}) {
    this.enabled =
      typeof options.enabled === 'boolean'
        ? options.enabled
        : process.env.SYSTEM_HEALTH_COLLECTOR_ENABLED === 'true';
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
          ? new FileSnapshotReader(snapshotDir, snapshotFile)
          : null;

    this.externalProbe =
      options.externalProbe !== undefined
        ? options.externalProbe
        : new ExternalUserProbeCollector({ clock: this.clock });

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
    this.timer = setInterval(() => {
      void this.collectOnce();
    }, this.intervalMs);
    if (typeof this.timer.unref === 'function') {
      this.timer.unref();
    }
  }

  stop(): void {
    if (this.timer !== null) {
      clearInterval(this.timer);
      this.timer = null;
    }
  }

  /**
   * Read-only snapshot access for GET endpoints (ZERO filesystem scan, ZERO OS command, ZERO history write).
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
  ): void {
    const store = this.historyStore;
    if (!store) return;

    const nowIso = new Date(nowMs).toISOString();

    // 1. Append business API P95 trend point (NO_TRAFFIC keeps value = null)
    if (typeof store.recordTrendPoint === 'function' && snapshot.traffic) {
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
          value:
            snapshot.traffic.businessRequestCount &&
            snapshot.traffic.businessRequestCount > 0
              ? (snapshot.traffic.p95Ms ?? null)
              : null,
          trafficState:
            snapshot.traffic.businessRequestCount &&
            snapshot.traffic.businessRequestCount > 0
              ? 'ACTIVE'
              : 'NO_TRAFFIC',
          isProbe: false,
          sampleCount: snapshot.traffic.businessRequestCount ?? 0,
        },
        nowMs,
      );
    }

    // 2. Evaluate backup & freshness and record deduplicated OPEN incidents (never close on missing data!)
    if (typeof store.recordEvent !== 'function') return;

    const backupEval = evaluateBackupMonitoring(
      snapshot.backup ?? { backups: null, evidenceComplete: false },
      nowMs,
    );
    const freshnessResults = (snapshot.sources ?? []).map((src) =>
      evaluateSourceFreshness(src, nowMs),
    );
    const overall = evaluateOverallSystemHealth(
      {
        servicesStatus: snapshot.servicesStatus ?? 'UNKNOWN',
        backup: backupEval,
        sources: freshnessResults,
        criticalSourceIds: [...SYSTEM_HEALTH_DEFAULT_CRITICAL_SOURCES],
        openEvents: [],
      },
      nowMs,
    );

    const priority =
      backupEval.priority === 'P1'
        ? 'P1'
        : backupEval.priority === 'P2'
          ? 'P2'
          : overall.priority === 'P1'
            ? 'P1'
            : overall.priority === 'P2'
              ? 'P2'
              : null;

    if (priority) {
      const event: SystemHealthEventRecord = {
        eventId: `EVT-COL-${nowMs}-${++this.eventSeq}`,
        fingerprint: makeIncidentFingerprint(
          backupEval.priority !== 'NONE'
            ? 'backup-protection'
            : 'system-health',
          priority,
        ),
        logicalId:
          backupEval.priority !== 'NONE'
            ? 'backup-protection'
            : 'system-health',
        priority,
        state: 'OPEN',
        metricValue: null,
        unit: 'status',
        reason:
          backupEval.priority !== 'NONE' ? backupEval.reason : overall.reason,
        firstDetectedAtUtc: nowIso,
        incidentStartedAtUtc:
          backupEval.automaticSchedule.isOverdue &&
          backupEval.automaticSchedule.latestValidAtUtc
            ? new Date(
                Date.parse(backupEval.automaticSchedule.latestValidAtUtc) +
                  6 * 60 * 60 * 1000,
              ).toISOString()
            : nowIso,
        detectedAtUtc: nowIso,
        measuredAtUtc: nowIso,
        receivedAtUtc: nowIso,
        validUntilUtc: null,
        acknowledgedAtUtc: null,
        repeatCount: 1,
        pic: backupEval.pic ?? 'IT Infrastructure',
        firstAction:
          backupEval.firstAction ??
          'Tinjau bukti sumber monitoring sesuai prosedur operasional.',
        runbookRef: null,
      };
      store.recordEvent(event, nowMs);
    }
  }

  /**
   * Executes one safe, isolated collection cycle outside GET requests.
   * Never throws: source failures degrade gracefully to UNKNOWN/preserved previous evidence.
   */
  async collectOnce(): Promise<SystemHealthSnapshot> {
    if (!this.enabled || this.collecting) {
      return this.currentSnapshot;
    }
    this.collecting = true;
    const nowMs = this.clock();
    const nowIso = new Date(nowMs).toISOString();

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
        sources.push({
          sourceId: 'app-telemetry',
          measuredAt: null,
          receivedAt: nowIso,
          validUntil: null,
        });
      }

      // 2. windows-host-collector (file snapshot, preserves lastAccepted on read error)
      let hostSnap: ParsedHostSnapshot | null = null;
      if (this.hostReader) {
        const readRes = this.hostReader.read(nowMs);
        if (readRes.ok) {
          hostSnap = readRes.snapshot;
          sources.push({
            sourceId: 'windows-host-collector',
            measuredAt: hostSnap.measuredAtUtc,
            receivedAt: nowIso,
            validUntil: hostSnap.validUntilUtc,
            maxAgeMs: hostSnap.maxAgeMs ?? DEFAULT_HOST_MAX_AGE_MS,
          });
        } else {
          hostSnap = readRes.previousSnapshot;
          sources.push({
            sourceId: 'windows-host-collector',
            measuredAt: hostSnap ? hostSnap.measuredAtUtc : null,
            receivedAt: nowIso,
            validUntil: hostSnap ? hostSnap.validUntilUtc : null,
            maxAgeMs: hostSnap?.maxAgeMs ?? DEFAULT_HOST_MAX_AGE_MS,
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

      // 3. external-user-probe
      if (this.externalProbe) {
        try {
          const probeRes = await this.externalProbe.runProbe();
          sources.push(probeRes.source);
        } catch {
          sources.push({
            sourceId: 'external-user-probe',
            measuredAt: null,
            receivedAt: nowIso,
            validUntil: null,
          });
        }
      } else {
        sources.push({
          sourceId: 'external-user-probe',
          measuredAt: null,
          receivedAt: nowIso,
          validUntil: null,
        });
      }

      const nextSnapshot: SystemHealthSnapshot = Object.freeze({
        sources: Object.freeze(sources) as SourceFreshnessInput[],
        servicesStatus: hostSnap?.servicesStatus ?? 'UNKNOWN',
        coreServicesRunning: hostSnap?.coreServicesRunning ?? null,
        coreServicesTotal: hostSnap?.coreServicesTotal ?? 4,
        oneShotJobs: hostSnap?.oneShotJobs ?? [],
        traffic,
        uploadReadinessEvidence: hostSnap?.uploadReadinessEvidence ?? null,
        maintenanceActive,
        backup: hostSnap?.backup ?? {
          backups: null,
          evidenceComplete: false,
          independentCopyProof: null,
          restoreDrill: null,
        },
        backupInvalidRecordCount: hostSnap?.backupInvalidRecordCount ?? 0,
        release: hostSnap?.release ?? null,
      });

      this.currentSnapshot = nextSnapshot;
      this.recordEvaluatedIncidentsAndTrends(nextSnapshot, nowMs);
      return nextSnapshot;
    } finally {
      this.collecting = false;
    }
  }
}
