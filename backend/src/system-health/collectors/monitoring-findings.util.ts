import {
  RPO_POLICY_MS,
  evaluateBackupMonitoring,
  parseStrictUtcTimestamp,
  type BackupMonitoringResult,
  type HealthStatus,
  type PriorityLevel,
} from '../system-health-indicators.util';
import {
  SYSTEM_HEALTH_EXPECTED_CORE_SERVICES,
  type SystemHealthEventRecord,
  type SystemHealthSnapshot,
} from '../system-health.types';

export interface OperationalFinding {
  fingerprint: string;
  logicalId: string;
  priority: Exclude<PriorityLevel, 'NONE'>;
  reason: string;
  incidentStartedAtUtc: string | null;
  pic: string;
  firstAction: string;
  runbookRef: string | null;
}

export interface CoreServicesAssessment {
  status: HealthStatus;
  observationDegraded: boolean;
  findings: OperationalFinding[];
}

const UNOBSERVED_STATES = new Set(['ERROR', 'NOT_FOUND', 'UNKNOWN']);

/**
 * Single shared core-service assessment used by BOTH SystemHealthService (summary)
 * and buildOperationalFindings() (incident history). Prevents drift and duplicates.
 */
export function evaluateCoreServicesAssessment(
  snapshot: SystemHealthSnapshot | null,
): CoreServicesAssessment {
  const findings: OperationalFinding[] = [];
  if (!snapshot) {
    return { status: 'UNKNOWN', observationDegraded: true, findings };
  }

  const details = Array.isArray(snapshot.serviceDetails)
    ? snapshot.serviceDetails
    : [];
  const obsState = snapshot.servicesObservationState;
  const running = snapshot.coreServicesRunning ?? null;
  const healthy = snapshot.coreServicesHealthy ?? null;
  const total = snapshot.coreServicesTotal ?? null;

  const allDetailsUnobserved =
    details.length > 0 &&
    details.every((svc) => UNOBSERVED_STATES.has(svc.state));
  const anyDetailUnobserved = details.some((svc) =>
    UNOBSERVED_STATES.has(svc.state),
  );
  const criticalDetails = details.filter(
    (svc) =>
      svc.state === 'EXITED' ||
      svc.state === 'RESTARTING' ||
      svc.health === 'UNHEALTHY' ||
      svc.status === 'CRITICAL',
  );
  const warningDetails = details.filter(
    (svc) =>
      !criticalDetails.includes(svc) &&
      (svc.health === 'STARTING' || svc.status === 'WARNING'),
  );
  const unknownDetails = details.filter(
    (svc) =>
      !criticalDetails.includes(svc) &&
      !warningDetails.includes(svc) &&
      (svc.status === 'UNKNOWN' ||
        (svc.state === 'RUNNING' && svc.health === 'NONE') ||
        UNOBSERVED_STATES.has(svc.state)),
  );

  // Finding 04: Docker observation failed completely -> UNKNOWN, NO fake P1!
  if (
    (obsState === 'FAILED' ||
      (allDetailsUnobserved && snapshot.servicesStatus !== 'CRITICAL')) &&
    criticalDetails.length === 0
  ) {
    return {
      status: 'UNKNOWN',
      observationDegraded: true,
      findings: [],
    };
  }

  let observationDegraded =
    obsState === 'PARTIAL' || obsState === 'FAILED' || anyDetailUnobserved;
  let status: HealthStatus = 'HEALTHY';

  // Emit distinct P1/P2 findings per failing service (no duplicate aggregate event).
  for (const svc of criticalDetails) {
    status = 'CRITICAL';
    const detailDesc =
      svc.health === 'UNHEALTHY'
        ? 'berstatus UNHEALTHY pada healthcheck'
        : svc.state === 'EXITED'
          ? `berhenti (EXITED, exit code ${svc.exitCode ?? 'unknown'})`
          : svc.state === 'RESTARTING'
            ? 'mengalami RESTARTING berulang'
            : 'dilaporkan CRITICAL';
    findings.push({
      fingerprint: `fp:core-service:${svc.logicalId}`,
      logicalId: svc.logicalId,
      priority: 'P1',
      reason: `Layanan utama ${svc.name} ${detailDesc}.`,
      incidentStartedAtUtc: null,
      pic: 'SRE / IT Infrastructure',
      firstAction: `Periksa status dan log layanan ${svc.name} segera.`,
      runbookRef: 'RUNBOOK-SVC-DOWN-01',
    });
  }

  for (const svc of warningDetails) {
    if (status !== 'CRITICAL') status = 'WARNING';
    findings.push({
      fingerprint: `fp:core-service:${svc.logicalId}`,
      logicalId: svc.logicalId,
      priority: 'P2',
      reason: `Layanan utama ${svc.name} memerlukan perhatian (${svc.health === 'STARTING' ? 'STARTING' : 'WARNING'}).`,
      incidentStartedAtUtc: null,
      pic: 'IT Infrastructure',
      firstAction: `Pantau kesiapan layanan ${svc.name}.`,
      runbookRef: 'RUNBOOK-SVC-DOWN-01',
    });
  }

  // Check aggregate servicesStatus === CRITICAL even when running count looks high (no duplicate if detail exists).
  if (snapshot.servicesStatus === 'CRITICAL' && criticalDetails.length === 0) {
    status = 'CRITICAL';
    findings.push({
      fingerprint: 'fp:core-services:down',
      logicalId: 'core-services',
      priority: 'P1',
      reason: 'Status agregat layanan utama melaporkan kondisi CRITICAL.',
      incidentStartedAtUtc: null,
      pic: 'SRE / IT Infrastructure',
      firstAction: 'Periksa seluruh container utama dan healthcheck segera.',
      runbookRef: 'RUNBOOK-SVC-DOWN-01',
    });
  }

  // Validate aggregate running count (when details don't already explain missing/failing services).
  const validCount =
    running !== null &&
    total !== null &&
    Number.isInteger(running) &&
    Number.isInteger(total) &&
    total === SYSTEM_HEALTH_EXPECTED_CORE_SERVICES &&
    running >= 0 &&
    running <= total;

  if (!validCount) {
    if (status === 'HEALTHY') status = 'UNKNOWN';
    observationDegraded = true;
  } else if (criticalDetails.length === 0 && warningDetails.length === 0) {
    if (
      snapshot.servicesStatus !== 'CRITICAL' &&
      (running === 0 || running < total - 1)
    ) {
      if (obsState !== 'PARTIAL') {
        status = 'CRITICAL';
        findings.push({
          fingerprint: 'fp:core-services:down',
          logicalId: 'core-services',
          priority: 'P1',
          reason: `Hanya ${running} dari ${total} layanan utama yang berjalan.`,
          incidentStartedAtUtc: null,
          pic: 'SRE / IT Infrastructure',
          firstAction: 'Periksa container utama yang berhenti segera.',
          runbookRef: 'RUNBOOK-SVC-DOWN-01',
        });
      } else {
        if (status === 'HEALTHY') status = 'UNKNOWN';
      }
    } else if (snapshot.servicesStatus !== 'CRITICAL' && running < total) {
      if (obsState !== 'PARTIAL') {
        if (status !== 'CRITICAL') status = 'WARNING';
        findings.push({
          fingerprint: 'fp:core-services:degraded',
          logicalId: 'core-services',
          priority: 'P2',
          reason: `Hanya ${running} dari ${total} layanan utama yang berjalan.`,
          incidentStartedAtUtc: null,
          pic: 'IT Infrastructure',
          firstAction: 'Periksa layanan utama yang tidak aktif.',
          runbookRef: 'RUNBOOK-SVC-DOWN-01',
        });
      } else if (status === 'HEALTHY') {
        status = 'UNKNOWN';
      }
    }
  }

  // RUNNING without healthcheck (or healthy < total without warning/critical) MUST stay UNKNOWN, never HEALTHY.
  if (status === 'HEALTHY') {
    if (
      unknownDetails.length > 0 ||
      snapshot.servicesStatus === 'UNKNOWN' ||
      (healthy !== null && validCount && healthy < (total as number))
    ) {
      status = 'UNKNOWN';
    } else if (snapshot.servicesStatus === 'WARNING') {
      status = 'WARNING';
    } else if (snapshot.servicesStatus === 'STALE') {
      status = 'STALE';
    }
  }

  return { status, observationDegraded, findings };
}

