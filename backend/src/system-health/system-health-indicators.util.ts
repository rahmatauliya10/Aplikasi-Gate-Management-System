/**
 * GMS v6.1.0 — PR-1: System Health Monitoring Indicator Calculation (Pure Functions)
 *
 * Scope:
 * - Pure, side-effect-free indicator calculations using a single consistent `evaluationNowMs` (UTC).
 * - Zero I/O, zero NestJS/Prisma/filesystem dependencies, zero mutation of existing API/scheduler/backup behavior.
 * - Locked 6-hour RPO policy (`RPO_POLICY_MS`); cannot be relaxed silently by caller parameters.
 * - Explicitly separates:
 *   1. Automatic backup schedule age (`AUTOMATIC_6HR`) vs legacy startup catch-up (`performSlaCatchUpCheck`)
 *   2. Latest valid local recovery point (any verified backup type; never masks automatic schedule)
 *   3. Backup execution failure (`localStatus === 'FAILED'`) vs integrity failure (`checksumValid/hmacValid === false`)
 *   4. Independent offsite copy proof (requires all 4 matching proofs + valid non-future verification timestamp)
 *   5. Restore drill failure (minimum WARNING/P2)
 *   6. Source data freshness (HEALTHY / STALE / UNKNOWN; strictest bound, order & tie-break protection)
 *   7. Overall system status (HEALTHY / ACTION_REQUIRED / CRITICAL / STALE / UNKNOWN; preserves proven P1)
 */

export const RPO_POLICY_HOURS = 6;
export const RPO_POLICY_MS = RPO_POLICY_HOURS * 60 * 60 * 1000; // 21,600,000 ms (LOCKED)
export const RTO_PROPOSED_TARGET_MINUTES = 30; // PENDING_IT_APPROVAL
export const RTO_SCRIPT_DEFAULT_TIMEOUT_SECONDS = 600; // TEST_PARAMETER_ONLY
export const BACKUP_COPY_SELECTION_WINDOW_HOURS = 8; // Does NOT alter 6h RPO policy
export const MAX_JS_DATE_MS = 8_640_000_000_000_000; // ECMAScript Date range limit

export type HealthStatus =
  'HEALTHY' | 'WARNING' | 'CRITICAL' | 'STALE' | 'UNKNOWN';

export type OverallSystemStatus =
  'HEALTHY' | 'ACTION_REQUIRED' | 'CRITICAL' | 'STALE' | 'UNKNOWN';

export type PriorityLevel = 'P1' | 'P2' | 'INFO' | 'NONE';

export type BackupType =
  | 'AUTOMATIC_6HR'
  | 'MANUAL_EXPLICIT'
  | 'MANUAL_PRE_UPDATE'
  | 'AUTO_PRE_RESTORE';

export type IntegrityStatus = 'VERIFIED' | 'FAILED' | 'UNKNOWN';

export type BackupAttemptStatus = 'VERIFIED' | 'FAILED' | 'UNKNOWN';

export type IndependentCopyStatus =
  'PROVEN' | 'NOT_PROVEN' | 'FAILED' | 'UNKNOWN';

export type TrafficState = 'ACTIVE' | 'NO_TRAFFIC' | 'UNKNOWN';

export type TimestampFailureReason =
  | 'MISSING'
  | 'INVALID_FORMAT'
  | 'FUTURE_TIMESTAMP'
  | 'OUT_OF_ORDER'
  | 'RECEIVED_BEFORE_MEASURED'
  | 'AMBIGUOUS_ORDER'
  | 'MISSING_FRESHNESS_BOUND';

export type TimestampInput = string | number | Date | null | undefined;

export type ParsedTimestampResult =
  | {
      ok: true;
      ms: number;
      isoUtc: string;
    }
  | {
      ok: false;
      reason: TimestampFailureReason;
      detail: string;
    };

const STRICT_ISO_UTC_OR_OFFSET_RE =
  /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,3}))?(Z|([+-])(\d{2}):(\d{2}))$/;

function isValidEvaluationNow(ms: number): boolean {
  return (
    typeof ms === 'number' &&
    Number.isFinite(ms) &&
    ms >= 0 &&
    ms <= MAX_JS_DATE_MS
  );
}

function safeIsoUtc(ms: number): string {
  return isValidEvaluationNow(ms) ? new Date(ms).toISOString() : '';
}

function stableCanonicalStringify(value: unknown): string {
  if (value === null || typeof value !== 'object') {
    return JSON.stringify(value) ?? 'undefined';
  }
  if (Array.isArray(value)) {
    return `[${value.map(stableCanonicalStringify).join(',')}]`;
  }
  const obj = value as Record<string, unknown>;
  const keys = Object.keys(obj).sort();
  return `{${keys
    .map((k) => `${JSON.stringify(k)}:${stableCanonicalStringify(obj[k])}`)
    .join(',')}}`;
}

/**
 * Parses a timestamp strictly in UTC milliseconds against a single `evaluationNowMs`.
 * Never throws on out-of-range JS Date values. Rejects missing values, calendar rollover
 * (e.g. 2026-02-30), strings without explicit timezone offset, negative/non-finite/out-of-range
 * numbers, and future timestamps beyond `maxFutureSkewMs`.
 */
export function parseStrictUtcTimestamp(
  raw: TimestampInput,
  evaluationNowMs: number,
  options?: {
    allowFuture?: boolean;
    maxFutureSkewMs?: number;
  },
): ParsedTimestampResult {
  if (!isValidEvaluationNow(evaluationNowMs)) {
    return {
      ok: false,
      reason: 'INVALID_FORMAT',
      detail: 'Waktu evaluasi sistem tidak valid.',
    };
  }

  if (raw === null || raw === undefined) {
    return {
      ok: false,
      reason: 'MISSING',
      detail: 'Timestamp tidak tersedia.',
    };
  }

  let ms: number;

  if (typeof raw === 'number') {
    if (!Number.isFinite(raw) || raw < 0 || raw > MAX_JS_DATE_MS) {
      return {
        ok: false,
        reason: 'INVALID_FORMAT',
        detail: 'Timestamp numerik tidak valid atau di luar jangkauan Date.',
      };
    }
    ms = raw;
  } else if (raw instanceof Date) {
    ms = raw.getTime();
    if (!Number.isFinite(ms) || ms < 0 || ms > MAX_JS_DATE_MS) {
      return {
        ok: false,
        reason: 'INVALID_FORMAT',
        detail: 'Objek Date tidak valid atau di luar jangkauan Date.',
      };
    }
  } else if (typeof raw === 'string') {
    const trimmed = raw.trim();
    if (!trimmed) {
      return {
        ok: false,
        reason: 'MISSING',
        detail: 'Timestamp string kosong.',
      };
    }

    const match = STRICT_ISO_UTC_OR_OFFSET_RE.exec(trimmed);
    if (!match) {
      return {
        ok: false,
        reason: 'INVALID_FORMAT',
        detail: 'Format timestamp wajib ISO-8601 lengkap dengan zona waktu.',
      };
    }

    const year = Number(match[1]);
    const month = Number(match[2]);
    const day = Number(match[3]);
    const hour = Number(match[4]);
    const minute = Number(match[5]);
    const second = Number(match[6]);
    const millisecond = match[7] ? Number(match[7].padEnd(3, '0')) : 0;
    const tzToken = match[8];
    const tzSign = match[9];
    const tzHour = match[10] ? Number(match[10]) : 0;
    const tzMin = match[11] ? Number(match[11]) : 0;

    if (
      month < 1 ||
      month > 12 ||
      day < 1 ||
      day > 31 ||
      hour > 23 ||
      minute > 59 ||
      second > 59 ||
      tzHour > 23 ||
      tzMin > 59
    ) {
      return {
        ok: false,
        reason: 'INVALID_FORMAT',
        detail: 'Komponen tanggal atau waktu di luar batas kalender.',
      };
    }

    // Verify exact calendar date to prevent JS silent rollover (e.g. Feb 30 -> Mar 2).
    const calendarCheck = new Date(
      Date.UTC(year, month - 1, day, hour, minute, second, millisecond),
    );
    if (
      calendarCheck.getUTCFullYear() !== year ||
      calendarCheck.getUTCMonth() !== month - 1 ||
      calendarCheck.getUTCDate() !== day
    ) {
      return {
        ok: false,
        reason: 'INVALID_FORMAT',
        detail: 'Tanggal tidak valid pada kalender Gregorian.',
      };
    }

    const offsetMs =
      tzToken === 'Z'
        ? 0
        : (tzSign === '+' ? 1 : -1) * (tzHour * 60 + tzMin) * 60 * 1000;

    ms = calendarCheck.getTime() - offsetMs;
    if (!Number.isFinite(ms) || ms < 0 || ms > MAX_JS_DATE_MS) {
      return {
        ok: false,
        reason: 'INVALID_FORMAT',
        detail: 'Timestamp berada di luar jangkauan Date JavaScript.',
      };
    }
  } else {
    return {
      ok: false,
      reason: 'INVALID_FORMAT',
      detail: 'Tipe data timestamp tidak didukung.',
    };
  }

  const rawSkew = options?.maxFutureSkewMs ?? 0;
  const maxFutureSkewMs =
    Number.isFinite(rawSkew) && rawSkew >= 0 ? rawSkew : 0;
  if (!options?.allowFuture && ms > evaluationNowMs + maxFutureSkewMs) {
    return {
      ok: false,
      reason: 'FUTURE_TIMESTAMP',
      detail: 'Timestamp berada di masa depan terhadap waktu evaluasi.',
    };
  }

  return {
    ok: true,
    ms,
    isoUtc: new Date(ms).toISOString(),
  };
}

