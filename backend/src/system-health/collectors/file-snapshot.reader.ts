import * as crypto from 'crypto';
import * as fs from 'fs';
import * as path from 'path';
import {
  openContainedFileReadOnly,
  resolveContainedPath,
} from '../../common/utils/secure-path.util';
import {
  parseStrictUtcTimestamp,
  type BackupAttemptStatus,
  type BackupRecordInput,
  type BackupType,
  type HealthStatus,
  type IndependentCopyProofInput,
  type RestoreDrillInput,
} from '../system-health-indicators.util';
import {
  isPlainObject,
  sanitizeGitSha,
  sanitizeHealthStatus,
  sanitizeIdentifier,
} from '../system-health-sanitizer.util';
import type {
  ServicesObservationState,
  SystemHealthServiceDetailInput,
  SystemHealthStorageInput,
} from '../system-health.types';

export const ALLOWED_SNAPSHOT_SOURCE_IDS = [
  'windows-host-collector',
  'app-telemetry',
  'external-user-probe',
] as const;

export const DEFAULT_SNAPSHOT_MAX_BYTES = 512 * 1024; // 512 KB
export const DEFAULT_HOST_SNAPSHOT_FILENAME = 'windows-host-snapshot.json';
export const DEFAULT_BACKUP_RECORD_LIMIT = 200;

const ALLOWED_BACKUP_TYPES = new Set<BackupType>([
  'AUTOMATIC_6HR',
  'MANUAL_EXPLICIT',
  'MANUAL_PRE_UPDATE',
  'AUTO_PRE_RESTORE',
]);
const ALLOWED_BACKUP_STATUS = new Set<BackupAttemptStatus>([
  'VERIFIED',
  'FAILED',
  'UNKNOWN',
]);
const ALLOWED_JOB_STATUS = new Set([
  'COMPLETED',
  'RUNNING',
  'FAILED',
  'UNKNOWN',
]);
const ALLOWED_SVC_STATES = new Set([
  'RUNNING',
  'EXITED',
  'RESTARTING',
  'NOT_FOUND',
  'ERROR',
  'UNKNOWN',
]);
const ALLOWED_SVC_HEALTH = new Set([
  'HEALTHY',
  'UNHEALTHY',
  'STARTING',
  'NONE',
  'UNKNOWN',
]);

function stableCanonicalHash(value: unknown): string {
  const stringify = (v: unknown): string => {
    if (v === null || typeof v !== 'object') {
      return JSON.stringify(v) ?? 'undefined';
    }
    if (Array.isArray(v)) {
      return `[${v.map(stringify).join(',')}]`;
    }
    const obj = v as Record<string, unknown>;
    return `{${Object.keys(obj)
      .sort()
      .map((k) => `${JSON.stringify(k)}:${stringify(obj[k])}`)
      .join(',')}}`;
  };
  return crypto.createHash('sha256').update(stringify(value)).digest('hex');
}

export interface ParsedHostSnapshot {
  schemaVersion: '1.0.0';
  sourceId: string;
  measuredAtUtc: string;
  measuredAtMs: number;
  validUntilUtc: string | null;
  maxAgeMs: number | null;
  sequence: number | null;
  canonicalHash: string;
  servicesStatus: HealthStatus;
  servicesObservationState?: ServicesObservationState;
  coreServicesRunning: number | null;
  coreServicesHealthy: number | null;
  coreServicesTotal: number | null;
  serviceDetails: SystemHealthServiceDetailInput[];
  oneShotJobs: Array<{
    logicalId: string;
    status: 'COMPLETED' | 'RUNNING' | 'FAILED' | 'UNKNOWN';
    exitCode: number | null;
    expectedOneShot: boolean;
  }>;
  uploadReadinessEvidence: {
    status: HealthStatus;
    writable: boolean | null;
    measuredAt: string | null;
    validUntil: string | null;
  } | null;
  storage: SystemHealthStorageInput | null;
  backup: {
    backups: BackupRecordInput[] | null;
    evidenceComplete: boolean;
    independentCopyProof: IndependentCopyProofInput | null;
    restoreDrill: RestoreDrillInput | null;
  };
  backupInvalidRecordCount: number;
  release: {
    activePointerSha: string | null;
    releaseManifestSha: string | null;
    runningDigestMatch: 'MATCH' | 'MISMATCH' | 'UNKNOWN';
  } | null;
}