export function evaluateExternalProbeStatus(
  probe: SystemHealthSnapshot['externalProbe'],
  evaluationNowMs: number,
): {
  status: HealthStatus;
  priority: PriorityLevel;
  reason: string;
  measuredAtUtc: string | null;
  validUntilUtc: string | null;
  observerPerspective:
    'EXTERNAL_INDEPENDENT' | 'LOCAL_SAME_HOST' | 'UNCONFIGURED';
  httpStatus: number | null;
  latencyMs: number | null;
  failureCode: string | null;
} {
  if (!probe || probe.observerPerspective !== 'EXTERNAL_INDEPENDENT') {
    return {
      status: 'UNKNOWN',
      priority: 'NONE',
      reason:
        probe?.observerPerspective === 'LOCAL_SAME_HOST'
          ? 'Probe lokal tidak dianggap bukti akses eksternal pengguna independen.'
          : 'Titik pengamatan eksternal independen belum dikonfigurasi.',
      measuredAtUtc: null,
      validUntilUtc: null,
      observerPerspective: probe?.observerPerspective ?? 'UNCONFIGURED',
      httpStatus: probe?.httpStatus ?? null,
      latencyMs: probe?.latencyMs ?? null,
      failureCode: probe?.failureCode ?? 'NOT_INDEPENDENT',
    };
  }

  const measured =
    probe.measuredAt != null
      ? parseStrictUtcTimestamp(probe.measuredAt, evaluationNowMs)
      : null;
  const validUntil =
    probe.validUntil != null
      ? parseStrictUtcTimestamp(probe.validUntil, evaluationNowMs, {
          allowFuture: true,
        })
      : null;

  const measuredAtUtc = measured?.ok ? measured.isoUtc : null;
  const validUntilUtc = validUntil?.ok ? validUntil.isoUtc : null;

  if (validUntil?.ok && evaluationNowMs > validUntil.ms) {
    return {
      status: 'STALE',
      priority: 'NONE',
      reason: 'Bukti probe eksternal independen telah kedaluwarsa.',
      measuredAtUtc,
      validUntilUtc,
      observerPerspective: probe.observerPerspective,
      httpStatus: probe.httpStatus,
      latencyMs: probe.latencyMs,
      failureCode: 'STALE',
    };
  }

  const isCriticalHttp =
    probe.httpStatus === 502 ||
    probe.httpStatus === 503 ||
    probe.httpStatus === 504;
  if (probe.status === 'CRITICAL' || isCriticalHttp) {
    return {
      status: 'CRITICAL',
      priority: 'P1',
      reason:
        probe.reason ||
        (probe.httpStatus
          ? `Probe eksternal independen menerima HTTP ${probe.httpStatus}.`
          : 'Probe eksternal independen gagal menjangkau aplikasi.'),
      measuredAtUtc,
      validUntilUtc,
      observerPerspective: probe.observerPerspective,
      httpStatus: probe.httpStatus,
      latencyMs: probe.latencyMs,
      failureCode:
        probe.failureCode ??
        (probe.httpStatus ? `HTTP_${probe.httpStatus}` : 'PROBE_FAILED'),
    };
  }

  if (probe.httpStatus === 200 && probe.status === 'HEALTHY' && measured?.ok) {
    return {
      status: 'HEALTHY',
      priority: 'NONE',
      reason: 'Akses eksternal independen merespons normal (HTTP 200).',
      measuredAtUtc,
      validUntilUtc,
      observerPerspective: probe.observerPerspective,
      httpStatus: 200,
      latencyMs: probe.latencyMs,
      failureCode: null,
    };
  }

  return {
    status: probe.status === 'WARNING' ? 'WARNING' : 'UNKNOWN',
    priority: probe.status === 'WARNING' ? 'P2' : 'NONE',
    reason:
      probe.reason ||
      'Status probe eksternal independen belum dapat dipastikan.',
    measuredAtUtc,
    validUntilUtc,
    observerPerspective: probe.observerPerspective,
    httpStatus: probe.httpStatus,
    latencyMs: probe.latencyMs,
    failureCode: probe.failureCode ?? 'INVALID_PROBE',
  };
}

