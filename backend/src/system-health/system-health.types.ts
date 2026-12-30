import type {
  BackupMonitoringInput,
  HealthStatus,
  PriorityLevel,
  SourceFreshnessInput,
  TimestampInput,
  TrafficLatencyInput,
} from './system-health-indicators.util';
import type {
  EventPriorityFilter,
  EventStatusFilter,
  TrendRange,
} from './dto/system-health-query.dto';

export const SYSTEM_HEALTH_SOURCE_PROVIDER = Symbol(
  'SYSTEM_HEALTH_SOURCE_PROVIDER',
);
export const SYSTEM_HEALTH_HISTORY_STORE = Symbol(
  'SYSTEM_HEALTH_HISTORY_STORE',
);
export const SYSTEM_HEALTH_CLOCK = Symbol('SYSTEM_HEALTH_CLOCK');

export const SYSTEM_HEALTH_DEFAULT_CRITICAL_SOURCES = [
  'app-telemetry',
  'windows-host-collector',
  'external-user-probe',
] as const;

export const SYSTEM_HEALTH_DEFAULT_CACHE_TTL_MS = 30_000;
export const SYSTEM_HEALTH_DEFAULT_SOURCE_TIMEOUT_MS = 1_500;
export const SYSTEM_HEALTH_DEFAULT_RETENTION_DAYS = 90;
export const SYSTEM_HEALTH_EXPECTED_CORE_SERVICES = 4;
export const SYSTEM_HEALTH_MAX_OPEN_EVENTS = 500;
export const SYSTEM_HEALTH_MAX_RESOLVED_EVENTS = 500;
export const SYSTEM_HEALTH_MAX_TREND_SERIES = 32;
export const SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES = 1_000;
export const SYSTEM_HEALTH_MAX_TOTAL_TREND_POINTS = 10_000;

export type HistoryStoreState =
  | 'OK'
  | 'MISSING_STATE'
  | 'CORRUPT_STATE'
  | 'INVALID_DATA'
  | 'TIMEOUT'
  | 'ERROR';

export interface SystemHealthReleaseInput {
  activePointerSha?: string | null;
  releaseManifestSha?: string | null;
  runningDigestMatch?: 'MATCH' | 'MISMATCH' | 'UNKNOWN';
}

export interface SystemHealthServiceDetailInput {
  logicalId: string;
  name: string;
  state:
    'RUNNING' | 'EXITED' | 'RESTARTING' | 'NOT_FOUND' | 'ERROR' | 'UNKNOWN';
  health: 'HEALTHY' | 'UNHEALTHY' | 'STARTING' | 'NONE' | 'UNKNOWN';
  status: HealthStatus;
  exitCode: number | null;
}

export interface SystemHealthExternalProbeInput {
  status: HealthStatus;
  observerPerspective:
    'EXTERNAL_INDEPENDENT' | 'LOCAL_SAME_HOST' | 'UNCONFIGURED';
  measuredAt?: TimestampInput;
  validUntil?: TimestampInput;
  httpStatus: number | null;
  latencyMs: number | null;
  reason?: string | null;
  failureCode?: string | null;
}

export interface SystemHealthStorageInput {
  status: 'KNOWN' | 'UNKNOWN';
  freePercent: number | null;
  freeBytes: number | null;
}

export type ServicesObservationState =
  'OBSERVED' | 'PARTIAL' | 'FAILED' | 'UNKNOWN';