export type SnapshotReadFailureReason =
  | 'MISSING'
  | 'PATH_REJECTED'
  | 'OVERSIZED'
  | 'CORRUPT_JSON'
  | 'INVALID_SCHEMA'
  | 'SOURCE_ID_MISMATCH'
  | 'FUTURE_TIMESTAMP'
  | 'OUT_OF_ORDER'
  | 'AMBIGUOUS_PAYLOAD'
  | 'READ_ERROR';

export type SnapshotReadResult =
  | {
      ok: true;
      snapshot: ParsedHostSnapshot;
      unchanged: boolean;
      preservedPrevious: false;
    }
  | {
      ok: false;
      reason: SnapshotReadFailureReason;
      message: string;
      preservedPrevious: boolean;
      previousSnapshot: ParsedHostSnapshot | null;
    };

function toFiniteNonNeg(value: unknown): number | null {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0
    ? value
    : null;
}

function sanitizeBackupRecords(
  rawList: unknown,
  maxRecords: number,
): {
  records: BackupRecordInput[] | null;
  invalidCount: number;
  hasUnknownLocalStatus: boolean;
} {
  if (rawList === null || rawList === undefined) {
    return { records: null, invalidCount: 0, hasUnknownLocalStatus: false };
  }
  if (!Array.isArray(rawList)) {
    return { records: null, invalidCount: 1, hasUnknownLocalStatus: false };
  }
  const records: BackupRecordInput[] = [];
  let invalidCount = 0;
  let hasUnknownLocalStatus = false;
  const bounded = rawList.slice(0, maxRecords);
  if (rawList.length > maxRecords) {
    invalidCount += rawList.length - maxRecords;
  }

  for (const item of bounded) {
    if (!isPlainObject(item)) {
      invalidCount += 1;
      continue;
    }
    const backupId =
      typeof item.backupId === 'string' && item.backupId.trim().length > 0
        ? item.backupId.trim()
        : null;
    const backupType =
      typeof item.backupType === 'string' &&
      ALLOWED_BACKUP_TYPES.has(
        item.backupType.trim().toUpperCase() as BackupType,
      )
        ? (item.backupType.trim().toUpperCase() as BackupType)
        : null;
    const localStatusRaw =
      typeof item.localStatus === 'string'
        ? item.localStatus.trim().toUpperCase()
        : '';
    const localStatus = ALLOWED_BACKUP_STATUS.has(
      localStatusRaw as BackupAttemptStatus,
    )
      ? (localStatusRaw as BackupAttemptStatus)
      : null;

    if (
      !backupId ||
      !backupType ||
      !localStatus ||
      typeof item.createdAt !== 'string'
    ) {
      invalidCount += 1;
      continue;
    }
    if (localStatus === 'UNKNOWN') {
      hasUnknownLocalStatus = true;
    }

    // Presence of hash/signature string NEVER proves validity; only explicit booleans count.
    const checksumValid =
      typeof item.checksumValid === 'boolean' ? item.checksumValid : null;
    const hmacValid =
      typeof item.hmacValid === 'boolean' ? item.hmacValid : null;
    const copyTransferStatus =
      item.copyTransferStatus === 'COPIED' ||
      item.copyTransferStatus === 'ALREADY_VERIFIED' ||
      item.copyTransferStatus === 'FAILED' ||
      item.copyTransferStatus === 'PENDING'
        ? item.copyTransferStatus
        : null;

    records.push({
      backupId: sanitizeIdentifier(backupId, 'UNKNOWN', 128) ?? 'UNKNOWN',
      backupType,
      createdAt: item.createdAt,
      localStatus,
      checksumValid,
      hmacValid,
      hmacScope:
        typeof item.hmacScope === 'string' ? item.hmacScope.slice(0, 80) : null,
      copyAttemptAt:
        typeof item.copyAttemptAt === 'string' ? item.copyAttemptAt : null,
      copyTransferStatus,
    });
  }

  return { records, invalidCount, hasUnknownLocalStatus };
}