export interface SourceFreshnessInput {
  sourceId: string;
  measuredAt: TimestampInput;
  receivedAt?: TimestampInput;
  validUntil?: TimestampInput;
  maxAgeMs?: number;
  maxFutureSkewMs?: number;
  maxReceiveSkewMs?: number;
  previousAcceptedMeasuredAt?: TimestampInput;
}

export interface SourceFreshnessResult {
  sourceId: string;
  status: 'HEALTHY' | 'STALE' | 'UNKNOWN';
  accepted: boolean;
  preservePrevious: boolean;
  failureReason: TimestampFailureReason | 'EXPIRED' | null;
  reason: string;
  measuredAtUtc: string | null;
  receivedAtUtc: string | null;
  validUntilUtc: string | null;
  ageMs: number | null;
}

function unknownFreshness(
  sourceId: string,
  failureReason: TimestampFailureReason,
  reason: string,
  measuredAtUtc: string | null = null,
  receivedAtUtc: string | null = null,
): SourceFreshnessResult {
  return {
    sourceId,
    status: 'UNKNOWN',
    accepted: false,
    preservePrevious: true,
    failureReason,
    reason,
    measuredAtUtc,
    receivedAtUtc,
    validUntilUtc: null,
    ageMs: null,
  };
}

/**
 * Evaluates freshness, validity, future/receive skew, monotonic ordering, and
 * strictest freshness bound (when both `validUntil` and `maxAgeMs` are provided)
 * using a single `evaluationNowMs`.
 */
export function evaluateSourceFreshness(
  input: SourceFreshnessInput,
  evaluationNowMs: number,
): SourceFreshnessResult {
  if (!isValidEvaluationNow(evaluationNowMs)) {
    return unknownFreshness(
      input.sourceId,
      'INVALID_FORMAT',
      'Waktu evaluasi sistem tidak valid.',
    );
  }

  const rawFutureSkew = input.maxFutureSkewMs ?? 0;
  const maxFutureSkewMs =
    Number.isFinite(rawFutureSkew) && rawFutureSkew >= 0 ? rawFutureSkew : 0;
  const rawReceiveSkew = input.maxReceiveSkewMs ?? 0;
  const maxReceiveSkewMs =
    Number.isFinite(rawReceiveSkew) && rawReceiveSkew >= 0 ? rawReceiveSkew : 0;

  const measured = parseStrictUtcTimestamp(input.measuredAt, evaluationNowMs, {
    maxFutureSkewMs,
  });
  if (!measured.ok) {
    return unknownFreshness(input.sourceId, measured.reason, measured.detail);
  }

  let receivedIsoUtc: string | null = null;
  if (input.receivedAt != null) {
    const received = parseStrictUtcTimestamp(
      input.receivedAt,
      evaluationNowMs,
      { maxFutureSkewMs },
    );
    if (!received.ok) {
      return unknownFreshness(
        input.sourceId,
        received.reason,
        `Waktu terima tidak valid: ${received.detail}`,
        measured.isoUtc,
      );
    }
    if (received.ms + maxReceiveSkewMs < measured.ms) {
      return unknownFreshness(
        input.sourceId,
        'RECEIVED_BEFORE_MEASURED',
        'Waktu penerimaan lebih awal daripada waktu pengukuran di luar toleransi.',
        measured.isoUtc,
        received.isoUtc,
      );
    }
    receivedIsoUtc = received.isoUtc;
  }

  if (input.previousAcceptedMeasuredAt != null) {
    const prev = parseStrictUtcTimestamp(
      input.previousAcceptedMeasuredAt,
      evaluationNowMs,
      { maxFutureSkewMs },
    );
    if (prev.ok && measured.ms < prev.ms) {
      return unknownFreshness(
        input.sourceId,
        'OUT_OF_ORDER',
        'Data diterima tidak berurutan (lebih lama dari waktu ukur sah terakhir).',
        prev.isoUtc,
        receivedIsoUtc,
      );
    }
  }

  let validUntilMs: number | null = null;
  if (input.validUntil != null) {
    const validUntil = parseStrictUtcTimestamp(
      input.validUntil,
      evaluationNowMs,
      { allowFuture: true },
    );
    if (!validUntil.ok) {
      return unknownFreshness(
        input.sourceId,
        validUntil.reason,
        `Masa berlaku sumber tidak valid: ${validUntil.detail}`,
        measured.isoUtc,
        receivedIsoUtc,
      );
    }
    validUntilMs = validUntil.ms;
  }

  const hasValidMaxAge =
    typeof input.maxAgeMs === 'number' &&
    Number.isFinite(input.maxAgeMs) &&
    input.maxAgeMs >= 0;

  if (validUntilMs === null && !hasValidMaxAge) {
    return unknownFreshness(
      input.sourceId,
      'MISSING_FRESHNESS_BOUND',
      'Data sumber tidak memiliki batas kesegaran (validUntil atau maxAgeMs) yang valid.',
      measured.isoUtc,
      receivedIsoUtc,
    );
  }

  // Use the STRICTEST expiry bound when both validUntil and maxAgeMs are provided.
  const maxAgeExpiryMs = hasValidMaxAge
    ? measured.ms + (input.maxAgeMs as number)
    : null;
  let effectiveExpiryMs: number;
  if (validUntilMs !== null && maxAgeExpiryMs !== null) {
    effectiveExpiryMs = Math.min(validUntilMs, maxAgeExpiryMs);
  } else if (validUntilMs !== null) {
    effectiveExpiryMs = validUntilMs;
  } else {
    effectiveExpiryMs = maxAgeExpiryMs as number;
  }

  const ageMs = Math.max(0, evaluationNowMs - measured.ms);

  if (evaluationNowMs > effectiveExpiryMs) {
    return {
      sourceId: input.sourceId,
      status: 'STALE',
      accepted: true,
      preservePrevious: false,
      failureReason: 'EXPIRED',
      reason: 'Data melewati batas kesegaran paling ketat sumber.',
      measuredAtUtc: measured.isoUtc,
      receivedAtUtc: receivedIsoUtc,
      validUntilUtc: safeIsoUtc(effectiveExpiryMs),
      ageMs,
    };
  }

  return {
    sourceId: input.sourceId,
    status: 'HEALTHY',
    accepted: true,
    preservePrevious: false,
    failureReason: null,
    reason: 'Sumber segar dan valid.',
    measuredAtUtc: measured.isoUtc,
    receivedAtUtc: receivedIsoUtc,
    validUntilUtc: safeIsoUtc(effectiveExpiryMs),
    ageMs,
  };
}

export interface SampleEnvelope<T> {
  measuredAt: TimestampInput;
  receivedAt?: TimestampInput;
  validUntil?: TimestampInput;
  sequence?: number;
  payload: T;
}

