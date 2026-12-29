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
export const SYSTEM_HEALTH_MAX_EVENTS = 500;
export const SYSTEM_HEALTH_MAX_TREND_POINTS_PER_SERIES = 1_000;

export interface SystemHealthReleaseInput {
  activePointerSha?: string | null;
  releaseManifestSha?: string | null;
  runningDigestMatch?: 'MATCH' | 'MISMATCH' | 'UNKNOWN';
}

export interface SystemHealthSnapshot {
  sources?: SourceFreshnessInput[];
  servicesStatus?: HealthStatus;
  coreServicesRunning?: number | null;
  coreServicesTotal?: number | null;
  oneShotJobs?: Array<{
    logicalId: string;
    status: 'COMPLETED' | 'RUNNING' | 'FAILED' | 'UNKNOWN';
    exitCode: number | null;
    expectedOneShot: boolean;
  }>;
  traffic?: TrafficLatencyInput | null;
  uploadReadinessEvidence?: {
    status: HealthStatus;
    writable: boolean | null;
    measuredAt?: TimestampInput;
    validUntil?: TimestampInput;
  } | null;
  maintenanceActive?: boolean;
  backup?: BackupMonitoringInput | null;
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
  sampleCount?: number | null;
  note?: string | null;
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
  reason: string;
  incidentStartedAtUtc: string | null;
  detectedAtUtc: string;
  measuredAtUtc: string | null;
  receivedAtUtc: string | null;
  validUntilUtc: string | null;
  acknowledgedAtUtc?: string | null;
  repeatCount: number;
  pic: string;
  firstAction: string;
  runbookRef: string;
}

export interface SystemHealthHistoryStore {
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
  }>;
  getTrends(
    range: TrendRange,
    evaluationNowMs: number,
  ): Promise<{
    series: SystemHealthTrendSeriesRecord[];
    availableFromUtc: string | null;
    availableToUtc: string | null;
    retentionDays: number;
  }>;
}