function sanitizeIndependentProof(
  raw: unknown,
): IndependentCopyProofInput | null {
  if (!isPlainObject(raw)) return null;
  const itLoc =
    raw.itLocationClassification === 'SEPARATE_PHYSICAL_LOCATION' ||
    raw.itLocationClassification === 'SAME_HOST' ||
    raw.itLocationClassification === 'UNKNOWN'
      ? raw.itLocationClassification
      : 'UNKNOWN';
  const destStatus =
    raw.destinationIntegrityStatus === 'VERIFIED' ||
    raw.destinationIntegrityStatus === 'FAILED' ||
    raw.destinationIntegrityStatus === 'PENDING' ||
    raw.destinationIntegrityStatus === 'UNKNOWN'
      ? raw.destinationIntegrityStatus
      : 'UNKNOWN';
  return {
    backupId: typeof raw.backupId === 'string' ? raw.backupId.trim() : null,
    sourceCreatedAt:
      typeof raw.sourceCreatedAt === 'string' ? raw.sourceCreatedAt : null,
    itLocationClassification: itLoc,
    destinationIntegrityStatus: destStatus,
    verifiedAt: typeof raw.verifiedAt === 'string' ? raw.verifiedAt : null,
  };
}

function sanitizeRestoreDrill(raw: unknown): RestoreDrillInput | null {
  if (!isPlainObject(raw)) return null;
  const status =
    raw.status === 'PASSED' ||
    raw.status === 'FAILED' ||
    raw.status === 'UNKNOWN'
      ? raw.status
      : 'UNKNOWN';
  return {
    status,
    actualDurationSeconds: toFiniteNonNeg(raw.actualDurationSeconds),
    testedAt: typeof raw.testedAt === 'string' ? raw.testedAt : null,
  };
}

function sanitizeServiceDetails(
  raw: unknown,
): SystemHealthServiceDetailInput[] {
  if (!Array.isArray(raw)) return [];
  return raw
    .filter(isPlainObject)
    .slice(0, 8)
    .map((svc) => {
      const stateRaw =
        typeof svc.state === 'string'
          ? svc.state.trim().toUpperCase()
          : 'UNKNOWN';
      const healthRaw =
        typeof svc.health === 'string'
          ? svc.health.trim().toUpperCase()
          : 'UNKNOWN';
      const logicalId =
        sanitizeIdentifier(svc.logicalId, 'service', 64) ?? 'service';
      const name =
        typeof svc.name === 'string' && svc.name.trim()
          ? svc.name.trim().slice(0, 40)
          : logicalId;
      return {
        logicalId,
        name,
        state: (ALLOWED_SVC_STATES.has(stateRaw)
          ? stateRaw
          : 'UNKNOWN') as SystemHealthServiceDetailInput['state'],
        health: (ALLOWED_SVC_HEALTH.has(healthRaw)
          ? healthRaw
          : 'UNKNOWN') as SystemHealthServiceDetailInput['health'],
        status: sanitizeHealthStatus(svc.status),
        exitCode:
          typeof svc.exitCode === 'number' && Number.isInteger(svc.exitCode)
            ? svc.exitCode
            : null,
      };
    });
}

export function writeAtomicMonitoringSnapshot(
  allowedDir: string,
  filename: string,
  payload: Record<string, unknown>,
): void {
  const safePath = resolveContainedPath(allowedDir, filename);
  fs.mkdirSync(path.resolve(allowedDir), { recursive: true });
  const tmpPath = `${safePath}.tmp.${process.pid}.${Date.now()}.${Math.random()
    .toString(36)
    .slice(2, 8)}`;
  const fd = fs.openSync(tmpPath, 'w', 0o600);
  try {
    fs.writeFileSync(fd, JSON.stringify(payload, null, 2) + '\n', 'utf8');
    fs.fsyncSync(fd);
  } finally {
    fs.closeSync(fd);
  }
  fs.renameSync(tmpPath, safePath);
}

