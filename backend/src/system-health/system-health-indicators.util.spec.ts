import {
  BACKUP_COPY_SELECTION_WINDOW_HOURS,
  MAX_JS_DATE_MS,
  RPO_POLICY_HOURS,
  RPO_POLICY_MS,
  RTO_PROPOSED_TARGET_MINUTES,
  RTO_SCRIPT_DEFAULT_TIMEOUT_SECONDS,
  evaluateBackupMonitoring,
  evaluateDetectionTiming,
  evaluateOverallSystemHealth,
  evaluateSourceFreshness,
  evaluateTrafficLatency,
  parseStrictUtcTimestamp,
  selectLatestOrderedSample,
  type BackupMonitoringInput,
  type BackupRecordInput,
  type IndependentCopyProofInput,
} from './system-health-indicators.util';

describe('system-health-indicators.util (PR-1 hardened after independent review)', () => {
  // Synthetic anchor: 2026-12-29 19:20:00.000 WIB (12:20:00.000 UTC)
  const EVAL_NOW_UTC = '2026-12-29T12:20:00.000Z';
  const EVAL_NOW_MS = Date.parse(EVAL_NOW_UTC);

  function makeAutoBackup(
    overrides: Partial<BackupRecordInput> = {},
  ): BackupRecordInput {
    return {
      backupId: 'BKP-SYNTH-AUTO-OK',
      backupType: 'AUTOMATIC_6HR',
      createdAt: '2026-12-29T11:00:00.000Z',
      localStatus: 'VERIFIED',
      checksumValid: true,
      hmacValid: true,
      ...overrides,
    };
  }

  function makeProvenProof(
    backup: BackupRecordInput,
    overrides: Partial<IndependentCopyProofInput> = {},
  ): IndependentCopyProofInput {
    const createdMs = Date.parse(String(backup.createdAt));
    const derivedVerifiedAt = Number.isFinite(createdMs)
      ? new Date(Math.min(createdMs + 60_000, EVAL_NOW_MS)).toISOString()
      : undefined;
    return {
      backupId: backup.backupId,
      sourceCreatedAt: backup.createdAt,
      itLocationClassification: 'SEPARATE_PHYSICAL_LOCATION',
      destinationIntegrityStatus: 'VERIFIED',
      verifiedAt: derivedVerifiedAt,
      ...overrides,
    };
  }

  describe('parseStrictUtcTimestamp (incl. findings #16 & #17)', () => {
    it('parses valid ISO-8601 UTC, fractional seconds, timezone offsets, Date, and numeric epoch', () => {
      const utc = parseStrictUtcTimestamp(
        '2026-12-29T12:03:00.5Z',
        EVAL_NOW_MS,
      );
      const wib = parseStrictUtcTimestamp(
        '2026-12-29T19:03:00.500+07:00',
        EVAL_NOW_MS,
      );
      const negOffset = parseStrictUtcTimestamp(
        '2026-12-29T07:03:00.500-05:00',
        EVAL_NOW_MS,
      );
      const dateObj = parseStrictUtcTimestamp(
        new Date('2026-12-29T12:03:00.500Z'),
        EVAL_NOW_MS,
      );
      const numEpoch = parseStrictUtcTimestamp(
        Date.parse('2026-12-29T12:03:00.500Z'),
        EVAL_NOW_MS,
      );

      expect(
        utc.ok && wib.ok && negOffset.ok && dateObj.ok && numEpoch.ok,
      ).toBe(true);
      if (utc.ok && wib.ok && negOffset.ok && dateObj.ok && numEpoch.ok) {
        expect(utc.ms).toBe(wib.ms);
        expect(utc.ms).toBe(negOffset.ms);
        expect(utc.ms).toBe(dateObj.ms);
        expect(utc.ms).toBe(numEpoch.ms);
        expect(utc.isoUtc).toBe('2026-12-29T12:03:00.500Z');
      }
    });

    it('rejects out-of-range JS Date values without throwing RangeError (#16)', () => {
      expect(() =>
        parseStrictUtcTimestamp(MAX_JS_DATE_MS + 1, EVAL_NOW_MS),
      ).not.toThrow();
      expect(
        parseStrictUtcTimestamp(MAX_JS_DATE_MS + 1, EVAL_NOW_MS),
      ).toMatchObject({ ok: false, reason: 'INVALID_FORMAT' });
      expect(parseStrictUtcTimestamp(1e20, EVAL_NOW_MS)).toMatchObject({
        ok: false,
        reason: 'INVALID_FORMAT',
      });
      // Year 9999 with negative timezone offset pushes UTC past Date range when extreme
      expect(
        parseStrictUtcTimestamp('9999-12-31T23:59:59Z', EVAL_NOW_MS, {
          allowFuture: true,
        }),
      ).toMatchObject({ ok: true });
      expect(
        parseStrictUtcTimestamp('0000-01-01T00:00:00+07:00', EVAL_NOW_MS),
      ).toMatchObject({ ok: false, reason: 'INVALID_FORMAT' });
    });

    it('rejects invalid evaluationNowMs (#17), missing, malformed, rollover, and unsupported values', () => {
      expect(parseStrictUtcTimestamp(EVAL_NOW_UTC, Number.NaN)).toMatchObject({
        ok: false,
        reason: 'INVALID_FORMAT',
      });
      expect(
        parseStrictUtcTimestamp(EVAL_NOW_UTC, MAX_JS_DATE_MS + 10),
      ).toMatchObject({ ok: false, reason: 'INVALID_FORMAT' });
      expect(parseStrictUtcTimestamp(null, EVAL_NOW_MS)).toMatchObject({
        ok: false,
        reason: 'MISSING',
      });
      expect(parseStrictUtcTimestamp('   ', EVAL_NOW_MS)).toMatchObject({
        ok: false,
        reason: 'MISSING',
      });
      expect(parseStrictUtcTimestamp(-1, EVAL_NOW_MS)).toMatchObject({
        ok: false,
        reason: 'INVALID_FORMAT',
      });
      expect(
        parseStrictUtcTimestamp(new Date('invalid'), EVAL_NOW_MS),
      ).toMatchObject({ ok: false, reason: 'INVALID_FORMAT' });
      expect(
        parseStrictUtcTimestamp('2026-12-29T12:00:00', EVAL_NOW_MS),
      ).toMatchObject({ ok: false, reason: 'INVALID_FORMAT' });
      expect(
        parseStrictUtcTimestamp('2026-13-01T00:00:00Z', EVAL_NOW_MS),
      ).toMatchObject({ ok: false, reason: 'INVALID_FORMAT' });
      expect(
        parseStrictUtcTimestamp('2026-02-30T00:00:00Z', EVAL_NOW_MS),
      ).toMatchObject({ ok: false, reason: 'INVALID_FORMAT' });
      expect(
        parseStrictUtcTimestamp({} as unknown as string, EVAL_NOW_MS),
      ).toMatchObject({ ok: false, reason: 'INVALID_FORMAT' });
    });

    it('rejects future timestamps unless allowed or within skew tolerance', () => {
      expect(
        parseStrictUtcTimestamp('2026-12-29T12:20:01.000Z', EVAL_NOW_MS),
      ).toMatchObject({ ok: false, reason: 'FUTURE_TIMESTAMP' });
      expect(
        parseStrictUtcTimestamp('2026-12-29T12:20:01.000Z', EVAL_NOW_MS, {
          maxFutureSkewMs: 2_000,
        }),
      ).toMatchObject({ ok: true });
      expect(
        parseStrictUtcTimestamp('2026-12-29T12:25:00.000Z', EVAL_NOW_MS, {
          allowFuture: true,
        }),
      ).toMatchObject({ ok: true });
    });
  });

  describe('evaluateSourceFreshness & selectLatestOrderedSample (findings #12–#15, #17)', () => {
    it('returns UNKNOWN when no valid freshness bound is provided (#12)', () => {
      const res = evaluateSourceFreshness(
        {
          sourceId: 'host-collector',
          measuredAt: '2026-12-29T12:19:00.000Z',
        },
        EVAL_NOW_MS,
      );
      expect(res.status).toBe('UNKNOWN');
      expect(res.accepted).toBe(false);
      expect(res.failureReason).toBe('MISSING_FRESHNESS_BOUND');

      const negMaxAge = evaluateSourceFreshness(
        {
          sourceId: 'host-collector',
          measuredAt: '2026-12-29T12:19:00.000Z',
          maxAgeMs: -500,
        },
        EVAL_NOW_MS,
      );
      expect(negMaxAge.status).toBe('UNKNOWN');
      expect(negMaxAge.failureReason).toBe('MISSING_FRESHNESS_BOUND');
    });

    it('uses the STRICTEST expiry bound when both validUntil and maxAgeMs are provided (#13)', () => {
      // measuredAt 12:10, validUntil 12:30 (not expired), maxAgeMs 5m -> expires 12:15 < 12:20 => STALE!
      const stricterMaxAge = evaluateSourceFreshness(
        {
          sourceId: 'host-collector',
          measuredAt: '2026-12-29T12:10:00.000Z',
          validUntil: '2026-12-29T12:30:00.000Z',
          maxAgeMs: 5 * 60 * 1000,
        },
        EVAL_NOW_MS,
      );
      expect(stricterMaxAge.status).toBe('STALE');
      expect(stricterMaxAge.validUntilUtc).toBe('2026-12-29T12:15:00.000Z');

      // measuredAt 12:18, validUntil 12:19 (expired), maxAgeMs 10m -> expires 12:19 < 12:20 => STALE!
      const stricterValidUntil = evaluateSourceFreshness(
        {
          sourceId: 'host-collector',
          measuredAt: '2026-12-29T12:18:00.000Z',
          validUntil: '2026-12-29T12:19:00.000Z',
          maxAgeMs: 10 * 60 * 1000,
        },
        EVAL_NOW_MS,
      );
      expect(stricterValidUntil.status).toBe('STALE');
      expect(stricterValidUntil.validUntilUtc).toBe('2026-12-29T12:19:00.000Z');
    });

    it('rejects samples where receivedAt is earlier than measuredAt beyond tolerance (#14)', () => {
      const earlyReceive = evaluateSourceFreshness(
        {
          sourceId: 'host-collector',
          measuredAt: '2026-12-29T12:19:30.000Z',
          receivedAt: '2026-12-29T12:19:20.000Z',
          maxAgeMs: 60_000,
        },
        EVAL_NOW_MS,
      );
      expect(earlyReceive.status).toBe('UNKNOWN');
      expect(earlyReceive.accepted).toBe(false);
      expect(earlyReceive.failureReason).toBe('RECEIVED_BEFORE_MEASURED');

      const withinSkew = evaluateSourceFreshness(
        {
          sourceId: 'host-collector',
          measuredAt: '2026-12-29T12:19:30.000Z',
          receivedAt: '2026-12-29T12:19:29.000Z',
          maxAgeMs: 60_000,
          maxReceiveSkewMs: 2_000,
        },
        EVAL_NOW_MS,
      );
      expect(withinSkew.status).toBe('HEALTHY');
      expect(withinSkew.accepted).toBe(true);
    });

    it('rejects invalid evaluationNowMs, invalid receivedAt, and invalid validUntil cleanly', () => {
      expect(
        evaluateSourceFreshness(
          { sourceId: 's', measuredAt: EVAL_NOW_UTC, maxAgeMs: 1000 },
          Number.NaN,
        ),
      ).toMatchObject({ status: 'UNKNOWN', accepted: false });
      expect(
        evaluateSourceFreshness(
          {
            sourceId: 's',
            measuredAt: EVAL_NOW_UTC,
            receivedAt: 'bad',
            maxAgeMs: 1000,
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ status: 'UNKNOWN', failureReason: 'INVALID_FORMAT' });
      expect(
        evaluateSourceFreshness(
          {
            sourceId: 's',
            measuredAt: EVAL_NOW_UTC,
            validUntil: '2026-02-30T00:00:00Z',
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ status: 'UNKNOWN', failureReason: 'INVALID_FORMAT' });
    });

    it('rejects same-timestamp conflicting payloads without sequence proof (#15) and allows higher sequence', () => {
      const ambiguous = selectLatestOrderedSample(
        'host-collector',
        [
          {
            measuredAt: '2026-12-29T12:19:00.000Z',
            payload: { cpu: 20, mem: 60 },
          },
          {
            measuredAt: '2026-12-29T12:19:00.000Z',
            payload: { mem: 90, cpu: 99 },
          },
          {
            measuredAt: '2026-12-29T12:19:00.000Z',
            payload: { mem: 60, cpu: 20 }, // Idempotent duplicate (same canonical content)
          },
        ],
        EVAL_NOW_MS,
        { maxAgeMs: 5 * 60 * 1000 },
      );
      expect(ambiguous.latest?.payload).toEqual({ cpu: 20, mem: 60 });
      expect(ambiguous.rejectedCount).toBe(1);
      expect(ambiguous.rejectedReasons).toEqual(['AMBIGUOUS_ORDER']);

      const orderedBySeq = selectLatestOrderedSample(
        'host-collector',
        [
          {
            measuredAt: '2026-12-29T12:19:00.000Z',
            sequence: 1,
            payload: { items: [1, 2] },
          },
          {
            measuredAt: '2026-12-29T12:19:00.000Z',
            sequence: 2,
            payload: { items: [3, 4] },
          },
        ],
        EVAL_NOW_MS,
        { maxAgeMs: 5 * 60 * 1000 },
      );
      expect(orderedBySeq.latest?.payload).toEqual({ items: [3, 4] });
      expect(orderedBySeq.rejectedCount).toBe(0);
    });

    it('rejects out-of-order, invalid clock, empty, and all-invalid sample lists', () => {
      const ordered = selectLatestOrderedSample(
        'host-collector',
        [
          { measuredAt: '2026-12-29T12:18:00.000Z', payload: { cpu: 24 } },
          { measuredAt: '2026-12-29T12:15:00.000Z', payload: { cpu: 99 } },
          { measuredAt: 'invalid', payload: { cpu: 50 } },
          { measuredAt: '2026-12-29T12:25:00.000Z', payload: { cpu: 10 } },
        ],
        EVAL_NOW_MS,
        { maxAgeMs: 5 * 60 * 1000 },
      );
      expect(ordered.latest?.payload).toEqual({ cpu: 24 });
      expect(ordered.rejectedReasons).toEqual([
        'OUT_OF_ORDER',
        'INVALID_FORMAT',
        'FUTURE_TIMESTAMP',
      ]);

      expect(
        selectLatestOrderedSample('s', [], EVAL_NOW_MS).freshness.status,
      ).toBe('UNKNOWN');
      expect(
        selectLatestOrderedSample('s', [], Number.NaN).freshness.failureReason,
      ).toBe('INVALID_FORMAT');
      expect(
        selectLatestOrderedSample(
          's',
          [{ measuredAt: '2026-12-29T12:30:00.000Z', payload: {} }],
          EVAL_NOW_MS,
          { maxAgeMs: 60_000 },
        ).freshness.failureReason,
      ).toBe('FUTURE_TIMESTAMP');
    });
  });

  describe('evaluateBackupMonitoring (findings #1–#10 & #17)', () => {
    it('#1 & #2: local valid backup without proven independent copy or SAME_HOST produces WARNING/P2', () => {
      const auto = makeAutoBackup();

      const unproven = evaluateBackupMonitoring(
        { evidenceComplete: true, backups: [auto] },
        EVAL_NOW_MS,
      );
      expect(unproven.overallStatus).toBe('WARNING');
      expect(unproven.priority).toBe('P2');
      expect(unproven.independentCopy.status).toBe('NOT_PROVEN');
      expect(unproven.independentCopy.label).toBe('Belum terbukti');

      const sameHost = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [auto],
          independentCopyProof: makeProvenProof(auto, {
            itLocationClassification: 'SAME_HOST',
          }),
        },
        EVAL_NOW_MS,
      );
      expect(sameHost.overallStatus).toBe('WARNING');
      expect(sameHost.priority).toBe('P2');
      expect(sameHost.independentCopy.status).toBe('NOT_PROVEN');
      expect(sameHost.independentCopy.reason).toContain('host fisik yang sama');
    });

    it('#3: separates unverified backup candidates from verified recovery points (never HEALTHY or fake CRITICAL)', () => {
      // Case A: Only unverified candidate exists -> UNKNOWN, NOT RPO satisfied and NOT missing-backup CRITICAL
      const unverifiedAuto = makeAutoBackup({
        backupId: 'BKP-AUTO-UNVERIFIED',
        checksumValid: undefined,
        hmacValid: undefined,
      });
      const onlyCandidate = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [unverifiedAuto],
          independentCopyProof: makeProvenProof(unverifiedAuto),
        },
        EVAL_NOW_MS,
      );
      expect(onlyCandidate.latestValidLocalPoint.backupId).toBeNull();
      expect(onlyCandidate.latestValidLocalPoint.withinRpoWindow).toBe(false);
      expect(onlyCandidate.automaticSchedule.latestValidBackupId).toBeNull();
      expect(onlyCandidate.automaticSchedule.status).toBe('UNKNOWN');
      expect(onlyCandidate.integrity.status).toBe('UNKNOWN');
      expect(onlyCandidate.overallStatus).toBe('UNKNOWN');
      expect(onlyCandidate.priority).toBe('NONE');

      // Case B: Older verified backup + newer unverified candidate -> preserve older verified point, overall UNKNOWN
      const olderVerified = makeAutoBackup({
        backupId: 'BKP-AUTO-OLD-VERIFIED',
        createdAt: '2026-12-29T10:00:00.000Z',
      });
      const newerUnverified = makeAutoBackup({
        backupId: 'BKP-AUTO-NEW-UNVERIFIED',
        createdAt: '2026-12-29T12:00:00.000Z',
        checksumValid: true,
        hmacValid: undefined,
      });
      const fallbackPreserved = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [olderVerified, newerUnverified],
          independentCopyProof: makeProvenProof(olderVerified),
        },
        EVAL_NOW_MS,
      );
      expect(fallbackPreserved.latestValidLocalPoint.backupId).toBe(
        'BKP-AUTO-OLD-VERIFIED',
      );
      expect(fallbackPreserved.automaticSchedule.latestValidBackupId).toBe(
        'BKP-AUTO-OLD-VERIFIED',
      );
      expect(fallbackPreserved.automaticSchedule.status).toBe('UNKNOWN');
      expect(fallbackPreserved.integrity.status).toBe('UNKNOWN');
      expect(fallbackPreserved.overallStatus).toBe('UNKNOWN');

      // Case C: Verified manual backup MUST NOT make auto or overall HEALTHY when auto integrity is unverified
      const unverifiedAutoOnly = makeAutoBackup({
        backupId: 'BKP-AUTO-UNVERIFIED-2',
        createdAt: '2026-12-29T11:30:00.000Z',
        checksumValid: undefined,
        hmacValid: undefined,
      });
      const verifiedManual = makeAutoBackup({
        backupId: 'BKP-MAN-VERIFIED',
        backupType: 'MANUAL_EXPLICIT',
        createdAt: '2026-12-29T12:05:00.000Z',
      });
      const manualCannotMask = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [unverifiedAutoOnly, verifiedManual],
          independentCopyProof: makeProvenProof(verifiedManual),
        },
        EVAL_NOW_MS,
      );
      expect(manualCannotMask.latestValidLocalPoint.backupId).toBe(
        'BKP-MAN-VERIFIED',
      );
      expect(manualCannotMask.automaticSchedule.latestValidBackupId).toBeNull();
      expect(manualCannotMask.automaticSchedule.status).toBe('UNKNOWN');
      expect(manualCannotMask.integrity.status).toBe('UNKNOWN');
      expect(manualCannotMask.overallStatus).toBe('UNKNOWN');
      expect(manualCannotMask.overallStatus).not.toBe('HEALTHY');
    });

    it('#4: execution failure with valid local recovery point <= 6h produces WARNING/P2 (not CRITICAL)', () => {
      const oldValid = makeAutoBackup({
        createdAt: '2026-12-29T10:00:00.000Z',
      });
      const execFail = makeAutoBackup({
        backupId: 'BKP-EXEC-FAIL',
        createdAt: '2026-12-29T12:10:00.000Z',
        localStatus: 'FAILED',
      });
      const res = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [oldValid, execFail],
          independentCopyProof: makeProvenProof(oldValid),
        },
        EVAL_NOW_MS,
      );
      expect(res.overallStatus).toBe('WARNING');
      expect(res.priority).toBe('P2');
      expect(res.backupFailure.latestAttemptFailed).toBe(true);
      expect(res.backupFailure.backupId).toBe('BKP-EXEC-FAIL');
      expect(res.integrity.status).toBe('VERIFIED');
      expect(res.integrity.latestFailureVisible).toBe(false);
    });

    it('#5: automatic failure followed by manual success keeps automatic failure visible as WARNING/P2', () => {
      const oldValidAuto = makeAutoBackup({
        backupId: 'BKP-AUTO-OLD-OK',
        createdAt: '2026-12-29T10:00:00.000Z',
      });
      const failedAuto = makeAutoBackup({
        backupId: 'BKP-AUTO-FAIL',
        createdAt: '2026-12-29T11:30:00.000Z',
        localStatus: 'FAILED',
      });
      const manualOk = makeAutoBackup({
        backupId: 'BKP-MAN-OK',
        backupType: 'MANUAL_EXPLICIT',
        createdAt: '2026-12-29T12:05:00.000Z',
        localStatus: 'VERIFIED',
      });
      const res = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [oldValidAuto, failedAuto, manualOk],
          independentCopyProof: makeProvenProof(manualOk),
        },
        EVAL_NOW_MS,
      );
      expect(res.overallStatus).toBe('WARNING');
      expect(res.priority).toBe('P2');
      expect(res.automaticSchedule.latestAttemptFailed).toBe(true);
      expect(res.backupFailure.latestAutoAttemptFailed).toBe(true);
      expect(res.backupFailure.failureVisible).toBe(true);
      expect(res.backupFailure.backupId).toBe('BKP-AUTO-FAIL');
      expect(res.latestValidLocalPoint.backupId).toBe('BKP-MAN-OK');
    });

    it('#6: invalid backup metadata produces UNKNOWN (never CRITICAL missing backup)', () => {
      const onlyInvalid = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [
            makeAutoBackup({ createdAt: 'not-a-valid-date' }),
            makeAutoBackup({ backupId: '   ' }),
          ],
        },
        EVAL_NOW_MS,
      );
      expect(onlyInvalid.overallStatus).toBe('UNKNOWN');
      expect(onlyInvalid.rejectedRecordCount).toBe(2);

      const staleValidPlusInvalid = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [
            makeAutoBackup({ createdAt: '2026-12-29T05:00:00.000Z' }),
            makeAutoBackup({ createdAt: 'invalid-ts' }),
          ],
        },
        EVAL_NOW_MS,
      );
      expect(staleValidPlusInvalid.overallStatus).toBe('UNKNOWN');
      expect(staleValidPlusInvalid.rejectedRecordCount).toBe(1);
    });

    it('#7: rejects missing, earlier-than-source, and future verifiedAt on independent copy proof', () => {
      const auto = makeAutoBackup({
        createdAt: '2026-12-29T11:00:00.000Z',
      });

      const futureVerifiedAt = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [auto],
          independentCopyProof: makeProvenProof(auto, {
            verifiedAt: '2026-12-29T13:00:00.000Z',
          }),
        },
        EVAL_NOW_MS,
      );
      expect(futureVerifiedAt.independentCopy.status).toBe('NOT_PROVEN');
      expect(
        futureVerifiedAt.independentCopy.matchedChecks.verificationTimeValid,
      ).toBe(false);
      expect(futureVerifiedAt.overallStatus).toBe('WARNING');
      expect(futureVerifiedAt.priority).toBe('P2');

      const missingVerifiedAt = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [auto],
          independentCopyProof: makeProvenProof(auto, {
            verifiedAt: undefined,
          }),
        },
        EVAL_NOW_MS,
      );
      expect(missingVerifiedAt.independentCopy.status).toBe('NOT_PROVEN');
      expect(
        missingVerifiedAt.independentCopy.matchedChecks.verificationTimeValid,
      ).toBe(false);
      expect(missingVerifiedAt.independentCopy.reason).toContain(
        'tidak tersedia',
      );
      expect(missingVerifiedAt.overallStatus).toBe('WARNING');

      const earlierThanSource = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [auto],
          independentCopyProof: makeProvenProof(auto, {
            verifiedAt: '2026-12-29T10:59:59.000Z',
          }),
        },
        EVAL_NOW_MS,
      );
      expect(earlierThanSource.independentCopy.status).toBe('NOT_PROVEN');
      expect(
        earlierThanSource.independentCopy.matchedChecks.verificationTimeValid,
      ).toBe(false);
      expect(earlierThanSource.independentCopy.reason).toContain('lebih awal');
      expect(earlierThanSource.overallStatus).toBe('WARNING');

      const equalToSource = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [auto],
          independentCopyProof: makeProvenProof(auto, {
            verifiedAt: '2026-12-29T11:00:00.000Z',
          }),
        },
        EVAL_NOW_MS,
      );
      expect(equalToSource.independentCopy.status).toBe('PROVEN');
      expect(
        equalToSource.independentCopy.matchedChecks.verificationTimeValid,
      ).toBe(true);
      expect(equalToSource.overallStatus).toBe('HEALTHY');
    });

    it('#8: newer manual backup does NOT erase valid independent copy proof of earlier automatic backup', () => {
      const auto = makeAutoBackup({
        backupId: 'BKP-AUTO-PROVEN',
        createdAt: '2026-12-29T11:00:00.000Z',
      });
      const manual = makeAutoBackup({
        backupId: 'BKP-MAN-NEWER',
        backupType: 'MANUAL_EXPLICIT',
        createdAt: '2026-12-29T12:00:00.000Z',
      });
      const res = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [auto, manual],
          independentCopyProof: makeProvenProof(auto, {
            copyTransferStatus: undefined,
          } as Partial<IndependentCopyProofInput>),
        },
        EVAL_NOW_MS,
      );
      expect(res.latestValidLocalPoint.backupId).toBe('BKP-MAN-NEWER');
      expect(res.independentCopy.status).toBe('PROVEN');
      expect(res.independentCopy.sourceBackupId).toBe('BKP-AUTO-PROVEN');
      expect(res.independentCopy.sourceBackupType).toBe('AUTOMATIC_6HR');
      expect(res.overallStatus).toBe('HEALTHY');
    });

    it('#9: failed restore drill produces at least WARNING/P2', () => {
      const auto = makeAutoBackup();
      const res = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [auto],
          independentCopyProof: makeProvenProof(auto),
          restoreDrill: {
            status: 'FAILED',
            actualDurationSeconds: 900,
            testedAt: '2026-12-28T05:00:00.000Z',
          },
        },
        EVAL_NOW_MS,
      );
      expect(res.overallStatus).toBe('WARNING');
      expect(res.priority).toBe('P2');
      expect(res.rtoGovernance.actualRestoreDuration.status).toBe('FAILED');
      expect(res.reason).toContain('restore drill');
    });

    it('#10: locks 6-hour RPO policy even if untyped extra rpoLimitMs parameter is passed', () => {
      const overdueAuto = makeAutoBackup({
        createdAt: new Date(EVAL_NOW_MS - RPO_POLICY_MS - 1).toISOString(),
      });
      const tamperedInput = {
        evidenceComplete: true,
        backups: [overdueAuto],
        independentCopyProof: makeProvenProof(overdueAuto),
        rpoLimitMs: 24 * 60 * 60 * 1000, // Attempted silent override!
      } as unknown as BackupMonitoringInput;

      const res = evaluateBackupMonitoring(tamperedInput, EVAL_NOW_MS);
      expect(res.automaticSchedule.isOverdue).toBe(true);
      expect(res.automaticSchedule.overdueMs).toBe(1);
      expect(res.overallStatus).toBe('CRITICAL');
      expect(res.priority).toBe('P1');
      expect(res.rtoGovernance.rpoPolicy.value).toBe(RPO_POLICY_HOURS);
      expect(res.rtoGovernance.rtoProposedTarget.value).toBe(
        RTO_PROPOSED_TARGET_MINUTES,
      );
      expect(res.rtoGovernance.scriptDefaultTimeout.value).toBe(
        RTO_SCRIPT_DEFAULT_TIMEOUT_SECONDS,
      );
      expect(res.selectionWindowNote).toContain(
        `${BACKUP_COPY_SELECTION_WINDOW_HOURS} jam`,
      );
    });

    it('preserves 19:20 WIB anti-masking, legacy catch-up mirror, exact 6h boundary, integrity P1, and HEALTHY rules', () => {
      // 19:20 WIB: auto 13:08 (6h12m), manual 19:03 (17m)
      const autoOld = makeAutoBackup({
        backupId: 'BKP-AUTO-1308',
        createdAt: '2026-12-29T06:08:00.000Z',
      });
      const manNew = makeAutoBackup({
        backupId: 'BKP-MAN-1903',
        backupType: 'MANUAL_EXPLICIT',
        createdAt: '2026-12-29T12:03:00.000Z',
      });
      const masked = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [autoOld, manNew],
          independentCopyProof: makeProvenProof(manNew),
        },
        EVAL_NOW_MS,
      );
      expect(masked.overallStatus).toBe('WARNING');
      expect(masked.priority).toBe('P2');
      expect(masked.automaticSchedule.isOverdue).toBe(true);
      expect(masked.automaticSchedule.legacyCatchUpTriggered).toBe(false);
      expect(masked.automaticSchedule.legacyCatchUpMaskedByManual).toBe(true);

      // Exact 6h boundary: not overdue, legacy catch-up triggers (>= 6h)
      const exactAuto = makeAutoBackup({
        createdAt: new Date(EVAL_NOW_MS - RPO_POLICY_MS).toISOString(),
      });
      const exactRes = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [exactAuto],
          independentCopyProof: makeProvenProof(exactAuto),
        },
        EVAL_NOW_MS,
      );
      expect(exactRes.automaticSchedule.isOverdue).toBe(false);
      expect(exactRes.automaticSchedule.legacyCatchUpTriggered).toBe(true);
      expect(exactRes.overallStatus).toBe('HEALTHY');

      // Integrity failure (HMAC/SHA-256) stays CRITICAL/P1 even with older valid backup
      const hmacFail = makeAutoBackup({
        backupId: 'BKP-HMAC-FAIL',
        createdAt: '2026-12-29T12:15:00.000Z',
        hmacValid: false,
      });
      const shaFail = makeAutoBackup({
        backupId: 'BKP-SHA-FAIL',
        createdAt: '2026-12-29T12:15:00.000Z',
        checksumValid: false,
      });
      expect(
        evaluateBackupMonitoring(
          { evidenceComplete: true, backups: [exactAuto, hmacFail] },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ overallStatus: 'CRITICAL', priority: 'P1' });
      expect(
        evaluateBackupMonitoring(
          { evidenceComplete: true, backups: [shaFail] },
          EVAL_NOW_MS,
        ).integrity.latestFailureReason,
      ).toContain('SHA-256');

      // Destination integrity FAILED -> CRITICAL/P1
      const destFail = evaluateBackupMonitoring(
        {
          evidenceComplete: true,
          backups: [exactAuto],
          independentCopyProof: makeProvenProof(exactAuto, {
            destinationIntegrityStatus: 'FAILED',
          }),
        },
        EVAL_NOW_MS,
      );
      expect(destFail.overallStatus).toBe('CRITICAL');
      expect(destFail.priority).toBe('P1');

      // Empty backups with complete evidence -> CRITICAL/P1
      expect(
        evaluateBackupMonitoring(
          { evidenceComplete: true, backups: [] },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ overallStatus: 'CRITICAL', priority: 'P1' });

      // Missing source / invalid evaluation clock (#17) -> UNKNOWN
      expect(
        evaluateBackupMonitoring(
          { evidenceComplete: true, backups: null },
          EVAL_NOW_MS,
        ).overallStatus,
      ).toBe('UNKNOWN');
      expect(
        evaluateBackupMonitoring(
          { evidenceComplete: true, backups: [exactAuto] },
          Number.NaN,
        ).overallStatus,
      ).toBe('UNKNOWN');

      // Incomplete evidence with no valid backup or manual-only
      expect(
        evaluateBackupMonitoring(
          { evidenceComplete: false, backups: [] },
          EVAL_NOW_MS,
        ).overallStatus,
      ).toBe('UNKNOWN');
      expect(
        evaluateBackupMonitoring(
          { evidenceComplete: false, backups: [manNew] },
          EVAL_NOW_MS,
        ).overallStatus,
      ).toBe('UNKNOWN');
      expect(
        evaluateBackupMonitoring(
          { evidenceComplete: true, backups: [manNew] },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ overallStatus: 'WARNING', priority: 'P2' });
    });
  });

  describe('evaluateTrafficLatency & evaluateDetectionTiming', () => {
    it('handles NO_TRAFFIC, real 0ms P95, missing P95, and UNKNOWN request count', () => {
      expect(
        evaluateTrafficLatency({
          businessRequestCount: 0,
          probeRequestCount: 10,
          p95Ms: 50,
          maintenanceActive: true,
        }),
      ).toEqual({
        trafficState: 'NO_TRAFFIC',
        businessRequestCount: 0,
        probeRequestCount: 10,
        p95Ms: null,
        label: 'Tidak ada trafik',
        maintenanceActive: true,
      });
      expect(
        evaluateTrafficLatency({ businessRequestCount: 3, p95Ms: 0 }),
      ).toMatchObject({ trafficState: 'ACTIVE', p95Ms: 0, label: '0 ms' });
      expect(
        evaluateTrafficLatency({ businessRequestCount: 3, p95Ms: null }),
      ).toMatchObject({
        trafficState: 'ACTIVE',
        p95Ms: null,
        label: 'Belum diketahui',
      });
      expect(
        evaluateTrafficLatency({ businessRequestCount: null }),
      ).toMatchObject({ trafficState: 'UNKNOWN', label: 'Belum diketahui' });
    });

    it('computes detection delay separately from officer response without fabricating unknown start', () => {
      expect(
        evaluateDetectionTiming({ detectedAt: 'invalid' }, EVAL_NOW_MS),
      ).toEqual({ detectionDelaySec: null, officerResponseSec: null });
      expect(
        evaluateDetectionTiming(
          {
            incidentStartedAt: null,
            detectedAt: '2026-12-29T12:10:00.000Z',
            acknowledgedAt: '2026-12-29T12:13:00.000Z',
          },
          EVAL_NOW_MS,
        ),
      ).toEqual({ detectionDelaySec: null, officerResponseSec: 180 });
      expect(
        evaluateDetectionTiming(
          {
            incidentStartedAt: '2026-12-29T12:08:00.000Z',
            detectedAt: '2026-12-29T12:09:30.000Z',
          },
          EVAL_NOW_MS,
        ),
      ).toEqual({ detectionDelaySec: 90, officerResponseSec: null });
    });
  });

  describe('evaluateOverallSystemHealth (incl. findings #11, #17 & P1 retention)', () => {
    const auto = makeAutoBackup();
    const healthyBackup = evaluateBackupMonitoring(
      {
        evidenceComplete: true,
        backups: [auto],
        independentCopyProof: makeProvenProof(auto),
      },
      EVAL_NOW_MS,
    );
    const freshApi = evaluateSourceFreshness(
      {
        sourceId: 'app-telemetry',
        measuredAt: '2026-12-29T12:19:50.000Z',
        maxAgeMs: 2 * 60 * 1000,
      },
      EVAL_NOW_MS,
    );
    const staleHost = evaluateSourceFreshness(
      {
        sourceId: 'windows-host-collector',
        measuredAt: '2026-12-29T12:00:00.000Z',
        maxAgeMs: 5 * 60 * 1000,
      },
      EVAL_NOW_MS,
    );
    const unknownExt = evaluateSourceFreshness(
      { sourceId: 'external-probe', measuredAt: null },
      EVAL_NOW_MS,
    );

    it('#11: registered critical source that sends no data produces UNKNOWN and lists missingCriticalSourceIds', () => {
      const res = evaluateOverallSystemHealth(
        {
          servicesStatus: 'HEALTHY',
          backup: healthyBackup,
          sources: [freshApi], // windows-host-collector is missing!
          criticalSourceIds: ['app-telemetry', 'windows-host-collector'],
        },
        EVAL_NOW_MS,
      );
      expect(res.overallStatus).toBe('UNKNOWN');
      expect(res.missingCriticalSourceIds).toEqual(['windows-host-collector']);
      expect(res.dimensions.sourceQuality).toBe('PARTIAL');
      expect(res.reason).toContain('windows-host-collector');
    });

    it('preserves proven P1 incident when monitoring sources stop sending data', () => {
      const res = evaluateOverallSystemHealth(
        {
          servicesStatus: 'HEALTHY',
          backup: healthyBackup,
          sources: [], // All sources stopped!
          criticalSourceIds: ['app-telemetry', 'windows-host-collector'],
          openEvents: [{ priority: 'P1', reason: 'Kegagalan integritas DB' }],
        },
        EVAL_NOW_MS,
      );
      expect(res.overallStatus).toBe('CRITICAL');
      expect(res.priority).toBe('P1');
      expect(res.reason).toBe('Kegagalan integritas DB');
      expect(res.dimensions.sourceQuality).toBe('UNKNOWN');
      expect(res.missingCriticalSourceIds).toEqual([
        'app-telemetry',
        'windows-host-collector',
      ]);
    });

    it('#17: invalid evaluationNowMs never produces HEALTHY', () => {
      const res = evaluateOverallSystemHealth(
        {
          servicesStatus: 'HEALTHY',
          backup: healthyBackup,
          sources: [freshApi],
          criticalSourceIds: ['app-telemetry'],
        },
        Number.NaN,
      );
      expect(res.overallStatus).toBe('UNKNOWN');
      expect(res.evaluationNowUtc).toBe('');
    });

    it('covers CRITICAL, WARNING/P2, STALE, UNKNOWN, PARTIAL, and HEALTHY overall states cleanly', () => {
      expect(
        evaluateOverallSystemHealth(
          {
            servicesStatus: 'CRITICAL',
            backup: healthyBackup,
            sources: [freshApi],
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ overallStatus: 'CRITICAL', priority: 'P1' });

      const critBackup = evaluateBackupMonitoring(
        { evidenceComplete: true, backups: [] },
        EVAL_NOW_MS,
      );
      expect(
        evaluateOverallSystemHealth(
          {
            servicesStatus: 'HEALTHY',
            backup: critBackup,
            sources: [freshApi],
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ overallStatus: 'CRITICAL', priority: 'P1' });

      const warnBackup = evaluateBackupMonitoring(
        { evidenceComplete: true, backups: [auto] }, // independentCopy unproven -> WARNING
        EVAL_NOW_MS,
      );
      expect(
        evaluateOverallSystemHealth(
          {
            servicesStatus: 'HEALTHY',
            backup: warnBackup,
            sources: [freshApi],
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ overallStatus: 'ACTION_REQUIRED', priority: 'P2' });

      expect(
        evaluateOverallSystemHealth(
          {
            servicesStatus: 'HEALTHY',
            backup: healthyBackup,
            sources: [freshApi],
            openEvents: [{ priority: 'P2', reason: 'TLS hampir habis' }],
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ overallStatus: 'ACTION_REQUIRED', priority: 'P2' });

      expect(
        evaluateOverallSystemHealth(
          {
            servicesStatus: 'WARNING',
            backup: healthyBackup,
            sources: [freshApi],
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ overallStatus: 'ACTION_REQUIRED', priority: 'P2' });

      expect(
        evaluateOverallSystemHealth(
          {
            servicesStatus: 'HEALTHY',
            backup: healthyBackup,
            sources: [staleHost],
            criticalSourceIds: ['windows-host-collector'],
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({
        overallStatus: 'STALE',
        dimensions: { sourceQuality: 'STALE' },
      });

      expect(
        evaluateOverallSystemHealth(
          {
            servicesStatus: 'HEALTHY',
            backup: healthyBackup,
            sources: [freshApi, unknownExt],
            criticalSourceIds: ['app-telemetry', 'external-probe'],
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({
        overallStatus: 'UNKNOWN',
        dimensions: { sourceQuality: 'PARTIAL' },
      });

      expect(
        evaluateOverallSystemHealth(
          {
            servicesStatus: 'HEALTHY',
            backup: healthyBackup,
            sources: [freshApi],
            criticalSourceIds: ['app-telemetry'],
          },
          EVAL_NOW_MS,
        ),
      ).toMatchObject({
        overallStatus: 'HEALTHY',
        priority: 'NONE',
        missingCriticalSourceIds: [],
        dimensions: {
          services: 'HEALTHY',
          dataProtection: 'HEALTHY',
          sourceQuality: 'HEALTHY',
        },
      });
    });
  });
});
