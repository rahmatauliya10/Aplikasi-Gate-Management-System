import {
  parseStrictUtcTimestamp,
  type BackupRecordInput,
  type BackupType,
  type HealthStatus,
} from './system-health-indicators.util';
import type {
  HistoryStoreState,
  SystemHealthEventRecord,
  SystemHealthHistoryCapacityInfo,
  SystemHealthTrendPointRecord,
  SystemHealthTrendSeriesRecord,
} from './system-health.types';

export const ALLOWED_HEALTH_STATUSES = new Set<string>([
  'HEALTHY',
  'WARNING',
  'CRITICAL',
  'STALE',
  'UNKNOWN',
]);

export const ALLOWED_JOB_STATUSES = new Set<string>([
  'COMPLETED',
  'RUNNING',
  'FAILED',
  'UNKNOWN',
]);

export const ALLOWED_BACKUP_TYPES = new Set<string>([
  'AUTOMATIC_6HR',
  'MANUAL_EXPLICIT',
  'MANUAL_PRE_UPDATE',
  'AUTO_PRE_RESTORE',
]);

export const ALLOWED_BACKUP_LOCAL_STATUSES = new Set<string>([
  'VERIFIED',
  'FAILED',
  'UNKNOWN',
]);

export const ALLOWED_PRIORITIES = new Set<string>(['P1', 'P2', 'INFO']);

export const ALLOWED_UNITS = new Set<string>([
  'ms',
  'seconds',
  'hours',
  'minutes',
  'percent',
  'bytes',
  'count',
  'service',
  'req/min',
  'Mbps',
  'none',
]);

export const ALLOWED_PICS = new Set<string>([
  'IT Infrastructure',
  'IT Infrastructure / Penjadwal',
  'IT Infrastructure / Backup',
  'IT Infrastructure / DBA',
  'IT Infrastructure / Dev',
  'DBA',
  'DBA / SRE',
  'SRE / DBA',
  'SRE / IT Infrastructure',
  'IT Lead / Infrastructure',
  'UNASSIGNED',
]);

export const CONTROLLED_REASON_CATALOG: Record<string, string> = {
  BACKUP_AUTO_OVERDUE: 'Jadwal backup otomatis melewati batas 6 jam.',
  BACKUP_AUTO_FAILED: 'Percobaan backup otomatis terbaru gagal.',
  BACKUP_EXECUTION_FAILED: 'Percobaan backup lokal terbaru gagal.',
  BACKUP_INTEGRITY_FAILED: 'Verifikasi integritas checksum atau HMAC gagal.',
  BACKUP_NO_VALID_LOCAL_6H:
    'Tidak terdapat titik pemulihan lokal sah dalam 6 jam terakhir.',
  BACKUP_UNVERIFIED_CANDIDATE:
    'Kandidat backup belum terverifikasi checksum dan HMAC.',
  BACKUP_OFFSITE_NOT_PROVEN: 'Salinan independen belum terbukti.',
  RESTORE_DRILL_FAILED: 'Uji restore terakhir gagal.',
  SERVICE_DEGRADED: 'Salah satu layanan utama memerlukan perhatian.',
  SERVICE_CRITICAL: 'Salah satu layanan utama mengalami gangguan kritis.',
  MIGRATOR_FAILED: 'Tugas migrasi database selesai dengan kegagalan.',
  UPLOAD_READINESS_FAILED:
    'Bukti kesiapan unggah gagal atau tidak dapat tulis.',
  UPLOAD_READINESS_STALE: 'Bukti kesiapan unggah melewati masa berlaku.',
  RELEASE_DIGEST_MISMATCH:
    'Digest image berjalan tidak sesuai dengan manifest rilis.',
  HOST_DISK_WARNING: 'Kapasitas disk host mendekati batas peringatan.',
  HOST_DISK_CRITICAL: 'Kapasitas disk host mencapai batas kritis.',
  TLS_EXPIRING_SOON: 'Sertifikat TLS mendekati masa kedaluwarsa.',
  EXTERNAL_PROBE_FAILED: 'Pemantau jalur pengguna mendeteksi kegagalan akses.',
  EXTERNAL_PROBE_UNPROVEN: 'Pemantau perangkat terpisah belum terbukti.',
  SOURCE_STALE: 'Sumber data monitoring melewati masa berlaku.',
  SOURCE_UNKNOWN: 'Sumber data monitoring belum tersedia atau tidak valid.',
  NO_TRAFFIC: 'Tidak ada trafik bisnis pada interval ini.',
};