export interface SystemHealthSnapshot {
  sources?: SourceFreshnessInput[];
  servicesStatus?: HealthStatus;
  servicesObservationState?: ServicesObservationState;
  coreServicesRunning?: number | null;
  coreServicesHealthy?: number | null;
  coreServicesTotal?: number | null;
  serviceDetails?: SystemHealthServiceDetailInput[];
  oneShotJobs?: Array<{
    logicalId: string;
    status: 'COMPLETED' | 'RUNNING' | 'FAILED' | 'UNKNOWN';
    exitCode: number | null;
    expectedOneShot: boolean;
  }>;
  traffic?:
    | (TrafficLatencyInput & {
        latencySampleCount?: number | null;
        p95Sampled?: boolean;
      })
    | null;
  uploadReadinessEvidence?: {
    status: HealthStatus;
    writable: boolean | null;
    measuredAt?: TimestampInput;
    validUntil?: TimestampInput;
  } | null;
  storage?: SystemHealthStorageInput | null;
  externalProbe?: SystemHealthExternalProbeInput | null;
  collectorErrors?: string[];
  maintenanceActive?: boolean;
  backup?: BackupMonitoringInput | null;
  backupInvalidRecordCount?: number;
  release?: SystemHealthReleaseInput | null;
}

export interface SystemHealthSourceProvider {
  readSnapshot(): Promise<unknown>;
}

export interface SystemHealthTrendPointRecord {
  measuredAtUtc: string;
  receivedAtUtc?: string | null;
  validUntilUtc?: string | null;
  value: number | null;
  trafficState?: 'ACTIVE' | 'NO_TRAFFIC' | 'UNKNOWN';
  isProbe?: boolean;
  sequence?: number;
  sampleCount?: number | null;
  note?: string | null;
  noteCode?: string | null;
}

export interface SystemHealthTrendSeriesRecord {
  logicalId: string;
  label: string;
  unit: string;
  storageLayer?: 'WINDOWS_PHYSICAL' | 'DOCKER_WSL_VIRTUAL' | 'APPLICATION';
  sourceId: string;
  points: SystemHealthTrendPointRecord[];
}

export interface SystemHealthEventRecord {
  eventId: string;
  fingerprint: string;
  logicalId: string;
  priority: Exclude<PriorityLevel, 'NONE'>;
  state: 'OPEN' | 'RESOLVED';
  metricValue: number | null;
  unit: string;
  reason?: string;
  reasonCode?: string | null;
  firstDetectedAtUtc?: string;
  incidentStartedAtUtc: string | null;
  detectedAtUtc: string;
  measuredAtUtc: string | null;
  receivedAtUtc: string | null;
  validUntilUtc: string | null;
  acknowledgedAtUtc?: string | null;
  repeatCount: number;
  pic: string;
  firstAction: string;
  runbookRef: string | null;
}

export interface SystemHealthHistoryCapacityInfo {
  openCount: number;
  resolvedCount: number;
  droppedResolvedCount: number;
  capacityOverflow: boolean;
  corruptRecordCount: number;
  trendSeriesCount?: number;
  totalTrendPoints?: number;
  droppedTrendSeriesCount?: number;
  droppedTrendPointsCount?: number;
}

export interface SystemHealthHistoryStore {
  getIntegrityState?(): HistoryStoreState;
  getLastReadCorruptCount?(): number;
  loadFromDisk?(evaluationNowMs: number): HistoryStoreState;
  recordEvent?(
    rawEvent: SystemHealthEventRecord,
    evaluationNowMs: number,
  ): SystemHealthEventRecord | null;
  recordTrendPoint?(
    seriesMeta: Omit<SystemHealthTrendSeriesRecord, 'points'>,
    point: SystemHealthTrendPointRecord,
    evaluationNowMs: number,
  ): void;
  getOpenEvents(evaluationNowMs: number): Promise<SystemHealthEventRecord[]>;
  getEvents(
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
    integrityState?: HistoryStoreState;
    capacityInfo?: SystemHealthHistoryCapacityInfo;
  }>;
  getTrends(
    range: TrendRange,
    evaluationNowMs: number,
  ): Promise<{
    series: SystemHealthTrendSeriesRecord[];
    availableFromUtc: string | null;
    availableToUtc: string | null;
    retentionDays: number;
    integrityState?: HistoryStoreState;
    capacityInfo?: SystemHealthHistoryCapacityInfo;
  }>;
}