/**
 * Containment-safe, size-bounded reader for monitoring snapshot JSON files.
 * - Enforces `expectedSourceId` (default `windows-host-collector`).
 * - Rejects ambiguous payloads (same timestamp+sequence with differing canonical JSON).
 * - Rejects out-of-order sequences/timestamps and future timestamps.
 * - Never exposes internal filesystem paths in returned messages.
 * - Preserves original `measuredAtUtc` and last-known-good snapshot on errors.
 */
export class FileSnapshotReader {
  private lastAccepted: ParsedHostSnapshot | null = null;
  private readonly maxBytes: number;
  private readonly maxBackupRecords: number;
  private readonly expectedSourceId: string;

  constructor(
    private readonly allowedDir: string,
    private readonly filename: string = DEFAULT_HOST_SNAPSHOT_FILENAME,
    options: {
      maxBytes?: number;
      maxBackupRecords?: number;
      expectedSourceId?: string;
    } = {},
  ) {
    this.maxBytes =
      typeof options.maxBytes === 'number' && options.maxBytes >= 1024
        ? options.maxBytes
        : DEFAULT_SNAPSHOT_MAX_BYTES;
    this.maxBackupRecords =
      typeof options.maxBackupRecords === 'number' &&
      options.maxBackupRecords >= 1
        ? options.maxBackupRecords
        : DEFAULT_BACKUP_RECORD_LIMIT;
    this.expectedSourceId =
      options.expectedSourceId?.trim() || 'windows-host-collector';
  }

  getLastAccepted(): ParsedHostSnapshot | null {
    return this.lastAccepted;
  }

  private fail(
    reason: SnapshotReadFailureReason,
    message: string,
  ): SnapshotReadResult {
    return {
      ok: false,
      reason,
      message,
      preservedPrevious: this.lastAccepted !== null,
      previousSnapshot: this.lastAccepted,
    };
  }