const STRICT_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/;
const STRICT_SHA40_RE = /^[a-f0-9]{40}$/;
const STRICT_RUNBOOK_RE = /^RUNBOOK-[A-Z0-9-]{2,40}$/;

export const ALLOWED_HISTORY_STORE_STATES = new Set<string>([
  'OK',
  'MISSING_STATE',
  'CORRUPT_STATE',
  'INVALID_DATA',
  'TIMEOUT',
  'ERROR',
]);

const SENSITIVE_TEXT_PATTERNS: RegExp[] = [
  /[\r\n\0\t]/,
  /:\/\//i,
  /\b(?:postgresql|mysql|mongodb|redis):/i,
  /\b(?:password|passwd|secret|token|bearer|apikey|api_key|private\s+key|jwt)\b/i,
  /\beyJ[A-Za-z0-9_-]{8,}/,
  /\bBEGIN\s+[A-Z0-9 ]*PRIVATE\s+KEY\b/i,
  /[A-Za-z]:\\/,
  /\\\\[A-Za-z0-9._-]+/,
  /\/(?:etc|var|app|home|Users|proc|tmp|opt|usr)\//i,
  /[^\s@]+@[^\s@]+\.[^\s@]+/,
  /\b(?:\+62|08)\d{7,}\b/,
  /\b\d{1,3}(?:\.\d{1,3}){3}\b/,
  /\b[A-Z0-9_]{3,}=[^\s]+/,
  /\bat\s+[A-Za-z0-9_$.]+\s*\(/,
  // Transaction numbers (including GMS-YYYYMMDD-XXXX), plate numbers, and raw log/SQL fragments
  /(?:^|[^A-Za-z0-9])(?:TX|TRX|INV|DO|SJ|WB|GSP|GBB|GBJ|GMS)[-_]?\d{4,}[A-Za-z0-9-]*/i,
  /\b(?:nopol|no\.?\s*pol|plat)\b/i,
  /\b(?:SELECT|INSERT|UPDATE|DELETE)\s+.+\s+(?:FROM|INTO|SET)\b/i,
  /\b(?:TypeError|ReferenceError|SyntaxError|Error|Exception|WARN|DEBUG|ERROR)\s*[:[]/,
  /\b(?:timestamp|level|pid|stack|trace)=/i,
];

const SENSITIVE_ID_PATTERN =
  /(?:^|[^A-Za-z0-9])(?:TX|TRX|INV|DO|SJ|WB|GSP|GBB|GBJ|GMS)[-_]?\d{4,}[A-Za-z0-9-]*|(?:password|secret|token|bearer|jwt|apikey)/i;

export function isPlainObject(
  value: unknown,
): value is Record<string, unknown> {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

export function safeFiniteNumber(value: unknown): number | null {
  return typeof value === 'number' && Number.isFinite(value) ? value : null;
}

export function sanitizeIdentifier(
  value: unknown,
  fallback: string | null = null,
  maxLen = 100,
): string | null {
  if (typeof value !== 'string') return fallback;
  const trimmed = value.trim();
  if (
    !trimmed ||
    trimmed.length > maxLen ||
    !STRICT_ID_RE.test(trimmed) ||
    trimmed.includes('..') ||
    SENSITIVE_ID_PATTERN.test(trimmed)
  ) {
    return fallback;
  }
  return trimmed;
}

export function sanitizeHistoryStoreState(value: unknown): HistoryStoreState {
  if (typeof value === 'string' && ALLOWED_HISTORY_STORE_STATES.has(value)) {
    return value as HistoryStoreState;
  }
  return 'INVALID_DATA';
}

export function sanitizeCapacityInfo(
  value: unknown,
): SystemHealthHistoryCapacityInfo | null {
  if (!isPlainObject(value)) return null;
  const nonNegInt = (raw: unknown): number | null =>
    typeof raw === 'number' && Number.isInteger(raw) && raw >= 0 ? raw : null;

  const openCount = nonNegInt(value.openCount);
  const resolvedCount = nonNegInt(value.resolvedCount);
  const droppedResolvedCount = nonNegInt(value.droppedResolvedCount);
  const corruptRecordCount = nonNegInt(value.corruptRecordCount);
  if (
    openCount === null ||
    resolvedCount === null ||
    droppedResolvedCount === null ||
    corruptRecordCount === null ||
    typeof value.capacityOverflow !== 'boolean'
  ) {
    return null;
  }

  const out: SystemHealthHistoryCapacityInfo = {
    openCount,
    resolvedCount,
    droppedResolvedCount,
    capacityOverflow: value.capacityOverflow,
    corruptRecordCount,
  };
  const trendSeriesCount = nonNegInt(value.trendSeriesCount);
  const totalTrendPoints = nonNegInt(value.totalTrendPoints);
  const droppedTrendSeriesCount = nonNegInt(value.droppedTrendSeriesCount);
  const droppedTrendPointsCount = nonNegInt(value.droppedTrendPointsCount);
  if (trendSeriesCount !== null) out.trendSeriesCount = trendSeriesCount;
  if (totalTrendPoints !== null) out.totalTrendPoints = totalTrendPoints;
  if (droppedTrendSeriesCount !== null) {
    out.droppedTrendSeriesCount = droppedTrendSeriesCount;
  }
  if (droppedTrendPointsCount !== null) {
    out.droppedTrendPointsCount = droppedTrendPointsCount;
  }
  return out;
}

export function sanitizeGitSha(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim().toLowerCase();
  return STRICT_SHA40_RE.test(trimmed) ? trimmed : null;
}

export function sanitizeUnit(value: unknown): string {
  if (typeof value !== 'string') return 'none';
  const trimmed = value.trim();
  return ALLOWED_UNITS.has(trimmed) ? trimmed : 'none';
}

export function sanitizePic(value: unknown): string {
  if (typeof value !== 'string') return 'UNASSIGNED';
  const trimmed = value.trim();
  return ALLOWED_PICS.has(trimmed) ? trimmed : 'UNASSIGNED';
}

export function sanitizeRunbookRef(value: unknown): string | null {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim();
  return STRICT_RUNBOOK_RE.test(trimmed) ? trimmed : null;
}

export function sanitizeHealthStatus(value: unknown): HealthStatus {
  return typeof value === 'string' && ALLOWED_HEALTH_STATUSES.has(value)
    ? (value as HealthStatus)
    : 'UNKNOWN';
}

export function isSensitiveText(text: string): boolean {
  return SENSITIVE_TEXT_PATTERNS.some((pattern) => pattern.test(text));
}

export function sanitizeControlledText(
  value: unknown,
  reasonCode: unknown,
  fallback: string | null,
  maxLen = 300,
): string | null {
  if (typeof reasonCode === 'string') {
    const code = reasonCode.trim();
    if (Object.prototype.hasOwnProperty.call(CONTROLLED_REASON_CATALOG, code)) {
      return CONTROLLED_REASON_CATALOG[code];
    }
  }
  if (typeof value !== 'string') return fallback;
  const trimmed = value.trim();
  if (!trimmed || trimmed.length > maxLen || isSensitiveText(trimmed)) {
    return fallback;
  }
  return trimmed;
}

/**
 * Validates backup array strictly without silently dropping null or malformed items.
 * Returns sanitized records plus exact count of invalid items rejected at boundary.
 */
export function sanitizeBackupArray(
  rawBackups: unknown,
  evaluationNowMs: number,
  maxFutureSkewMs = 0,
): {
  backups: BackupRecordInput[] | null;
  invalidRecordCount: number;
} {
  if (rawBackups === null || rawBackups === undefined) {
    return { backups: null, invalidRecordCount: 0 };
  }
  if (!Array.isArray(rawBackups)) {
    return { backups: null, invalidRecordCount: 1 };
  }

  const validRecords: BackupRecordInput[] = [];
  let invalidRecordCount = 0;

  for (const item of rawBackups) {
    if (!isPlainObject(item)) {
      invalidRecordCount += 1;
      continue;
    }

    const backupId = sanitizeIdentifier(item.backupId, null, 100);
    const backupType =
      typeof item.backupType === 'string' &&
      ALLOWED_BACKUP_TYPES.has(item.backupType)
        ? (item.backupType as BackupType)
        : null;
    const localStatus =
      typeof item.localStatus === 'string' &&
      ALLOWED_BACKUP_LOCAL_STATUSES.has(item.localStatus)
        ? (item.localStatus as BackupRecordInput['localStatus'])
        : null;

    const checksumOk =
      item.checksumValid === undefined ||
      item.checksumValid === null ||
      typeof item.checksumValid === 'boolean';
    const hmacOk =
      item.hmacValid === undefined ||
      item.hmacValid === null ||
      typeof item.hmacValid === 'boolean';

    const createdParsed = parseStrictUtcTimestamp(
      item.createdAt as string | number | Date | null | undefined,
      evaluationNowMs,
      { maxFutureSkewMs },
    );

    if (
      !backupId ||
      !backupType ||
      !localStatus ||
      !checksumOk ||
      !hmacOk ||
      !createdParsed.ok
    ) {
      invalidRecordCount += 1;
      continue;
    }

    validRecords.push({
      backupId,
      backupType,
      createdAt: createdParsed.isoUtc,
      localStatus,
      checksumValid:
        typeof item.checksumValid === 'boolean' ? item.checksumValid : null,
      hmacValid: typeof item.hmacValid === 'boolean' ? item.hmacValid : null,
      hmacScope: sanitizeControlledText(item.hmacScope, null, null, 120),
      copyTransferStatus:
        item.copyTransferStatus === 'COPIED' ||
        item.copyTransferStatus === 'ALREADY_VERIFIED' ||
        item.copyTransferStatus === 'FAILED' ||
        item.copyTransferStatus === 'PENDING'
          ? item.copyTransferStatus
          : null,
    });
  }

  return { backups: validRecords, invalidRecordCount };
}

/**
 * Strictly validates and normalizes a raw event record from history store.
 * Returns null if record is structurally corrupt (prevents TypeError on `[null]`, etc.).
 */
export function validateAndNormalizeEventRecord(
  raw: unknown,
  evaluationNowMs: number,
): SystemHealthEventRecord | null {
  if (!isPlainObject(raw)) return null;

  const eventId = sanitizeIdentifier(raw.eventId, null, 80);
  const fingerprint = sanitizeIdentifier(raw.fingerprint, null, 128);
  const logicalId = sanitizeIdentifier(raw.logicalId, null, 80);
  const priority =
    typeof raw.priority === 'string' && ALLOWED_PRIORITIES.has(raw.priority)
      ? (raw.priority as 'P1' | 'P2' | 'INFO')
      : null;
  const state =
    raw.state === 'OPEN' || raw.state === 'RESOLVED' ? raw.state : null;

  const detectedParsed = parseStrictUtcTimestamp(
    raw.detectedAtUtc as string | number | Date | null | undefined,
    evaluationNowMs,
  );

  if (
    !eventId ||
    !fingerprint ||
    !logicalId ||
    !priority ||
    !state ||
    !detectedParsed.ok
  ) {
    return null;
  }

  const firstDetectedParsed =
    raw.firstDetectedAtUtc != null
      ? parseStrictUtcTimestamp(
          raw.firstDetectedAtUtc as string,
          evaluationNowMs,
        )
      : null;
  const startedParsed =
    raw.incidentStartedAtUtc != null
      ? parseStrictUtcTimestamp(
          raw.incidentStartedAtUtc as string,
          evaluationNowMs,
        )
      : null;
  const measuredParsed =
    raw.measuredAtUtc != null
      ? parseStrictUtcTimestamp(raw.measuredAtUtc as string, evaluationNowMs)
      : null;
  const receivedParsed =
    raw.receivedAtUtc != null
      ? parseStrictUtcTimestamp(raw.receivedAtUtc as string, evaluationNowMs)
      : null;
  const validUntilParsed =
    raw.validUntilUtc != null
      ? parseStrictUtcTimestamp(raw.validUntilUtc as string, evaluationNowMs, {
          allowFuture: true,
        })
      : null;
  const ackParsed =
    raw.acknowledgedAtUtc != null
      ? parseStrictUtcTimestamp(
          raw.acknowledgedAtUtc as string,
          evaluationNowMs,
        )
      : null;

  const repeatCount =
    typeof raw.repeatCount === 'number' &&
    Number.isInteger(raw.repeatCount) &&
    raw.repeatCount >= 0
      ? raw.repeatCount
      : 1;

  const reasonCode =
    typeof raw.reasonCode === 'string' &&
    Object.prototype.hasOwnProperty.call(
      CONTROLLED_REASON_CATALOG,
      raw.reasonCode.trim(),
    )
      ? raw.reasonCode.trim()
      : null;

  return {
    eventId,
    fingerprint,
    logicalId,
    priority,
    state,
    metricValue: safeFiniteNumber(raw.metricValue),
    unit: sanitizeUnit(raw.unit),
    reason:
      sanitizeControlledText(
        raw.reason,
        reasonCode,
        'Keterangan disanitasi atau belum tersedia.',
        300,
      ) ?? 'Keterangan disanitasi atau belum tersedia.',
    reasonCode,
    firstDetectedAtUtc: firstDetectedParsed?.ok
      ? firstDetectedParsed.isoUtc
      : detectedParsed.isoUtc,
    incidentStartedAtUtc: startedParsed?.ok ? startedParsed.isoUtc : null,
    detectedAtUtc: detectedParsed.isoUtc,
    measuredAtUtc: measuredParsed?.ok ? measuredParsed.isoUtc : null,
    receivedAtUtc: receivedParsed?.ok ? receivedParsed.isoUtc : null,
    validUntilUtc: validUntilParsed?.ok ? validUntilParsed.isoUtc : null,
    acknowledgedAtUtc: ackParsed?.ok ? ackParsed.isoUtc : null,
    repeatCount,
    pic: sanitizePic(raw.pic),
    firstAction:
      sanitizeControlledText(
        raw.firstAction,
        null,
        'Tinjau kondisi sistem berdasarkan panduan operasional.',
        250,
      ) ?? 'Tinjau kondisi sistem berdasarkan panduan operasional.',
    runbookRef: sanitizeRunbookRef(raw.runbookRef),
  };
}

/**
 * Validates, sanitizes, sorts ascending, deduplicates deterministically, and enforces
 * NO_TRAFFIC => value: null and probe-exclusion invariants on a trend series.
 */
export function validateAndNormalizeTrendSeries(
  rawSeries: unknown,
  evaluationNowMs: number,
  fromMs?: number,
): { series: SystemHealthTrendSeriesRecord | null; corruptPointCount: number } {
  if (!isPlainObject(rawSeries)) {
    return { series: null, corruptPointCount: 1 };
  }

  const logicalId = sanitizeIdentifier(rawSeries.logicalId, null, 80);
  const sourceId = sanitizeIdentifier(rawSeries.sourceId, null, 80);
  if (!logicalId || !sourceId || !Array.isArray(rawSeries.points)) {
    return { series: null, corruptPointCount: 1 };
  }

  let corruptPointCount = 0;
  const byTimestamp = new Map<
    number,
    { point: SystemHealthTrendPointRecord; seq: number | null }
  >();

  for (const rawPt of rawSeries.points) {
    if (!isPlainObject(rawPt)) {
      corruptPointCount += 1;
      continue;
    }

    // Separate and exclude probe traffic points from business series.
    if (rawPt.isProbe === true) {
      continue;
    }

    const measuredParsed = parseStrictUtcTimestamp(
      rawPt.measuredAtUtc as string | number | Date | null | undefined,
      evaluationNowMs,
    );
    if (!measuredParsed.ok) {
      corruptPointCount += 1;
      continue;
    }

    if (fromMs !== undefined && measuredParsed.ms < fromMs) {
      continue;
    }

    const receivedParsed =
      rawPt.receivedAtUtc != null
        ? parseStrictUtcTimestamp(
            rawPt.receivedAtUtc as string,
            evaluationNowMs,
          )
        : null;
    const validUntilParsed =
      rawPt.validUntilUtc != null
        ? parseStrictUtcTimestamp(
            rawPt.validUntilUtc as string,
            evaluationNowMs,
            { allowFuture: true },
          )
        : null;

    const rawSampleCount = safeFiniteNumber(rawPt.sampleCount);
    const sampleCount =
      rawSampleCount !== null && rawSampleCount >= 0 ? rawSampleCount : null;

    let trafficState: 'ACTIVE' | 'NO_TRAFFIC' | 'UNKNOWN' | undefined;
    if (
      rawPt.trafficState === 'ACTIVE' ||
      rawPt.trafficState === 'NO_TRAFFIC' ||
      rawPt.trafficState === 'UNKNOWN'
    ) {
      trafficState = rawPt.trafficState;
    }

    // Enforce NO_TRAFFIC / sampleCount === 0 => value MUST be null (never 184 ms!).
    let value: number | null = safeFiniteNumber(rawPt.value);
    let noteCode =
      typeof rawPt.noteCode === 'string' ? rawPt.noteCode.trim() : null;
    let note = sanitizeControlledText(rawPt.note, noteCode, null, 200);

    if (trafficState === 'NO_TRAFFIC' || sampleCount === 0) {
      trafficState = 'NO_TRAFFIC';
      value = null;
      noteCode = 'NO_TRAFFIC';
      note = CONTROLLED_REASON_CATALOG.NO_TRAFFIC;
    } else if (value !== null && value < 0) {
      value = null;
      corruptPointCount += 1;
    }

    const seq = safeFiniteNumber(rawPt.sequence);
    const candidate: SystemHealthTrendPointRecord = {
      measuredAtUtc: measuredParsed.isoUtc,
      receivedAtUtc: receivedParsed?.ok ? receivedParsed.isoUtc : null,
      validUntilUtc: validUntilParsed?.ok ? validUntilParsed.isoUtc : null,
      value,
      trafficState,
      sampleCount,
      note,
      noteCode:
        noteCode &&
        Object.prototype.hasOwnProperty.call(
          CONTROLLED_REASON_CATALOG,
          noteCode,
        )
          ? noteCode
          : null,
    };

    const existing = byTimestamp.get(measuredParsed.ms);
    if (!existing) {
      byTimestamp.set(measuredParsed.ms, { point: candidate, seq });
    } else if (seq !== null && existing.seq !== null && seq > existing.seq) {
      byTimestamp.set(measuredParsed.ms, { point: candidate, seq });
    }
    // Otherwise keep existing deterministically (no silent overwrite on ambiguous tie).
  }

  const sortedPoints = Array.from(byTimestamp.entries())
    .sort((a, b) => a[0] - b[0])
    .map((entry) => entry[1].point);

  return {
    series: {
      logicalId,
      label:
        sanitizeControlledText(rawSeries.label, null, logicalId, 120) ??
        logicalId,
      unit: sanitizeUnit(rawSeries.unit),
      storageLayer:
        rawSeries.storageLayer === 'WINDOWS_PHYSICAL' ||
        rawSeries.storageLayer === 'DOCKER_WSL_VIRTUAL' ||
        rawSeries.storageLayer === 'APPLICATION'
          ? rawSeries.storageLayer
          : undefined,
      sourceId,
      points: sortedPoints,
    },
    corruptPointCount,
  };
}