/**
 * Selects the newest valid sample from an arrival-ordered list without allowing
 * invalid, future, received-before-measured, out-of-order, or ambiguous same-timestamp
 * samples with conflicting payloads to overwrite newer valid data.
 */
export function selectLatestOrderedSample<T>(
  sourceId: string,
  samples: Array<SampleEnvelope<T>> | null | undefined,
  evaluationNowMs: number,
  options?: {
    maxAgeMs?: number;
    maxFutureSkewMs?: number;
    maxReceiveSkewMs?: number;
  },
): {
  latest: SampleEnvelope<T> | null;
  freshness: SourceFreshnessResult;
  rejectedCount: number;
  rejectedReasons: TimestampFailureReason[];
} {
  if (!isValidEvaluationNow(evaluationNowMs)) {
    return {
      latest: null,
      freshness: unknownFreshness(
        sourceId,
        'INVALID_FORMAT',
        'Waktu evaluasi sistem tidak valid.',
      ),
      rejectedCount: samples?.length ?? 0,
      rejectedReasons: ['INVALID_FORMAT'],
    };
  }

  if (!samples || samples.length === 0) {
    return {
      latest: null,
      freshness: unknownFreshness(
        sourceId,
        'MISSING',
        'Belum ada sampel dari sumber.',
      ),
      rejectedCount: 0,
      rejectedReasons: [],
    };
  }

  let currentSample: SampleEnvelope<T> | null = null;
  let currentFreshness: SourceFreshnessResult | null = null;
  let currentPayloadKey = '';
  let rejectedCount = 0;
  const rejectedReasons: TimestampFailureReason[] = [];

  for (const sample of samples) {
    const evalResult = evaluateSourceFreshness(
      {
        sourceId,
        measuredAt: sample.measuredAt,
        receivedAt: sample.receivedAt,
        validUntil: sample.validUntil,
        maxAgeMs: options?.maxAgeMs,
        maxFutureSkewMs: options?.maxFutureSkewMs,
        maxReceiveSkewMs: options?.maxReceiveSkewMs,
        previousAcceptedMeasuredAt: currentFreshness?.measuredAtUtc,
      },
      evaluationNowMs,
    );

    if (!evalResult.accepted) {
      rejectedCount += 1;
      if (evalResult.failureReason && evalResult.failureReason !== 'EXPIRED') {
        rejectedReasons.push(evalResult.failureReason);
      }
      continue;
    }

    const nextPayloadKey = stableCanonicalStringify(sample.payload);
    if (
      currentSample &&
      currentFreshness &&
      evalResult.measuredAtUtc === currentFreshness.measuredAtUtc &&
      nextPayloadKey !== currentPayloadKey
    ) {
      const hasValidOrderProof =
        typeof currentSample.sequence === 'number' &&
        Number.isFinite(currentSample.sequence) &&
        typeof sample.sequence === 'number' &&
        Number.isFinite(sample.sequence) &&
        sample.sequence > currentSample.sequence;

      if (!hasValidOrderProof) {
        rejectedCount += 1;
        rejectedReasons.push('AMBIGUOUS_ORDER');
        continue;
      }
    }

    currentSample = sample;
    currentFreshness = evalResult;
    currentPayloadKey = nextPayloadKey;
  }

  if (!currentSample || !currentFreshness) {
    return {
      latest: null,
      freshness: unknownFreshness(
        sourceId,
        rejectedReasons[0] ?? 'MISSING',
        'Seluruh sampel ditolak karena tidak valid atau melanggar aturan urutan.',
      ),
      rejectedCount,
      rejectedReasons,
    };
  }

  return {
    latest: currentSample,
    freshness: currentFreshness,
    rejectedCount,
    rejectedReasons,
  };
}

export interface BackupRecordInput {
  backupId: string;
  backupType: BackupType;
  createdAt: TimestampInput;
  localStatus: BackupAttemptStatus;
  checksumValid?: boolean | null;
  hmacValid?: boolean | null;
  hmacScope?: string | null;
  copyAttemptAt?: TimestampInput;
  copyTransferStatus?:
    'COPIED' | 'ALREADY_VERIFIED' | 'FAILED' | 'PENDING' | null;
}

export interface IndependentCopyProofInput {
  backupId: string | null | undefined;
  sourceCreatedAt: TimestampInput;
  itLocationClassification:
    'SEPARATE_PHYSICAL_LOCATION' | 'SAME_HOST' | 'UNKNOWN' | null | undefined;
  destinationIntegrityStatus:
    'VERIFIED' | 'FAILED' | 'PENDING' | 'UNKNOWN' | null | undefined;
  verifiedAt?: TimestampInput;
}

export interface RestoreDrillInput {
  status: 'PASSED' | 'FAILED' | 'UNKNOWN' | null | undefined;
  actualDurationSeconds: number | null | undefined;
  testedAt?: TimestampInput;
}

export interface BackupMonitoringInput {
  /** `null`/`undefined` = source unavailable; `[]` = complete scan found zero backups. */
  backups: BackupRecordInput[] | null | undefined;
  /** Must be `true` only when the source scan finished completely without errors. */
  evidenceComplete: boolean;
  independentCopyProof?: IndependentCopyProofInput | null;
  restoreDrill?: RestoreDrillInput | null;
  maxFutureSkewMs?: number;
}

export interface BackupMonitoringResult {
  evaluationNowUtc: string;
  overallStatus: HealthStatus;
  priority: PriorityLevel;
  pic: string | null;
  reason: string;
  firstAction: string | null;
  noAutoRestore: true;
  automaticSchedule: {
    status: HealthStatus;
    latestAttemptAtUtc: string | null;
    latestAttemptResult: BackupAttemptStatus | null;
    latestAttemptFailed: boolean;
    latestValidBackupId: string | null;
    latestValidAtUtc: string | null;
    ageMs: number | null;
    isOverdue: boolean;
    overdueMs: number;
    /** Exact mirror of existing `performSlaCatchUpCheck()` (uses latest `VERIFIED` across ALL types, `>= 6h`). */
    legacyCatchUpTriggered: boolean;
    /** True when automatic schedule is >= 6h old, yet legacy startup catch-up stays false due to newer manual backup. */
    legacyCatchUpMaskedByManual: boolean;
    autoScheduleCatchUpDue: boolean;
  };
  latestValidLocalPoint: {
    backupId: string | null;
    backupType: BackupType | null;
    sourceCreatedAtUtc: string | null;
    ageMs: number | null;
    withinRpoWindow: boolean;
    masksAutomaticSchedule: false;
  };
  backupFailure: {
    latestAttemptFailed: boolean;
    latestAutoAttemptFailed: boolean;
    failureVisible: boolean;
    backupId: string | null;
    backupType: BackupType | null;
    failedAtUtc: string | null;
    reason: string | null;
  };
  integrity: {
    status: IntegrityStatus;
    latestFailureVisible: boolean;
    latestFailureBackupId: string | null;
    latestFailureAtUtc: string | null;
    latestFailureReason: string | null;
    hmacScopeNote: string;
  };
  independentCopy: {
    status: IndependentCopyStatus;
    label: string;
    matchedChecks: {
      itLocationSeparate: boolean;
      backupIdMatch: boolean;
      sourceTimestampMatch: boolean;
      destinationIntegrityVerified: boolean;
      verificationTimeValid: boolean;
    };
    sourceBackupId: string | null;
    sourceBackupType: BackupType | null;
    sourceAgeMs: number | null;
    copyTransferStatus: BackupRecordInput['copyTransferStatus'];
    reason: string;
  };
  rtoGovernance: {
    rpoPolicy: {
      value: number;
      unit: 'hours';
      approvalStatus: 'APPROVED_POLICY';
    };
    rtoProposedTarget: {
      value: number;
      unit: 'minutes';
      approvalStatus: 'PENDING_IT_APPROVAL';
    };
    scriptDefaultTimeout: {
      value: number;
      unit: 'seconds';
      role: 'TEST_PARAMETER_ONLY';
    };
    actualRestoreDuration: {
      value: number | null;
      unit: 'seconds';
      status: 'PASSED' | 'FAILED' | 'UNKNOWN';
      testedAtUtc: string | null;
    };
  };
  selectionWindowNote: string;
  rejectedRecordCount: number;
}