  read(evaluationNowMs: number): SnapshotReadResult {
    let targetPath: string;
    try {
      targetPath = resolveContainedPath(this.allowedDir, this.filename);
    } catch {
      return this.fail(
        'PATH_REJECTED',
        'Lokasi file snapshot berada di luar direktori monitoring yang diizinkan.',
      );
    }

    if (!fs.existsSync(targetPath)) {
      return this.fail('MISSING', 'File snapshot monitoring belum tersedia.');
    }

    let rawText: string;
    try {
      const { fd } = openContainedFileReadOnly(this.allowedDir, this.filename);
      try {
        const stat = fs.fstatSync(fd);
        if (!stat.isFile()) {
          return this.fail(
            'PATH_REJECTED',
            'Target snapshot bukan file reguler yang sah.',
          );
        }
        if (stat.size > this.maxBytes) {
          return this.fail(
            'OVERSIZED',
            'Ukuran file snapshot melebihi batas maksimum aman.',
          );
        }
        const buf = Buffer.alloc(stat.size);
        fs.readSync(fd, buf, 0, stat.size, 0);
        rawText = buf.toString('utf8');
      } finally {
        fs.closeSync(fd);
      }
    } catch (err) {
      const name = err instanceof Error ? err.name : '';
      if (name === 'PathSecurityError') {
        return this.fail(
          'PATH_REJECTED',
          'Akses snapshot ditolak karena alasan keamanan jalur.',
        );
      }
      return this.fail('READ_ERROR', 'File snapshot monitoring gagal dibaca.');
    }

    let parsed: unknown;
    try {
      parsed = JSON.parse(rawText);
    } catch {
      return this.fail(
        'CORRUPT_JSON',
        'Format file snapshot monitoring rusak atau bukan JSON valid.',
      );
    }

    if (
      !isPlainObject(parsed) ||
      parsed.schemaVersion !== '1.0.0' ||
      typeof parsed.sourceId !== 'string'
    ) {
      return this.fail(
        'INVALID_SCHEMA',
        'Skema atau identitas sumber file snapshot tidak sesuai kontrak.',
      );
    }

    const incomingSourceId = parsed.sourceId.trim();
    if (incomingSourceId !== this.expectedSourceId) {
      return this.fail(
        'SOURCE_ID_MISMATCH',
        'Identitas sumber snapshot tidak sesuai dengan reader yang dikonfigurasi.',
      );
    }

    const measuredParsed = parseStrictUtcTimestamp(
      parsed.measuredAt as string,
      evaluationNowMs,
    );
    if (!measuredParsed.ok) {
      return this.fail(
        measuredParsed.reason === 'FUTURE_TIMESTAMP'
          ? 'FUTURE_TIMESTAMP'
          : 'INVALID_SCHEMA',
        measuredParsed.reason === 'FUTURE_TIMESTAMP'
          ? 'Timestamp snapshot berada di masa depan dan ditolak.'
          : 'Timestamp pengukuran snapshot tidak valid.',
      );
    }

    const seq =
      typeof parsed.sequence === 'number' &&
      Number.isInteger(parsed.sequence) &&
      parsed.sequence >= 0
        ? parsed.sequence
        : null;
    const canonicalHash = stableCanonicalHash(parsed);

    if (this.lastAccepted) {
      if (measuredParsed.ms < this.lastAccepted.measuredAtMs) {
        return this.fail(
          'OUT_OF_ORDER',
          'Snapshot lebih lama dari bukti sebelumnya dan ditolak.',
        );
      }
      if (
        seq !== null &&
        this.lastAccepted.sequence !== null &&
        seq < this.lastAccepted.sequence
      ) {
        return this.fail(
          'OUT_OF_ORDER',
          'Urutan sequence snapshot mundur dan ditolak.',
        );
      }
      if (
        measuredParsed.ms === this.lastAccepted.measuredAtMs &&
        seq === this.lastAccepted.sequence
      ) {
        if (canonicalHash === this.lastAccepted.canonicalHash) {
          return {
            ok: true,
            snapshot: this.lastAccepted,
            unchanged: true,
            preservedPrevious: false,
          };
        }
        return this.fail(
          'AMBIGUOUS_PAYLOAD',
          'Payload snapshot berbeda pada timestamp dan sequence yang sama; ditolak sebagai ambigu.',
        );
      }
    }

    const rawJobs = Array.isArray(parsed.oneShotJobs) ? parsed.oneShotJobs : [];
    const oneShotJobs = rawJobs
      .filter(isPlainObject)
      .slice(0, 16)
      .map((job) => {
        const st =
          typeof job.status === 'string'
            ? job.status.trim().toUpperCase()
            : 'UNKNOWN';
        return {
          logicalId:
            sanitizeIdentifier(job.logicalId, 'migrator', 64) ?? 'migrator',
          status: (ALLOWED_JOB_STATUS.has(st) ? st : 'UNKNOWN') as
            'COMPLETED' | 'RUNNING' | 'FAILED' | 'UNKNOWN',
          exitCode:
            typeof job.exitCode === 'number' && Number.isInteger(job.exitCode)
              ? job.exitCode
              : null,
          expectedOneShot: job.expectedOneShot !== false,
        };
      });

    const rawBackup = isPlainObject(parsed.backup) ? parsed.backup : {};
    const {
      records: backupRecords,
      invalidCount,
      hasUnknownLocalStatus,
    } = sanitizeBackupRecords(rawBackup.backups, this.maxBackupRecords);
    const upstreamRejected =
      typeof rawBackup.rejectedRecordCount === 'number' &&
      Number.isInteger(rawBackup.rejectedRecordCount) &&
      rawBackup.rejectedRecordCount > 0
        ? rawBackup.rejectedRecordCount
        : typeof parsed.backupInvalidRecordCount === 'number' &&
            Number.isInteger(parsed.backupInvalidRecordCount) &&
            parsed.backupInvalidRecordCount > 0
          ? parsed.backupInvalidRecordCount
          : 0;
    const totalBackupInvalidCount = invalidCount + upstreamRejected;
    const rawObsState =
      typeof parsed.servicesObservationState === 'string'
        ? parsed.servicesObservationState.trim().toUpperCase()
        : '';
    const servicesObservationState: ServicesObservationState | undefined =
      rawObsState === 'OBSERVED' ||
      rawObsState === 'PARTIAL' ||
      rawObsState === 'FAILED' ||
      rawObsState === 'UNKNOWN'
        ? rawObsState
        : undefined;

    const rawUpload = isPlainObject(parsed.uploadReadinessEvidence)
      ? parsed.uploadReadinessEvidence
      : null;
    const rawStorage = isPlainObject(parsed.storage) ? parsed.storage : null;
    const freePercent = toFiniteNonNeg(rawStorage?.freePercent);
    const freeBytes = toFiniteNonNeg(rawStorage?.freeBytes);
    const storage: SystemHealthStorageInput | null =
      rawStorage && (freePercent !== null || freeBytes !== null)
        ? { status: 'KNOWN', freePercent, freeBytes }
        : rawStorage
          ? { status: 'UNKNOWN', freePercent: null, freeBytes: null }
          : null;

    const rawRelease = isPlainObject(parsed.release) ? parsed.release : null;
    const digestMatch =
      rawRelease?.runningDigestMatch === 'MATCH' ||
      rawRelease?.runningDigestMatch === 'MISMATCH'
        ? rawRelease.runningDigestMatch
        : 'UNKNOWN';

    const validUntilUtc =
      typeof parsed.validUntil === 'string' && parsed.validUntil.trim()
        ? parsed.validUntil.trim()
        : null;
    const maxAgeMs = toFiniteNonNeg(parsed.maxAgeMs);

    const snapshot: ParsedHostSnapshot = {
      schemaVersion: '1.0.0',
      sourceId: incomingSourceId,
      measuredAtUtc: measuredParsed.isoUtc,
      measuredAtMs: measuredParsed.ms,
      validUntilUtc,
      maxAgeMs,
      sequence: seq,
      canonicalHash,
      servicesStatus: sanitizeHealthStatus(parsed.servicesStatus),
      servicesObservationState,
      coreServicesRunning: toFiniteNonNeg(parsed.coreServicesRunning),
      coreServicesHealthy: toFiniteNonNeg(parsed.coreServicesHealthy),
      coreServicesTotal: toFiniteNonNeg(parsed.coreServicesTotal),
      serviceDetails: sanitizeServiceDetails(parsed.serviceDetails),
      oneShotJobs,
      uploadReadinessEvidence: rawUpload
        ? {
            status: sanitizeHealthStatus(rawUpload.status),
            writable:
              typeof rawUpload.writable === 'boolean'
                ? rawUpload.writable
                : null,
            measuredAt:
              typeof rawUpload.measuredAt === 'string'
                ? rawUpload.measuredAt
                : null,
            validUntil:
              typeof rawUpload.validUntil === 'string'
                ? rawUpload.validUntil
                : null,
          }
        : null,
      storage,
      backup: {
        backups: backupRecords,
        evidenceComplete:
          rawBackup.evidenceComplete === true &&
          totalBackupInvalidCount === 0 &&
          !hasUnknownLocalStatus,
        independentCopyProof: sanitizeIndependentProof(
          rawBackup.independentCopyProof,
        ),
        restoreDrill: sanitizeRestoreDrill(rawBackup.restoreDrill),
      },
      backupInvalidRecordCount: totalBackupInvalidCount,
      release: rawRelease
        ? {
            activePointerSha: sanitizeGitSha(rawRelease.activePointerSha),
            releaseManifestSha: sanitizeGitSha(rawRelease.releaseManifestSha),
            runningDigestMatch: digestMatch,
          }
        : null,
    };

    this.lastAccepted = snapshot;
    return {
      ok: true,
      snapshot,
      unchanged: false,
      preservedPrevious: false,
    };
  }
}