export interface BuildFindingsOptions {
  /** When false (host snapshot failed read or expired), skips host/backup findings so stale/corrupt data never fabricates new P1s. */
  includeHostFindings?: boolean;
}

/**
 * Single shared generator of distinct operational findings with stable fingerprints.
 * Ensures P1 and P2 issues occurring simultaneously are ALL retained separately.
 * Unknown incident start times strictly remain `null`.
 */
export function buildOperationalFindings(
  snapshot: SystemHealthSnapshot,
  backupEval: BackupMonitoringResult,
  evaluationNowMs: number,
  options: BuildFindingsOptions = {},
): OperationalFinding[] {
  const includeHostFindings = options.includeHostFindings !== false;
  const findings: OperationalFinding[] = [];

  if (includeHostFindings) {
    // 1. Core services (shared logic with summary — handles UNHEALTHY, EXITED, RUNNING-no-healthcheck, Docker observation failure)
    findings.push(...evaluateCoreServicesAssessment(snapshot).findings);

    // 2. Migrator / one-shot jobs
    for (const job of snapshot.oneShotJobs ?? []) {
      const failed =
        job.status === 'FAILED' ||
        (job.exitCode !== null && job.exitCode !== 0);
      if (failed) {
        findings.push({
          fingerprint: `fp:migrator:${job.logicalId}:failed`,
          logicalId: job.logicalId,
          priority: 'P1',
          reason: `Tugas satu kali ${job.logicalId} gagal (exit code ${job.exitCode ?? 'unknown'}).`,
          incidentStartedAtUtc: null,
          pic: 'DBA / SRE',
          firstAction:
            'Periksa hasil tugas migrasi tanpa menjalankan ulang secara paksa di produksi.',
          runbookRef: 'RUNBOOK-MIGRATOR-01',
        });
      } else if (job.status === 'RUNNING') {
        findings.push({
          fingerprint: `fp:migrator:${job.logicalId}:running`,
          logicalId: job.logicalId,
          priority: 'P2',
          reason: `Tugas satu kali ${job.logicalId} masih berjalan.`,
          incidentStartedAtUtc: null,
          pic: 'SRE / DBA',
          firstAction: 'Pantau durasi tugas migrasi hingga selesai.',
          runbookRef: null,
        });
      }
    }

    // 3. Upload readiness failure
    const upload = snapshot.uploadReadinessEvidence ?? null;
    if (upload) {
      const uploadMeasured =
        upload.measuredAt != null
          ? parseStrictUtcTimestamp(upload.measuredAt, evaluationNowMs)
          : null;
      const uploadStartUtc = uploadMeasured?.ok ? uploadMeasured.isoUtc : null;
      if (upload.status === 'CRITICAL' || upload.writable === false) {
        findings.push({
          fingerprint: 'fp:upload-readiness:failed',
          logicalId: 'upload-readiness',
          priority: 'P1',
          reason:
            'Bukti kesiapan unggah gagal atau direktori tidak dapat ditulis.',
          incidentStartedAtUtc: uploadStartUtc,
          pic: 'SRE / IT Infrastructure',
          firstAction:
            'Periksa izin tulis penyimpanan unggah dan kapasitas disk.',
          runbookRef: 'RUNBOOK-UPLOAD-01',
        });
      } else if (upload.status === 'WARNING') {
        findings.push({
          fingerprint: 'fp:upload-readiness:warning',
          logicalId: 'upload-readiness',
          priority: 'P2',
          reason: 'Bukti kesiapan unggah melaporkan peringatan.',
          incidentStartedAtUtc: uploadStartUtc,
          pic: 'IT Infrastructure',
          firstAction: 'Periksa kondisi penyimpanan unggah.',
          runbookRef: null,
        });
      }
    }

    // 4. Backup — DISTINCT fingerprints per failure class (never collapsed!)
    if (backupEval.integrity.status === 'FAILED') {
      findings.push({
        fingerprint: 'fp:backup-integrity:failed',
        logicalId: 'backup-integrity',
        priority: 'P1',
        reason:
          'Verifikasi integritas checksum atau HMAC backup terbaru gagal.',
        incidentStartedAtUtc: backupEval.integrity.latestFailureAtUtc ?? null,
        pic: backupEval.pic ?? 'DBA / Security',
        firstAction:
          'Amankan bukti kegagalan integritas tanpa menjalankan auto-restore.',
        runbookRef: 'RUNBOOK-BKP-01',
      });
    }

    // Finding 03: Separate destination integrity failure (P1) from NOT_PROVEN/SAME_HOST (P2)!
    if (backupEval.independentCopy.status === 'FAILED') {
      const proofVerifiedParsed =
        snapshot.backup?.independentCopyProof?.verifiedAt != null
          ? parseStrictUtcTimestamp(
              snapshot.backup.independentCopyProof.verifiedAt,
              evaluationNowMs,
            )
          : null;
      findings.push({
        fingerprint: 'fp:backup-independent:integrity-failed',
        logicalId: 'backup-independent-integrity',
        priority: 'P1',
        reason:
          'Verifikasi integritas salinan fisik independen di tujuan gagal.',
        incidentStartedAtUtc: proofVerifiedParsed?.ok
          ? proofVerifiedParsed.isoUtc
          : null,
        pic: 'DBA',
        firstAction:
          'Karantina arsip tujuan yang gagal dan verifikasi ulang proses penyalinan tanpa auto-restore.',
        runbookRef: 'RUNBOOK-BKP-01',
      });
    } else if (backupEval.independentCopy.status === 'NOT_PROVEN') {
      findings.push({
        fingerprint: 'fp:backup-independent:unproven',
        logicalId: 'backup-independent-copy',
        priority: 'P2',
        reason:
          'Salinan fisik independen belum terbukti terpisah dari host utama.',
        incidentStartedAtUtc: null,
        pic: 'IT Infrastructure',
        firstAction:
          'Konfirmasi lokasi fisik terpisah dan integritas salinan tujuan.',
        runbookRef: null,
      });
    }

    // Finding 02: Local 6-hour RPO breach (complete clean evidence, no valid local point <= 21,600,000 ms)
    const hasUnknownLocalRecord = (snapshot.backup?.backups ?? []).some(
      (b) => b.localStatus === 'UNKNOWN',
    );
    const hasCleanCompleteBackupEvidence =
      snapshot.backup?.evidenceComplete === true &&
      (snapshot.backupInvalidRecordCount ?? 0) === 0 &&
      backupEval.rejectedRecordCount === 0 &&
      !hasUnknownLocalRecord;
    if (
      hasCleanCompleteBackupEvidence &&
      !backupEval.latestValidLocalPoint.withinRpoWindow &&
      backupEval.overallStatus === 'CRITICAL' &&
      backupEval.integrity.status !== 'FAILED' &&
      backupEval.independentCopy.status !== 'FAILED'
    ) {
      const localCreatedParsed =
        backupEval.latestValidLocalPoint.sourceCreatedAtUtc != null
          ? parseStrictUtcTimestamp(
              backupEval.latestValidLocalPoint.sourceCreatedAtUtc,
              evaluationNowMs,
            )
          : null;
      findings.push({
        fingerprint: 'fp:backup-local-rpo:breached',
        logicalId: 'backup-local-rpo',
        priority: 'P1',
        reason:
          backupEval.latestValidLocalPoint.backupId === null
            ? 'Bukti lengkap menunjukkan tidak ada titik pemulihan lokal sah.'
            : 'Titik pemulihan lokal sah melewati batas RPO resmi 6 jam.',
        incidentStartedAtUtc: localCreatedParsed?.ok
          ? new Date(localCreatedParsed.ms + RPO_POLICY_MS).toISOString()
          : null,
        pic: backupEval.pic ?? 'DBA',
        firstAction:
          'Eskalasi ke DBA untuk memeriksa layanan backup & ruang disk tanpa melakukan restore otomatis.',
        runbookRef: 'RUNBOOK-BKP-01',
      });
    }

    if (backupEval.backupFailure.failureVisible) {
      const isAuto = backupEval.backupFailure.latestAutoAttemptFailed === true;
      findings.push({
        fingerprint: 'fp:backup-execution:failed',
        logicalId: 'backup-execution',
        priority: backupEval.overallStatus === 'CRITICAL' ? 'P1' : 'P2',
        reason: isAuto
          ? 'Percobaan backup otomatis terbaru gagal.'
          : 'Percobaan backup terbaru gagal dieksekusi.',
        incidentStartedAtUtc: backupEval.backupFailure.failedAtUtc ?? null,
        pic: backupEval.pic ?? 'DBA / IT Infrastructure',
        firstAction:
          'Periksa log backup dan kapasitas penyimpanan tanpa menghapus arsip.',
        runbookRef: 'RUNBOOK-BKP-01',
      });
    }

    if (backupEval.automaticSchedule.isOverdue) {
      const latestMs = backupEval.automaticSchedule.latestValidAtUtc
        ? parseStrictUtcTimestamp(
            backupEval.automaticSchedule.latestValidAtUtc,
            evaluationNowMs,
          )
        : null;
      findings.push({
        fingerprint: 'fp:backup-auto:overdue',
        logicalId: 'backup-auto',
        priority: 'P2',
        reason: 'Jadwal backup otomatis melewati batas RPO resmi 6 jam.',
        incidentStartedAtUtc: latestMs?.ok
          ? new Date(latestMs.ms + RPO_POLICY_MS).toISOString()
          : null,
        pic: 'IT Infrastructure / Penjadwal',
        firstAction:
          'Periksa status penjadwal backup otomatis tanpa menghapus arsip.',
        runbookRef: 'RUNBOOK-BKP-AUTO-01',
      });
    }

    if (backupEval.rtoGovernance.actualRestoreDuration.status === 'FAILED') {
      findings.push({
        fingerprint: 'fp:backup-restore-drill:failed',
        logicalId: 'backup-restore-drill',
        priority: 'P2',
        reason: 'Pengujian pemulihan (restore drill) terakhir gagal.',
        incidentStartedAtUtc:
          backupEval.rtoGovernance.actualRestoreDuration.testedAtUtc ?? null,
        pic: 'DBA / IT Infrastructure',
        firstAction:
          'Tinjau hasil uji pemulihan terisolasi sebelum rilis berikutnya.',
        runbookRef: null,
      });
    }

    // 6. Release mismatch
    const rel = snapshot.release;
    if (
      rel &&
      (rel.runningDigestMatch === 'MISMATCH' ||
        (rel.activePointerSha &&
          rel.releaseManifestSha &&
          rel.activePointerSha !== rel.releaseManifestSha))
    ) {
      findings.push({
        fingerprint: 'fp:release:mismatch',
        logicalId: 'release-identity',
        priority: 'P2',
        reason:
          'Digest image berjalan atau penunjuk rilis tidak sesuai manifest rilis.',
        incidentStartedAtUtc: null,
        pic: 'SRE / IT Infrastructure',
        firstAction:
          'Cocokkan digest image aktif terhadap release manifest resmi.',
        runbookRef: 'RUNBOOK-RELEASE-01',
      });
    }
  }

  // 5. External independent probe failure (always evaluated independently from host reader)
  const extEval = evaluateExternalProbeStatus(
    snapshot.externalProbe,
    evaluationNowMs,
  );
  if (extEval.status === 'CRITICAL') {
    findings.push({
      fingerprint: 'fp:external-probe:failed',
      logicalId: 'external-user-probe',
      priority: 'P1',
      reason: extEval.reason,
      incidentStartedAtUtc: extEval.measuredAtUtc,
      pic: 'SRE / Network',
      firstAction:
        'Periksa gateway eksternal, Nginx, dan konektivitas pengguna.',
      runbookRef: 'RUNBOOK-EXT-PROBE-01',
    });
  }

  return findings;
}

export function findingToEventRecord(
  finding: OperationalFinding,
  eventId: string,
  nowIso: string,
): SystemHealthEventRecord {
  return {
    eventId,
    fingerprint: finding.fingerprint,
    logicalId: finding.logicalId,
    priority: finding.priority,
    state: 'OPEN',
    metricValue: null,
    unit: 'status',
    reason: finding.reason,
    firstDetectedAtUtc: nowIso,
    incidentStartedAtUtc: finding.incidentStartedAtUtc,
    detectedAtUtc: nowIso,
    measuredAtUtc: nowIso,
    receivedAtUtc: nowIso,
    validUntilUtc: null,
    acknowledgedAtUtc: null,
    repeatCount: 1,
    pic: finding.pic,
    firstAction: finding.firstAction,
    runbookRef: finding.runbookRef,
  };
}

export { evaluateBackupMonitoring };