const DEFAULT_HMAC_SCOPE_NOTE =
  'HMAC manifest saat ini hanya mencakup backupId:checksums.dump (belum mencakup seluruh artefak/backupType/offsiteStatus).';

function isBackupExecutionFailed(record: BackupRecordInput): boolean {
  return record.localStatus === 'FAILED';
}

function isIntegrityFailed(record: BackupRecordInput): boolean {
  return record.checksumValid === false || record.hmacValid === false;
}

function isIntegrityVerified(record: BackupRecordInput): boolean {
  return record.checksumValid === true && record.hmacValid === true;
}

function getIntegrityFailureReason(record: BackupRecordInput): string {
  if (record.hmacValid === false) return 'Verifikasi HMAC manifest gagal.';
  return 'Verifikasi checksum SHA-256 gagal.';
}

function unknownBackupResult(
  evaluationNowUtc: string,
  rtoGovernance: BackupMonitoringResult['rtoGovernance'],
  selectionWindowNote: string,
  reason: string,
  rejectedRecordCount = 0,
): BackupMonitoringResult {
  return {
    evaluationNowUtc,
    overallStatus: 'UNKNOWN',
    priority: 'NONE',
    pic: null,
    reason,
    firstAction:
      'Periksa ketersediaan dan validitas sumber data backup sebelum mengambil kesimpulan.',
    noAutoRestore: true,
    automaticSchedule: {
      status: 'UNKNOWN',
      latestAttemptAtUtc: null,
      latestAttemptResult: null,
      latestAttemptFailed: false,
      latestValidBackupId: null,
      latestValidAtUtc: null,
      ageMs: null,
      isOverdue: false,
      overdueMs: 0,
      legacyCatchUpTriggered: false,
      legacyCatchUpMaskedByManual: false,
      autoScheduleCatchUpDue: false,
    },
    latestValidLocalPoint: {
      backupId: null,
      backupType: null,
      sourceCreatedAtUtc: null,
      ageMs: null,
      withinRpoWindow: false,
      masksAutomaticSchedule: false,
    },
    backupFailure: {
      latestAttemptFailed: false,
      latestAutoAttemptFailed: false,
      failureVisible: false,
      backupId: null,
      backupType: null,
      failedAtUtc: null,
      reason: null,
    },
    integrity: {
      status: 'UNKNOWN',
      latestFailureVisible: false,
      latestFailureBackupId: null,
      latestFailureAtUtc: null,
      latestFailureReason: null,
      hmacScopeNote: DEFAULT_HMAC_SCOPE_NOTE,
    },
    independentCopy: {
      status: 'UNKNOWN',
      label: 'Belum terbukti',
      matchedChecks: {
        itLocationSeparate: false,
        backupIdMatch: false,
        sourceTimestampMatch: false,
        destinationIntegrityVerified: false,
        verificationTimeValid: false,
      },
      sourceBackupId: null,
      sourceBackupType: null,
      sourceAgeMs: null,
      copyTransferStatus: null,
      reason: 'Bukti backup sumber belum tersedia atau tidak valid.',
    },
    rtoGovernance,
    selectionWindowNote,
    rejectedRecordCount,
  };
}

/**
 * Evaluates backup & DR indicators with locked 6-hour RPO policy (`RPO_POLICY_MS`).
 * Status rules:
 * - HEALTHY: auto <= 6h, integrity VERIFIED (checksum + HMAC true), independent copy PROVEN, restore drill not FAILED, no invalid metadata.
 * - WARNING (P2): auto overdue/failed while local valid point <= 6h exists, auto execution failed then manual succeeded, independent copy NOT_PROVEN/SAME_HOST, or restore drill FAILED.
 * - CRITICAL (P1): integrity FAILED (checksum/HMAC or destination integrity FAILED), OR complete clean evidence shows no valid local point <= 6h.
 * - UNKNOWN: source unavailable, invalid clock, incomplete evidence, integrity unverified, or metadata rejected preventing a clean conclusion.
 */
