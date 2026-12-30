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

export interface ParsedHostSnapshot {
  schemaVersion: '1.0.0';
  sourceId: string;
  measuredAtUtc: string;
  measuredAtMs: number;
  validUntilUtc: string | null;
  maxAgeMs: number | null;
  sequence: number | null;
  servicesStatus: HealthStatus;
  coreServicesRunning: number | null;
  coreServicesTotal: number | null;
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
  storage: {
    freePercent: number | null;
    freeBytes: number | null;
  } | null;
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

export type SnapshotReadResult =
  | {
      ok: true;
      snapshot: ParsedHostSnapshot;
      preservedPrevious: false;
    }
  | {
      ok: false;
      reason:
        | 'MISSING'
        | 'PATH_REJECTED'
        | 'OVERSIZED'
        | 'CORRUPT_JSON'
        | 'INVALID_SCHEMA'
        | 'FUTURE_TIMESTAMP'
        | 'OUT_OF_ORDER'
        | 'READ_ERROR';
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
): { records: BackupRecordInput[] | null; invalidCount: number } {
  if (rawList === null || rawList === undefined) {
    return { records: null, invalidCount: 0 };
  }
  if (!Array.isArray(rawList)) {
    return { records: null, invalidCount: 1 };
  }
  const records: BackupRecordInput[] = [];
  let invalidCount = 0;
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
    const localStatus =
      typeof item.localStatus === 'string' &&
      ALLOWED_BACKUP_STATUS.has(
        item.localStatus.trim().toUpperCase() as BackupAttemptStatus,
      )
        ? (item.localStatus.trim().toUpperCase() as BackupAttemptStatus)
        : 'UNKNOWN';

    if (!backupId || !backupType || typeof item.createdAt !== 'string') {
      invalidCount += 1;
      continue;
    }

    // IMPORTANT: Presence of a checksum or signature string NEVER proves validity.
    // Only explicit boolean flags from an authorized verifier are honored.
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

  return { records, invalidCount };
}

function sanitizeIndependentProof(
  raw: unknown,
): IndependentCopyProofInput | null {
  if (!isPlainObject(raw)) return null;
  // NAS is NEVER assumed to be SEPARATE_PHYSICAL_LOCATION unless explicitly confirmed by IT.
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
 * - Rejects symlinks/junctions and paths outside the allowed monitoring directory.
 * - Never exposes internal filesystem paths in returned messages.
 * - Preserves original `measuredAtUtc` (never resets evidence age on re-read).
 * - Preserves last-known-good snapshot on corrupt/oversized/out-of-order/future inputs.
 */
export class FileSnapshotReader {
  private lastAccepted: ParsedHostSnapshot | null = null;
  private readonly maxBytes: number;
  private readonly maxBackupRecords: number;
  private readonly allowedSources = new Set<string>(
    ALLOWED_SNAPSHOT_SOURCE_IDS,
  );

  constructor(
    private readonly allowedDir: string,
    private readonly filename: string = DEFAULT_HOST_SNAPSHOT_FILENAME,
    options: { maxBytes?: number; maxBackupRecords?: number } = {},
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
  }

  getLastAccepted(): ParsedHostSnapshot | null {
    return this.lastAccepted;
  }

  private fail(
    reason: Exclude<SnapshotReadResult, { ok: true }>['reason'],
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
      typeof parsed.sourceId !== 'string' ||
      !this.allowedSources.has(parsed.sourceId.trim())
    ) {
      return this.fail(
        'INVALID_SCHEMA',
        'Skema atau identitas sumber file snapshot tidak sesuai kontrak.',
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
    const { records: backupRecords, invalidCount } = sanitizeBackupRecords(
      rawBackup.backups,
      this.maxBackupRecords,
    );

    const rawUpload = isPlainObject(parsed.uploadReadinessEvidence)
      ? parsed.uploadReadinessEvidence
      : null;
    const rawStorage = isPlainObject(parsed.storage) ? parsed.storage : null;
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
      sourceId: parsed.sourceId.trim(),
      measuredAtUtc: measuredParsed.isoUtc,
      measuredAtMs: measuredParsed.ms,
      validUntilUtc,
      maxAgeMs,
      sequence: seq,
      servicesStatus: sanitizeHealthStatus(parsed.servicesStatus),
      coreServicesRunning: toFiniteNonNeg(parsed.coreServicesRunning),
      coreServicesTotal: toFiniteNonNeg(parsed.coreServicesTotal),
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
      storage: rawStorage
        ? {
            freePercent: toFiniteNonNeg(rawStorage.freePercent),
            freeBytes: toFiniteNonNeg(rawStorage.freeBytes),
          }
        : null,
      backup: {
        backups: backupRecords,
        evidenceComplete:
          rawBackup.evidenceComplete === true && invalidCount === 0,
        independentCopyProof: sanitizeIndependentProof(
          rawBackup.independentCopyProof,
        ),
        restoreDrill: sanitizeRestoreDrill(rawBackup.restoreDrill),
      },
      backupInvalidRecordCount: invalidCount,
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
      preservedPrevious: false,
    };
  }
}
