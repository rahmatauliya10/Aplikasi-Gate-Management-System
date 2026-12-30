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

/**
 * Single shared generator of distinct operational findings with stable fingerprints.
 * Ensures P1 and P2 issues occurring simultaneously are ALL retained separately
 * (never collapsed into one generic backup or services fingerprint).
 */
export function buildOperationalFindings(
  snapshot: SystemHealthSnapshot,
  backupEval: BackupMonitoringResult,
  evaluationNowMs: number,
): OperationalFinding[] {
  const nowIso = new Date(evaluationNowMs).toISOString();
  const findings: OperationalFinding[] = [];

  // 1. Core services count / failure
  const running = snapshot.coreServicesRunning ?? null;
  const total = snapshot.coreServicesTotal ?? null;
  if (
    running !== null &&
    total !== null &&
    Number.isInteger(running) &&
    Number.isInteger(total) &&
    total === SYSTEM_HEALTH_EXPECTED_CORE_SERVICES &&
    running >= 0 &&
    running <= total
  ) {
    if (running === 0 || running < total - 1) {
      findings.push({
        fingerprint: 'fp:core-services:down',
        logicalId: 'core-services',
        priority: 'P1',
        reason: `Hanya ${running} dari ${total} layanan utama yang berjalan.`,
        incidentStartedAtUtc: nowIso,
        pic: 'SRE / IT Infrastructure',
        firstAction: 'Periksa container utama yang berhenti segera.',
        runbookRef: 'RUNBOOK-SVC-DOWN-01',
      });
    } else if (running < total) {
      findings.push({
        fingerprint: 'fp:core-services:degraded',
        logicalId: 'core-services',
        priority: 'P2',
        reason: `Hanya ${running} dari ${total} layanan utama yang berjalan.`,
        incidentStartedAtUtc: nowIso,
        pic: 'IT Infrastructure',
        firstAction: 'Periksa layanan utama yang tidak aktif.',
        runbookRef: 'RUNBOOK-SVC-DOWN-01',
      });
    }
  }

  // 2. Migrator / one-shot jobs
  for (const job of snapshot.oneShotJobs ?? []) {
    const failed =
      job.status === 'FAILED' || (job.exitCode !== null && job.exitCode !== 0);
    if (failed) {
      findings.push({
        fingerprint: `fp:migrator:${job.logicalId}:failed`,
        logicalId: job.logicalId,
        priority: 'P1',
        reason: `Tugas satu kali ${job.logicalId} gagal (exit code ${job.exitCode ?? 'unknown'}).`,
        incidentStartedAtUtc: nowIso,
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
        incidentStartedAtUtc: nowIso,
        pic: 'SRE / DBA',
        firstAction: 'Pantau durasi tugas migrasi hingga selesai.',
        runbookRef: null,
      });
    }
  }

  // 3. Upload readiness failure
  const upload = snapshot.uploadReadinessEvidence ?? null;
  if (upload) {
    if (upload.status === 'CRITICAL' || upload.writable === false) {
      findings.push({
        fingerprint: 'fp:upload-readiness:failed',
        logicalId: 'upload-readiness',
        priority: 'P1',
        reason:
          'Bukti kesiapan unggah gagal atau direktori tidak dapat ditulis.',
        incidentStartedAtUtc: nowIso,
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
        incidentStartedAtUtc: nowIso,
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
      reason: 'Verifikasi integritas checksum atau HMAC backup terbaru gagal.',
      incidentStartedAtUtc: backupEval.integrity.latestFailureAtUtc ?? nowIso,
      pic: backupEval.pic ?? 'DBA / Security',
      firstAction:
        'Amankan bukti kegagalan integritas tanpa menjalankan auto-restore.',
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
      incidentStartedAtUtc: backupEval.backupFailure.failedAtUtc ?? nowIso,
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
        : nowIso,
      pic: 'IT Infrastructure / Penjadwal',
      firstAction:
        'Periksa status penjadwal backup otomatis tanpa menghapus arsip.',
      runbookRef: 'RUNBOOK-BKP-AUTO-01',
    });
  }
  if (
    backupEval.independentCopy.status === 'NOT_PROVEN' ||
    backupEval.independentCopy.status === 'FAILED'
  ) {
    findings.push({
      fingerprint: 'fp:backup-independent:unproven',
      logicalId: 'backup-independent-copy',
      priority: 'P2',
      reason:
        backupEval.independentCopy.status === 'FAILED'
          ? 'Verifikasi integritas salinan fisik independen gagal.'
          : 'Salinan fisik independen belum terbukti terpisah dari host utama.',
      incidentStartedAtUtc: nowIso,
      pic: 'IT Infrastructure',
      firstAction:
        'Konfirmasi lokasi fisik terpisah dan integritas salinan tujuan.',
      runbookRef: null,
    });
  }
  if (backupEval.rtoGovernance.actualRestoreDuration.status === 'FAILED') {
    findings.push({
      fingerprint: 'fp:backup-restore-drill:failed',
      logicalId: 'backup-restore-drill',
      priority: 'P2',
      reason: 'Pengujian pemulihan (restore drill) terakhir gagal.',
      incidentStartedAtUtc:
        backupEval.rtoGovernance.actualRestoreDuration.testedAtUtc ?? nowIso,
      pic: 'DBA / IT Infrastructure',
      firstAction:
        'Tinjau hasil uji pemulihan terisolasi sebelum rilis berikutnya.',
      runbookRef: null,
    });
  }

  // 5. External independent probe failure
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
      incidentStartedAtUtc: extEval.measuredAtUtc ?? nowIso,
      pic: 'SRE / Network',
      firstAction:
        'Periksa gateway eksternal, Nginx, dan konektivitas pengguna.',
      runbookRef: 'RUNBOOK-EXT-PROBE-01',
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
      incidentStartedAtUtc: nowIso,
      pic: 'SRE / IT Infrastructure',
      firstAction:
        'Cocokkan digest image aktif terhadap release manifest resmi.',
      runbookRef: 'RUNBOOK-RELEASE-01',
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