export function evaluateBackupMonitoring(
  input: BackupMonitoringInput,
  evaluationNowMs: number,
): BackupMonitoringResult {
  const validNow = isValidEvaluationNow(evaluationNowMs);
  const evaluationNowUtc = validNow ? safeIsoUtc(evaluationNowMs) : '';
  const rpoLimitMs = RPO_POLICY_MS; // Locked: cannot be overridden by callers.
  const rawSkew = input.maxFutureSkewMs ?? 0;
  const maxFutureSkewMs =
    Number.isFinite(rawSkew) && rawSkew >= 0 ? rawSkew : 0;

  const restoreDurationValue =
    typeof input.restoreDrill?.actualDurationSeconds === 'number' &&
    Number.isFinite(input.restoreDrill.actualDurationSeconds) &&
    input.restoreDrill.actualDurationSeconds >= 0
      ? input.restoreDrill.actualDurationSeconds
      : null;

  let restoreTestedAtUtc: string | null = null;
  if (validNow && input.restoreDrill?.testedAt != null) {
    const parsedRestore = parseStrictUtcTimestamp(
      input.restoreDrill.testedAt,
      evaluationNowMs,
      { maxFutureSkewMs },
    );
    if (parsedRestore.ok) restoreTestedAtUtc = parsedRestore.isoUtc;
  }

  const restoreDrillStatus =
    input.restoreDrill?.status === 'PASSED' ||
    input.restoreDrill?.status === 'FAILED'
      ? input.restoreDrill.status
      : 'UNKNOWN';

  const rtoGovernance: BackupMonitoringResult['rtoGovernance'] = {
    rpoPolicy: {
      value: RPO_POLICY_HOURS,
      unit: 'hours',
      approvalStatus: 'APPROVED_POLICY',
    },
    rtoProposedTarget: {
      value: RTO_PROPOSED_TARGET_MINUTES,
      unit: 'minutes',
      approvalStatus: 'PENDING_IT_APPROVAL',
    },
    scriptDefaultTimeout: {
      value: RTO_SCRIPT_DEFAULT_TIMEOUT_SECONDS,
      unit: 'seconds',
      role: 'TEST_PARAMETER_ONLY',
    },
    actualRestoreDuration: {
      value: restoreDurationValue,
      unit: 'seconds',
      status: restoreDrillStatus,
      testedAtUtc: restoreTestedAtUtc,
    },
  };

  const selectionWindowNote = `Batas seleksi penyalin ${BACKUP_COPY_SELECTION_WINDOW_HOURS} jam tidak mengubah target RPO ${RPO_POLICY_HOURS} jam.`;

  if (!validNow || !input.backups) {
    return unknownBackupResult(
      evaluationNowUtc,
      rtoGovernance,
      selectionWindowNote,
      !validNow
        ? 'Waktu evaluasi sistem tidak valid.'
        : 'Sumber data backup belum tersedia atau tidak valid.',
    );
  }

  let rejectedRecordCount = 0;
  const parsedRecords: Array<{
    record: BackupRecordInput;
    createdMs: number;
    createdIsoUtc: string;
  }> = [];

  for (const record of input.backups) {
    const parsedCreated = parseStrictUtcTimestamp(
      record.createdAt,
      evaluationNowMs,
      { maxFutureSkewMs },
    );
    if (!parsedCreated.ok || !record.backupId?.trim()) {
      rejectedRecordCount += 1;
      continue;
    }
    parsedRecords.push({
      record,
      createdMs: parsedCreated.ms,
      createdIsoUtc: parsedCreated.isoUtc,
    });
  }

  // Sort newest first by valid source UTC timestamp.
  parsedRecords.sort((a, b) => b.createdMs - a.createdMs);

  // If records exist solely as invalid metadata, do NOT conclude "no backup" (CRITICAL).
  if (parsedRecords.length === 0 && rejectedRecordCount > 0) {
    return unknownBackupResult(
      evaluationNowUtc,
      rtoGovernance,
      selectionWindowNote,
      'Metadata backup tidak valid; tidak dapat menyimpulkan ketiadaan backup.',
      rejectedRecordCount,
    );
  }

  // Mirror legacy `getSystemStatus()` line 580: latest `localStatus === 'VERIFIED'` across ALL types.
  const legacyLatestLocalVerified =
    parsedRecords.find((entry) => entry.record.localStatus === 'VERIFIED') ??
    null;

  // Separate unverified backup candidates from strictly verified recovery points.
  // Only records with `localStatus === 'VERIFIED' && checksumValid === true && hmacValid === true`
  // qualify as verified recovery points (`latestValidLocal` / `latestValidAuto`).
  const localCandidates = parsedRecords.filter(
    (entry) =>
      entry.record.localStatus === 'VERIFIED' &&
      !isIntegrityFailed(entry.record),
  );
  const verifiedLocalRecords = localCandidates.filter((entry) =>
    isIntegrityVerified(entry.record),
  );
  const unverifiedLocalCandidates = localCandidates.filter(
    (entry) => !isIntegrityVerified(entry.record),
  );

  const autoRecords = parsedRecords.filter(
    (entry) => entry.record.backupType === 'AUTOMATIC_6HR',
  );
  const autoCandidates = autoRecords.filter(
    (entry) =>
      entry.record.localStatus === 'VERIFIED' &&
      !isIntegrityFailed(entry.record),
  );
  const verifiedAutoRecords = autoCandidates.filter((entry) =>
    isIntegrityVerified(entry.record),
  );
  const unverifiedAutoCandidates = autoCandidates.filter(
    (entry) => !isIntegrityVerified(entry.record),
  );

  const latestAttemptOverall = parsedRecords[0] ?? null;
  const latestValidLocal = verifiedLocalRecords[0] ?? null;
  const latestAutoAttempt = autoRecords[0] ?? null;
  const latestValidAuto = verifiedAutoRecords[0] ?? null;

  const isLatestAttemptUnverified =
    latestAttemptOverall !== null &&
    latestAttemptOverall.record.localStatus === 'VERIFIED' &&
    !isIntegrityFailed(latestAttemptOverall.record) &&
    !isIntegrityVerified(latestAttemptOverall.record);
  const isLatestAutoAttemptUnverified =
    latestAutoAttempt !== null &&
    latestAutoAttempt.record.localStatus === 'VERIFIED' &&
    !isIntegrityFailed(latestAutoAttempt.record) &&
    !isIntegrityVerified(latestAutoAttempt.record);

  const hasOnlyUnverifiedLocalCandidates =
    latestValidLocal === null && unverifiedLocalCandidates.length > 0;
  const hasOnlyUnverifiedAutoCandidates =
    latestValidAuto === null && unverifiedAutoCandidates.length > 0;
  const hasUnknownLocalStatus = parsedRecords.some(
    (entry) => entry.record.localStatus === 'UNKNOWN',
  );
  const hasUnknownAutoLocalStatus = autoRecords.some(
    (entry) => entry.record.localStatus === 'UNKNOWN',
  );

  // Automatic schedule evaluation (exact ms BEFORE rounding).
  const autoAgeMs = latestValidAuto
    ? evaluationNowMs - latestValidAuto.createdMs
    : null;
  const autoIsOverdue = autoAgeMs !== null && autoAgeMs > rpoLimitMs;
  const autoOverdueMs =
    autoIsOverdue && autoAgeMs !== null ? autoAgeMs - rpoLimitMs : 0;
  const autoScheduleCatchUpDue =
    autoAgeMs === null
      ? input.evidenceComplete &&
        rejectedRecordCount === 0 &&
        !hasOnlyUnverifiedAutoCandidates &&
        !hasUnknownAutoLocalStatus &&
        !hasUnknownLocalStatus
      : autoAgeMs >= rpoLimitMs;

  const isLatestAutoExecutionFailed =
    latestAutoAttempt !== null &&
    isBackupExecutionFailed(latestAutoAttempt.record);
  const isLatestAutoIntegrityFailed =
    latestAutoAttempt !== null && isIntegrityFailed(latestAutoAttempt.record);

  // Legacy startup catch-up matches `database-backup.service.ts:500-503 & 580`.
  const legacyAgeMs = legacyLatestLocalVerified
    ? evaluationNowMs - legacyLatestLocalVerified.createdMs
    : null;
  const legacyCatchUpTriggered =
    legacyAgeMs === null
      ? input.evidenceComplete &&
        rejectedRecordCount === 0 &&
        !hasUnknownLocalStatus
      : legacyAgeMs >= rpoLimitMs;
  const legacyCatchUpMaskedByManual =
    autoScheduleCatchUpDue &&
    legacyLatestLocalVerified !== null &&
    legacyLatestLocalVerified.record.backupType !== 'AUTOMATIC_6HR' &&
    legacyAgeMs !== null &&
    legacyAgeMs < rpoLimitMs;

  let automaticStatus: HealthStatus = 'UNKNOWN';
  if (isLatestAutoIntegrityFailed) {
    automaticStatus = 'CRITICAL';
  } else if (isLatestAutoExecutionFailed) {
    automaticStatus = 'WARNING';
  } else if (
    isLatestAutoAttemptUnverified ||
    hasOnlyUnverifiedAutoCandidates ||
    hasUnknownAutoLocalStatus
  ) {
    automaticStatus = 'UNKNOWN';
  } else if (latestValidAuto) {
    automaticStatus = autoIsOverdue ? 'WARNING' : 'HEALTHY';
  } else if (
    input.evidenceComplete &&
    rejectedRecordCount === 0 &&
    !hasUnknownLocalStatus
  ) {
    automaticStatus = 'CRITICAL';
  }

  // Local recovery point evaluation (manual NEVER masks automatic schedule).
  const localAgeMs = latestValidLocal
    ? evaluationNowMs - latestValidLocal.createdMs
    : null;
  const localWithinRpo = localAgeMs !== null && localAgeMs <= rpoLimitMs;

  // Separate backup execution failure (`localStatus === 'FAILED'`) from integrity failure (`checksumValid/hmacValid === false`).
  const latestExecutionFailure =
    parsedRecords.find((entry) => isBackupExecutionFailed(entry.record)) ??
    null;
  const isLatestAttemptExecutionFailed =
    latestAttemptOverall !== null &&
    isBackupExecutionFailed(latestAttemptOverall.record);

  const latestIntegrityFailure =
    parsedRecords.find((entry) => isIntegrityFailed(entry.record)) ?? null;
  const isLatestAttemptIntegrityFailed =
    latestAttemptOverall !== null &&
    isIntegrityFailed(latestAttemptOverall.record);

  let integrityStatus: IntegrityStatus = 'UNKNOWN';
  if (isLatestAttemptIntegrityFailed || isLatestAutoIntegrityFailed) {
    integrityStatus = 'FAILED';
  } else if (
    isLatestAttemptUnverified ||
    isLatestAutoAttemptUnverified ||
    hasOnlyUnverifiedLocalCandidates ||
    hasOnlyUnverifiedAutoCandidates
  ) {
    integrityStatus = 'UNKNOWN';
  } else if (latestValidLocal && isIntegrityVerified(latestValidLocal.record)) {
    integrityStatus = 'VERIFIED';
  }

  const hmacScopeNote =
    latestValidLocal?.record.hmacScope || DEFAULT_HMAC_SCOPE_NOTE;

  // Independent copy proof:
  // Match against `latestValidLocal` OR preserve proof matching `latestValidAuto`
  // so a newer manual backup never erases a valid automatic independent copy proof.
  const proof = input.independentCopyProof;
  let targetForCopy = latestValidLocal ?? latestAttemptOverall;
  if (proof?.backupId && latestValidAuto) {
    const trimmedProofId = proof.backupId.trim();
    if (trimmedProofId === latestValidAuto.record.backupId.trim()) {
      targetForCopy = latestValidAuto;
    }
  }

  let itLocationSeparate = false;
  let backupIdMatch = false;
  let sourceTimestampMatch = false;
  let destinationIntegrityVerified = false;
  let verificationTimeValid = false;
  let verificationTimeReason =
    'Waktu verifikasi salinan independen tidak tersedia.';
  let independentStatus: IndependentCopyStatus = 'NOT_PROVEN';
  let independentReason =
    'Klasifikasi lokasi fisik oleh IT, ID backup, waktu sumber, dan integritas tujuan belum seluruhnya cocok.';

  if (proof) {
    itLocationSeparate =
      proof.itLocationClassification === 'SEPARATE_PHYSICAL_LOCATION';

    backupIdMatch = Boolean(
      targetForCopy &&
      proof.backupId &&
      proof.backupId.trim() === targetForCopy.record.backupId.trim(),
    );

    if (targetForCopy && proof.sourceCreatedAt != null) {
      const proofSourceParsed = parseStrictUtcTimestamp(
        proof.sourceCreatedAt,
        evaluationNowMs,
        { maxFutureSkewMs },
      );
      sourceTimestampMatch =
        proofSourceParsed.ok &&
        proofSourceParsed.ms === targetForCopy.createdMs;
    }

    if (proof.verifiedAt != null) {
      const verifiedAtParsed = parseStrictUtcTimestamp(
        proof.verifiedAt,
        evaluationNowMs,
        { maxFutureSkewMs },
      );
      if (!verifiedAtParsed.ok) {
        verificationTimeValid = false;
        verificationTimeReason =
          'Waktu verifikasi salinan independen tidak valid atau berada di masa depan.';
      } else if (!targetForCopy) {
        verificationTimeValid = false;
        verificationTimeReason =
          'Waktu verifikasi salinan independen tidak memiliki backup sumber yang valid.';
      } else if (verifiedAtParsed.ms < targetForCopy.createdMs) {
        verificationTimeValid = false;
        verificationTimeReason =
          'Waktu verifikasi salinan independen lebih awal daripada waktu pembuatan backup sumber.';
      } else {
        verificationTimeValid = true;
      }
    }

    destinationIntegrityVerified =
      proof.destinationIntegrityStatus === 'VERIFIED';

    if (proof.destinationIntegrityStatus === 'FAILED') {
      independentStatus = 'FAILED';
      independentReason = 'Pemeriksaan integritas salinan di tujuan gagal.';
    } else if (!verificationTimeValid) {
      independentStatus = 'NOT_PROVEN';
      independentReason = verificationTimeReason;
    } else if (
      itLocationSeparate &&
      backupIdMatch &&
      sourceTimestampMatch &&
      destinationIntegrityVerified
    ) {
      independentStatus = 'PROVEN';
      independentReason =
        'Lokasi fisik terpisah, ID backup, waktu sumber, dan integritas di tujuan cocok.';
    } else if (proof.itLocationClassification === 'SAME_HOST') {
      independentStatus = 'NOT_PROVEN';
      independentReason =
        'Tujuan salinan berada pada host fisik yang sama (bukan salinan independen).';
    }
  }

  // Final status & priority determination aligned with Beeru's agreed backup standard.
  let overallStatus: HealthStatus;
  let priority: PriorityLevel;
  let pic: string | null;
  let reason: string;
  let firstAction: string | null;

  const activeIntegrityFailure =
    (isLatestAttemptIntegrityFailed ? latestAttemptOverall : null) ??
    (isLatestAutoIntegrityFailed ? latestAutoAttempt : null);

  if (activeIntegrityFailure) {
    overallStatus = 'CRITICAL';
    priority = 'P1';
    pic = 'DBA';
    reason = `Integritas backup terbaru gagal (${getIntegrityFailureReason(activeIntegrityFailure.record)}) meski backup lama masih tersedia.`;
    firstAction =
      'Amankan bukti kegagalan, periksa checksum SHA-256/HMAC dan log verifikasi. Jangan melakukan restore otomatis.';
  } else if (independentStatus === 'FAILED') {
    overallStatus = 'CRITICAL';
    priority = 'P1';
    pic = 'DBA';
    reason = 'Pemeriksaan integritas salinan backup di tujuan gagal.';
    firstAction =
      'Karantina arsip tujuan yang gagal dan verifikasi ulang proses penyalinan. Jangan melakukan restore otomatis.';
  } else if (hasOnlyUnverifiedLocalCandidates) {
    overallStatus = 'UNKNOWN';
    priority = 'NONE';
    pic = 'IT Infrastructure / DBA';
    reason =
      'Hanya tersedia kandidat backup dengan integritas checksum/HMAC belum terverifikasi; RPO belum dapat dinyatakan terpenuhi maupun gagal.';
    firstAction = 'Jalankan verifikasi checksum SHA-256 dan HMAC manifest.';
  } else if (!localWithinRpo && hasUnknownLocalStatus) {
    overallStatus = 'UNKNOWN';
    priority = 'NONE';
    pic = 'IT Infrastructure / DBA';
    reason =
      'Terdapat catatan backup berstatus UNKNOWN sehingga ketiadaan titik pemulihan lokal 6 jam tidak dapat disimpulkan.';
    firstAction =
      'Periksa dan lengkapi status aktual manifest backup tanpa melakukan restore otomatis.';
  } else if (
    input.evidenceComplete &&
    rejectedRecordCount === 0 &&
    !localWithinRpo
  ) {
    overallStatus = 'CRITICAL';
    priority = 'P1';
    pic = 'DBA';
    reason =
      latestValidLocal === null
        ? 'Bukti lengkap menunjukkan tidak ada titik pemulihan lokal sah.'
        : 'Bukti lengkap menunjukkan tidak ada titik pemulihan lokal sah dalam 6 jam terakhir.';
    firstAction =
      'Eskalasi ke DBA untuk memeriksa layanan backup & ruang disk tanpa melakukan restore otomatis.';
  } else if (!localWithinRpo && rejectedRecordCount > 0) {
    overallStatus = 'UNKNOWN';
    priority = 'NONE';
    pic = null;
    reason =
      'Metadata backup tidak valid sehingga tidak dapat menyimpulkan ketiadaan titik pemulihan 6 jam.';
    firstAction = 'Periksa validitas format metadata/manifest backup.';
  } else if (!input.evidenceComplete && !latestValidLocal) {
    overallStatus = 'UNKNOWN';
    priority = 'NONE';
    pic = null;
    reason = 'Bukti pemindaian backup belum lengkap dan belum ada titik sah.';
    firstAction = 'Tunggu atau periksa kelengkapan pengumpul bukti backup.';
  } else if (isLatestAttemptExecutionFailed && latestExecutionFailure) {
    overallStatus = 'WARNING';
    priority = 'P2';
    pic = 'IT Infrastructure / Backup';
    reason =
      'Percobaan backup lokal terbaru gagal namun masih tersedia titik pemulihan lokal sah dalam 6 jam.';
    firstAction =
      'Periksa log eksekusi backup, koneksi database, dan ruang disk. Jangan melakukan restore otomatis.';
  } else if (isLatestAutoExecutionFailed) {
    overallStatus = 'WARNING';
    priority = 'P2';
    pic = 'IT Infrastructure / Penjadwal';
    reason =
      'Backup otomatis terbaru gagal; backup manual berikutnya tidak menghilangkan status kegagalan otomatis.';
    firstAction =
      'Periksa log penjadwal backup otomatis tanpa menghapus arsip atau menjalankan restore.';
  } else if (autoIsOverdue) {
    overallStatus = 'WARNING';
    priority = 'P2';
    pic = 'IT Infrastructure / Penjadwal';
    reason =
      'Jadwal backup otomatis melewati batas 6 jam; backup manual terbaru tidak menutupi keterlambatan jadwal otomatis.';
    firstAction =
      'Periksa status dan log penjadwal backup otomatis tanpa menghapus arsip atau menjalankan restore.';
  } else if (latestValidAuto === null && !hasOnlyUnverifiedAutoCandidates) {
    overallStatus =
      input.evidenceComplete && rejectedRecordCount === 0
        ? 'WARNING'
        : 'UNKNOWN';
    priority =
      input.evidenceComplete && rejectedRecordCount === 0 ? 'P2' : 'NONE';
    pic =
      input.evidenceComplete && rejectedRecordCount === 0
        ? 'IT Infrastructure / Penjadwal'
        : null;
    reason = 'Belum ditemukan riwayat backup otomatis yang sah.';
    firstAction =
      input.evidenceComplete && rejectedRecordCount === 0
        ? 'Periksa apakah penjadwal backup otomatis aktif dan mencatat manifest.'
        : 'Periksa kelengkapan dan validitas sumber bukti backup.';
  } else if (integrityStatus === 'UNKNOWN') {
    overallStatus = 'UNKNOWN';
    priority = 'NONE';
    pic = 'IT Infrastructure / DBA';
    reason =
      'Integritas checksum SHA-256 atau HMAC manifest pada kandidat terbaru atau backup otomatis belum terverifikasi.';
    firstAction = 'Jalankan verifikasi integritas checksum dan HMAC manifest.';
  } else if (restoreDrillStatus === 'FAILED') {
    overallStatus = 'WARNING';
    priority = 'P2';
    pic = 'DBA / SRE';
    reason = 'Uji restore (restore drill) terakhir gagal.';
    firstAction =
      'Tinjau bukti kegagalan uji restore di lingkungan terisolasi dan jadwalkan uji ulang.';
  } else if (!input.evidenceComplete || rejectedRecordCount > 0) {
    overallStatus = 'UNKNOWN';
    priority = 'NONE';
    pic = null;
    reason =
      rejectedRecordCount > 0
        ? 'Terdapat metadata backup tidak valid pada bukti yang diterima.'
        : 'Bukti pemindaian backup tidak lengkap.';
    firstAction = 'Periksa kelengkapan dan validitas pengumpul bukti backup.';
  } else if (independentStatus !== 'PROVEN') {
    overallStatus = 'WARNING';
    priority = 'P2';
    pic = 'IT Infrastructure / Backup';
    reason = independentReason;
    firstAction =
      'Lengkapi klasifikasi lokasi fisik oleh IT serta bukti integritas salinan di tujuan.';
  } else {
    overallStatus = 'HEALTHY';
    priority = 'NONE';
    pic = null;
    reason =
      'Backup otomatis ≤ 6 jam, integritas terverifikasi, dan salinan independen terbukti.';
    firstAction = null;
  }

  return {
    evaluationNowUtc,
    overallStatus,
    priority,
    pic,
    reason,
    firstAction,
    noAutoRestore: true,
    automaticSchedule: {
      status: automaticStatus,
      latestAttemptAtUtc: latestAutoAttempt?.createdIsoUtc ?? null,
      latestAttemptResult: latestAutoAttempt
        ? isBackupExecutionFailed(latestAutoAttempt.record) ||
          isIntegrityFailed(latestAutoAttempt.record)
          ? 'FAILED'
          : latestAutoAttempt.record.localStatus
        : null,
      latestAttemptFailed:
        isLatestAutoExecutionFailed || isLatestAutoIntegrityFailed,
      latestValidBackupId: latestValidAuto?.record.backupId ?? null,
      latestValidAtUtc: latestValidAuto?.createdIsoUtc ?? null,
      ageMs: autoAgeMs,
      isOverdue: autoIsOverdue,
      overdueMs: autoOverdueMs,
      legacyCatchUpTriggered,
      legacyCatchUpMaskedByManual,
      autoScheduleCatchUpDue,
    },
    latestValidLocalPoint: {
      backupId: latestValidLocal?.record.backupId ?? null,
      backupType: latestValidLocal?.record.backupType ?? null,
      sourceCreatedAtUtc: latestValidLocal?.createdIsoUtc ?? null,
      ageMs: localAgeMs,
      withinRpoWindow: localWithinRpo,
      masksAutomaticSchedule: false,
    },
    backupFailure: {
      latestAttemptFailed: isLatestAttemptExecutionFailed,
      latestAutoAttemptFailed: isLatestAutoExecutionFailed,
      failureVisible:
        isLatestAttemptExecutionFailed || isLatestAutoExecutionFailed,
      backupId:
        (isLatestAttemptExecutionFailed
          ? latestAttemptOverall
          : isLatestAutoExecutionFailed
            ? latestAutoAttempt
            : latestExecutionFailure
        )?.record.backupId ?? null,
      backupType:
        (isLatestAttemptExecutionFailed
          ? latestAttemptOverall
          : isLatestAutoExecutionFailed
            ? latestAutoAttempt
            : latestExecutionFailure
        )?.record.backupType ?? null,
      failedAtUtc:
        (isLatestAttemptExecutionFailed
          ? latestAttemptOverall
          : isLatestAutoExecutionFailed
            ? latestAutoAttempt
            : latestExecutionFailure
        )?.createdIsoUtc ?? null,
      reason: latestExecutionFailure
        ? 'Pembuatan atau validasi backup lokal gagal.'
        : null,
    },
    integrity: {
      status: integrityStatus,
      latestFailureVisible: latestIntegrityFailure !== null,
      latestFailureBackupId: latestIntegrityFailure?.record.backupId ?? null,
      latestFailureAtUtc: latestIntegrityFailure?.createdIsoUtc ?? null,
      latestFailureReason: latestIntegrityFailure
        ? getIntegrityFailureReason(latestIntegrityFailure.record)
        : null,
      hmacScopeNote,
    },
    independentCopy: {
      status: independentStatus,
      label:
        independentStatus === 'PROVEN'
          ? 'Terbukti'
          : independentStatus === 'FAILED'
            ? 'Gagal'
            : 'Belum terbukti',
      matchedChecks: {
        itLocationSeparate,
        backupIdMatch,
        sourceTimestampMatch,
        destinationIntegrityVerified,
        verificationTimeValid,
      },
      sourceBackupId: targetForCopy?.record.backupId ?? null,
      sourceBackupType: targetForCopy?.record.backupType ?? null,
      sourceAgeMs: targetForCopy
        ? evaluationNowMs - targetForCopy.createdMs
        : null,
      copyTransferStatus: targetForCopy?.record.copyTransferStatus ?? null,
      reason: independentReason,
    },
    rtoGovernance,
    selectionWindowNote,
    rejectedRecordCount,
  };
}

export interface TrafficLatencyInput {
  businessRequestCount: number | null | undefined;
  probeRequestCount?: number | null;
  p95Ms?: number | null;
  maintenanceActive?: boolean;
}

export interface TrafficLatencyResult {
  trafficState: TrafficState;
  businessRequestCount: number | null;
  probeRequestCount: number | null;
  p95Ms: number | null;
  label: string;
  maintenanceActive: boolean;
}

/**
 * Evaluates business API latency while separating probe traffic and never fabricating
 * P95 values when there is no business traffic. Preserves real numeric `0` as distinct from `null`.
 */
export function evaluateTrafficLatency(
  input: TrafficLatencyInput,
): TrafficLatencyResult {
  const maintenanceActive = input.maintenanceActive === true;
  const probeCount =
    typeof input.probeRequestCount === 'number' &&
    Number.isFinite(input.probeRequestCount) &&
    input.probeRequestCount >= 0
      ? input.probeRequestCount
      : null;

  if (
    typeof input.businessRequestCount !== 'number' ||
    !Number.isFinite(input.businessRequestCount) ||
    input.businessRequestCount < 0
  ) {
    return {
      trafficState: 'UNKNOWN',
      businessRequestCount: null,
      probeRequestCount: probeCount,
      p95Ms: null,
      label: 'Belum diketahui',
      maintenanceActive,
    };
  }

  if (input.businessRequestCount === 0) {
    return {
      trafficState: 'NO_TRAFFIC',
      businessRequestCount: 0,
      probeRequestCount: probeCount,
      p95Ms: null,
      label: 'Tidak ada trafik',
      maintenanceActive,
    };
  }

  const validP95 =
    typeof input.p95Ms === 'number' &&
    Number.isFinite(input.p95Ms) &&
    input.p95Ms >= 0
      ? input.p95Ms
      : null;

  return {
    trafficState: 'ACTIVE',
    businessRequestCount: input.businessRequestCount,
    probeRequestCount: probeCount,
    p95Ms: validP95,
    label: validP95 !== null ? `${validP95} ms` : 'Belum diketahui',
    maintenanceActive,
  };
}

export interface DetectionTimingResult {
  detectionDelaySec: number | null;
  officerResponseSec: number | null;
}

/**
 * Computes detection delay (from incident start) separately from officer response time
 * (from detection). Never fabricates durations when start or acknowledgment times are unknown.
 */
export function evaluateDetectionTiming(
  input: {
    incidentStartedAt?: TimestampInput;
    detectedAt?: TimestampInput;
    acknowledgedAt?: TimestampInput;
  },
  evaluationNowMs: number,
): DetectionTimingResult {
  const detected = parseStrictUtcTimestamp(input.detectedAt, evaluationNowMs);
  if (!detected.ok) {
    return { detectionDelaySec: null, officerResponseSec: null };
  }

  let detectionDelaySec: number | null = null;
  if (input.incidentStartedAt != null) {
    const started = parseStrictUtcTimestamp(
      input.incidentStartedAt,
      evaluationNowMs,
    );
    if (started.ok && detected.ms >= started.ms) {
      detectionDelaySec = (detected.ms - started.ms) / 1000;
    }
  }

  let officerResponseSec: number | null = null;
  if (input.acknowledgedAt != null) {
    const ack = parseStrictUtcTimestamp(input.acknowledgedAt, evaluationNowMs);
    if (ack.ok && ack.ms >= detected.ms) {
      officerResponseSec = (ack.ms - detected.ms) / 1000;
    }
  }

  return { detectionDelaySec, officerResponseSec };
}

export interface OpenEventSummaryInput {
  priority: PriorityLevel;
  reason: string;
  pic?: string | null;
  firstAction?: string | null;
}

export interface OverallSystemHealthInput {
  servicesStatus: HealthStatus;
  backup: BackupMonitoringResult;
  sources: SourceFreshnessResult[];
  criticalSourceIds?: string[];
  openEvents?: OpenEventSummaryInput[];
  maintenanceActive?: boolean;
}

export interface OverallSystemHealthResult {
  evaluationNowUtc: string;
  overallStatus: OverallSystemStatus;
  priority: PriorityLevel;
  reason: string;
  pic: string | null;
  firstAction: string | null;
  maintenanceActive: boolean;
  missingCriticalSourceIds: string[];
  dimensions: {
    services: HealthStatus;
    dataProtection: HealthStatus;
    sourceQuality: 'HEALTHY' | 'PARTIAL' | 'STALE' | 'UNKNOWN';
  };
}

/**
 * Computes honest overall system status matching agreed definitions:
 * HEALTHY / ACTION_REQUIRED (P2/WARNING) / CRITICAL (P1) / STALE / UNKNOWN.
 * - Preserves proven P1 incidents even when monitoring sources stop sending data.
 * - Treats registered critical sources absent from `sources` as UNKNOWN.
 * - Never returns HEALTHY when `evaluationNowMs` is invalid.
 */
export function evaluateOverallSystemHealth(
  input: OverallSystemHealthInput,
  evaluationNowMs: number,
): OverallSystemHealthResult {
  const validNow = isValidEvaluationNow(evaluationNowMs);
  const evaluationNowUtc = validNow ? safeIsoUtc(evaluationNowMs) : '';
  const maintenanceActive = input.maintenanceActive === true;
  const openEvents = input.openEvents ?? [];
  const criticalIds = input.criticalSourceIds ?? [];
  const criticalSet = new Set(criticalIds);

  const presentSourceIds = new Set(input.sources.map((s) => s.sourceId));
  const missingCriticalSourceIds = criticalIds.filter(
    (id) => !presentSourceIds.has(id),
  );

  const hasStaleSource = input.sources.some((s) => s.status === 'STALE');
  const hasUnknownSource =
    input.sources.some((s) => s.status === 'UNKNOWN') ||
    missingCriticalSourceIds.length > 0;
  const hasCriticalStale = input.sources.some(
    (s) =>
      (criticalSet.size === 0 || criticalSet.has(s.sourceId)) &&
      s.status === 'STALE',
  );
  const hasCriticalUnknown =
    missingCriticalSourceIds.length > 0 ||
    input.sources.some(
      (s) =>
        (criticalSet.size === 0 || criticalSet.has(s.sourceId)) &&
        s.status === 'UNKNOWN',
    );

  let sourceQuality: OverallSystemHealthResult['dimensions']['sourceQuality'] =
    'HEALTHY';
  if (
    input.sources.length === 0 ||
    input.sources.every((s) => s.status === 'UNKNOWN')
  ) {
    sourceQuality = 'UNKNOWN';
  } else if (hasStaleSource && !hasUnknownSource) {
    sourceQuality = 'STALE';
  } else if (hasStaleSource || hasUnknownSource) {
    sourceQuality = 'PARTIAL';
  }

  const p1Event = openEvents.find((e) => e.priority === 'P1');
  const p2Event = openEvents.find((e) => e.priority === 'P2');

  let overallStatus: OverallSystemStatus;
  let priority: PriorityLevel;
  let reason: string;
  let pic: string | null;
  let firstAction: string | null;

  // Proven P1 incidents remain CRITICAL even if monitoring sources stop reporting.
  if (input.servicesStatus === 'CRITICAL') {
    overallStatus = 'CRITICAL';
    priority = 'P1';
    reason = 'Salah satu layanan utama GMS sedang bermasalah kritis.';
    pic = 'SRE / IT Infrastructure';
    firstAction = 'Periksa status layanan utama dan log aplikasi.';
  } else if (input.backup.overallStatus === 'CRITICAL') {
    overallStatus = 'CRITICAL';
    priority = 'P1';
    reason = input.backup.reason;
    pic = input.backup.pic;
    firstAction = input.backup.firstAction;
  } else if (p1Event) {
    overallStatus = 'CRITICAL';
    priority = 'P1';
    reason = p1Event.reason;
    pic = p1Event.pic ?? 'SRE / DBA';
    firstAction = p1Event.firstAction ?? 'Tindak lanjuti kejadian P1 segera.';
  } else if (!validNow) {
    overallStatus = 'UNKNOWN';
    priority = 'NONE';
    reason = 'Waktu evaluasi sistem tidak valid.';
    pic = 'IT Infrastructure';
    firstAction = 'Periksa sinkronisasi waktu server dan parameter evaluasi.';
  } else if (input.backup.overallStatus === 'WARNING') {
    overallStatus = 'ACTION_REQUIRED';
    priority = 'P2';
    reason = input.backup.reason;
    pic = input.backup.pic;
    firstAction = input.backup.firstAction;
  } else if (p2Event) {
    overallStatus = 'ACTION_REQUIRED';
    priority = 'P2';
    reason = p2Event.reason;
    pic = p2Event.pic ?? 'IT Infrastructure';
    firstAction = p2Event.firstAction ?? 'Tindak lanjuti kejadian P2.';
  } else if (input.servicesStatus === 'WARNING') {
    overallStatus = 'ACTION_REQUIRED';
    priority = 'P2';
    reason = 'Salah satu layanan memerlukan perhatian.';
    pic = 'IT Infrastructure / Dev';
    firstAction = 'Periksa detail peringatan pada tab Layanan.';
  } else if (
    input.servicesStatus === 'STALE' ||
    input.backup.overallStatus === 'STALE' ||
    (hasCriticalStale && !hasCriticalUnknown)
  ) {
    overallStatus = 'STALE';
    priority = 'NONE';
    reason = 'Data indikator kritis telah melewati masa berlaku (kedaluwarsa).';
    pic = 'IT Infrastructure';
    firstAction = 'Periksa jadwal dan eksekusi terakhir pengumpul data.';
  } else if (
    input.servicesStatus === 'UNKNOWN' ||
    input.backup.overallStatus === 'UNKNOWN' ||
    hasCriticalUnknown ||
    sourceQuality === 'UNKNOWN'
  ) {
    overallStatus = 'UNKNOWN';
    priority = 'NONE';
    reason =
      missingCriticalSourceIds.length > 0
        ? `Sumber kritis terdaftar belum mengirimkan data: ${missingCriticalSourceIds.join(', ')}.`
        : 'Sumber bukti kritis belum tersedia atau tidak valid.';
    pic = 'IT Infrastructure';
    firstAction = 'Periksa ketersediaan dan validitas sumber pengumpul data.';
  } else {
    overallStatus = 'HEALTHY';
    priority = 'NONE';
    reason = 'Layanan, backup otomatis, integritas, dan sumber kritis sehat.';
    pic = null;
    firstAction = null;
  }

  return {
    evaluationNowUtc,
    overallStatus,
    priority,
    reason,
    pic,
    firstAction,
    maintenanceActive,
    missingCriticalSourceIds,
    dimensions: {
      services: input.servicesStatus,
      dataProtection: input.backup.overallStatus,
      sourceQuality,
    },
  };
}
