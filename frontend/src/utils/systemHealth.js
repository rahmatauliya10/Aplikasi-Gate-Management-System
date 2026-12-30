import {
  formatBackupTimestampWib,
  getStatusMeta,
  normalizeMonitoringDataQuality,
  resolveBackupDashboardView,
  sanitizeDisplayStatus,
} from './backupStatus'

export const SYSTEM_HEALTH_POLL_INTERVAL_MS = 60_000
export const TREND_RANGES = [
  { value: '1h', label: '1 Jam' },
  { value: '6h', label: '6 Jam' },
  { value: '24h', label: '24 Jam' },
  { value: '7d', label: '7 Hari' },
]

export const EVENT_STATUS_FILTERS = [
  { value: 'ALL', label: 'Semua Status' },
  { value: 'OPEN', label: 'Terbuka (OPEN)' },
  { value: 'RESOLVED', label: 'Selesai (RESOLVED)' },
]

export const EVENT_PRIORITY_FILTERS = [
  { value: 'ALL', label: 'Semua Prioritas' },
  { value: 'P1', label: 'P1 (Kritis)' },
  { value: 'P2', label: 'P2 (Perlu Tindakan)' },
  { value: 'INFO', label: 'INFO' },
]

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
}

function isFiniteNonNeg(value) {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0
}

export function isSystemHealthFeatureEnabled(flagValue = import.meta.env.VITE_SYSTEM_HEALTH_ENABLED) {
  return flagValue === 'true'
}

export function sanitizeDisplayText(raw, fallback = 'Belum diketahui', maxLen = 280) {
  if (typeof raw !== 'string') return fallback
  const cleaned = raw.replace(/[\0\r\n\t]/g, ' ').trim()
  if (!cleaned) return fallback
  return cleaned.length > maxLen ? `${cleaned.slice(0, maxLen)}…` : cleaned
}

export function parseRetryAfterSeconds(headers) {
  if (!headers || typeof headers !== 'object') return null
  const raw = headers['retry-after'] ?? headers['Retry-After']
  if (raw === undefined || raw === null) return null
  const text = String(raw).trim()
  if (!text) return null
  if (/^\d+$/.test(text)) {
    const secs = Number(text)
    if (Number.isFinite(secs) && secs >= 0) {
      return Math.min(600, Math.max(1, secs))
    }
  }
  const targetMs = Date.parse(text)
  if (Number.isFinite(targetMs)) {
    const diffSec = Math.ceil((targetMs - Date.now()) / 1000)
    if (diffSec > 0) return Math.min(600, diffSec)
  }
  return null
}

export function classifySourceState(rawState) {
  const key = typeof rawState === 'string' ? rawState.trim().toUpperCase() : ''
  if (key === 'OK') {
    return {
      code: 'OK',
      isHealthy: true,
      isDegraded: false,
      label: 'Tersedia (OK)',
      message: '',
    }
  }
  if (key === 'ERROR') {
    return {
      code: 'ERROR',
      isHealthy: false,
      isDegraded: true,
      label: 'Sumber gagal (ERROR)',
      message: 'Sumber data gagal dibaca oleh server.',
    }
  }
  if (key === 'TIMEOUT') {
    return {
      code: 'TIMEOUT',
      isHealthy: false,
      isDegraded: true,
      label: 'Sumber timeout (TIMEOUT)',
      message: 'Pembacaan sumber data melewati batas waktu di server.',
    }
  }
  if (key === 'INVALID_DATA') {
    return {
      code: 'INVALID_DATA',
      isHealthy: false,
      isDegraded: true,
      label: 'Data tidak valid (INVALID_DATA)',
      message: 'Sumber data mengembalikan format atau isi yang tidak valid.',
    }
  }
  if (key === 'CORRUPT_STATE') {
    return {
      code: 'CORRUPT_STATE',
      isHealthy: false,
      isDegraded: true,
      label: 'Riwayat korup (CORRUPT_STATE)',
      message: 'Sebagian atau seluruh berkas riwayat mengalami kerusakan integritas.',
    }
  }
  return {
    code: 'UNKNOWN',
    isHealthy: false,
    isDegraded: true,
    label: 'Status sumber tidak diketahui',
    message: 'Status pembacaan sumber data belum diketahui atau tidak dikenali.',
  }
}

export function mapSystemHealthApiError(error) {
  if (error?.code === 'ECONNABORTED' || error?.code === 'ETIMEDOUT' || error?.message === 'timeout') {
    return {
      code: 'TIMEOUT',
      stopPolling: false,
      revokeAccess: false,
      retryAfterSec: null,
      message: 'Permintaan pemantauan melewati batas waktu. Silakan coba lagi.',
    }
  }
  const httpStatus = error?.response?.status
  if (httpStatus === 401) {
    return {
      code: 'UNAUTHORIZED',
      stopPolling: true,
      revokeAccess: true,
      retryAfterSec: null,
      message: 'Sesi login tidak valid atau telah berakhir. Silakan masuk kembali.',
    }
  }
  if (httpStatus === 403) {
    return {
      code: 'FORBIDDEN',
      stopPolling: true,
      revokeAccess: true,
      retryAfterSec: null,
      message: 'Akses ditolak. Halaman ini hanya tersedia untuk pengguna ADMIN.',
    }
  }
  if (httpStatus === 404) {
    return {
      code: 'DISABLED',
      stopPolling: true,
      revokeAccess: true,
      retryAfterSec: null,
      message: 'Fitur pemantauan kesehatan sistem sedang dinonaktifkan pada server.',
    }
  }
  if (httpStatus === 429) {
    const retryAfterSec = parseRetryAfterSeconds(error?.response?.headers)
    return {
      code: 'RATE_LIMITED',
      stopPolling: false,
      revokeAccess: false,
      retryAfterSec,
      message: retryAfterSec
        ? `Terlalu banyak permintaan dalam waktu singkat. Tunggu ${retryAfterSec} detik sebelum memuat ulang.`
        : 'Terlalu banyak permintaan dalam waktu singkat. Tunggu sebentar sebelum memuat ulang.',
    }
  }
  return {
    code: 'UNAVAILABLE',
    stopPolling: false,
    revokeAccess: false,
    retryAfterSec: null,
    message: 'Layanan pemantauan sedang tidak dapat dijangkau. Periksa koneksi lalu coba lagi.',
  }
}

export function getPriorityMeta(rawPriority) {
  const key = typeof rawPriority === 'string' ? rawPriority.trim().toUpperCase() : ''
  if (key === 'P1') {
    return {
      code: 'P1',
      label: 'P1 · Kritis',
      badgeClass: 'bg-rose-100 text-rose-800 border-rose-200 dark:bg-rose-950/60 dark:text-rose-300 dark:border-rose-800',
    }
  }
  if (key === 'P2') {
    return {
      code: 'P2',
      label: 'P2 · Perlu Tindakan',
      badgeClass: 'bg-amber-100 text-amber-800 border-amber-200 dark:bg-amber-950/60 dark:text-amber-300 dark:border-amber-800',
    }
  }
  if (key === 'INFO') {
    return {
      code: 'INFO',
      label: 'INFO',
      badgeClass: 'bg-slate-100 text-slate-700 border-slate-200 dark:bg-slate-800 dark:text-slate-300 dark:border-slate-700',
    }
  }
  return {
    code: 'NONE',
    label: 'Tidak ada prioritas',
    badgeClass: 'bg-slate-100 text-slate-600 border-slate-200 dark:bg-slate-800 dark:text-slate-400 dark:border-slate-700',
  }
}

export function normalizeSummaryPayload(raw) {
  if (!isPlainObject(raw) || raw.success !== true || !isPlainObject(raw.data) || !isPlainObject(raw.meta)) {
    return { ok: false, error: 'Format respons ringkasan monitoring tidak valid atau rusak.' }
  }
  const meta = raw.meta
  const data = raw.data
  const dims = isPlainObject(data.dimensions) ? data.dimensions : {}
  const dataQuality = normalizeMonitoringDataQuality(meta.dataQuality)
  const rawOverall = sanitizeDisplayStatus(data.overallStatus)

  const topImpactRaw = isPlainObject(data.topImpact) ? data.topImpact : null
  const topImpact = topImpactRaw
    ? {
        priority: getPriorityMeta(topImpactRaw.priority),
        summary: sanitizeDisplayText(topImpactRaw.summary, 'Belum diketahui', 300),
        sinceText: formatBackupTimestampWib(topImpactRaw.sinceUtc ?? null),
        pic: sanitizeDisplayText(topImpactRaw.pic, 'Belum ditetapkan', 80),
        firstAction: sanitizeDisplayText(topImpactRaw.firstAction, 'Tinjau bukti sistem berdasarkan prosedur operasional.', 250),
        runbookRef: typeof topImpactRaw.runbookRef === 'string' && /^RUNBOOK-[A-Z0-9-]{2,40}$/.test(topImpactRaw.runbookRef.trim())
          ? topImpactRaw.runbookRef.trim()
          : null,
      }
    : null

  const servicesDim = isPlainObject(dims.services) ? dims.services : null
  const backupDp = isPlainObject(dims.dataProtection) ? dims.dataProtection : null
  const releaseDim = isPlainObject(dims.releaseIdentity) ? dims.releaseIdentity : null
  const externalProbeDim = isPlainObject(dims.externalProbe) ? dims.externalProbe : null
  const storageDim = isPlainObject(dims.storage) ? dims.storage : null
  const sourceMeta = classifySourceState(meta.sourceState)
  const historyMeta = classifySourceState(meta.historyState)
  const requiredDimsPresent = Boolean(servicesDim && backupDp && releaseDim)

  const rawSources = Array.isArray(meta.dataQuality?.sources) ? meta.dataQuality.sources : []
  const hostSource = rawSources.find((s) => s && s.sourceId === 'windows-host-collector')
  const collectorErrs = Array.isArray(meta.dataQuality?.collectorErrors) ? meta.dataQuality.collectorErrors : []
  const hostSourceStatus = hostSource ? sanitizeDisplayStatus(hostSource.status) : null
  const hostEvidenceDegraded =
    sourceMeta.isDegraded
    || collectorErrs.some((c) => typeof c === 'string' && c.startsWith('HOST_SNAPSHOT_'))
    || (hostSourceStatus !== null && hostSourceStatus !== 'HEALTHY')
  const rawDpStatus = backupDp ? sanitizeDisplayStatus(backupDp.status) : 'UNKNOWN'
  const hostFallbackStatus =
    hostSourceStatus === 'STALE' || rawDpStatus === 'STALE'
      ? 'STALE'
      : 'UNKNOWN'

  const backupView = resolveBackupDashboardView({
    legacyStatus: null,
    monitoringDataProtection: backupDp,
    monitoringDataQuality: meta.dataQuality ?? null,
    monitoringState: sourceMeta.isHealthy ? 'OK' : sourceMeta.code,
    monitoringOverallStatus: rawOverall,
    historicalOnlyStatus: hostEvidenceDegraded ? hostFallbackStatus : null,
    history: [],
    loadError: null,
  })

  const servicesStatus = servicesDim ? sanitizeDisplayStatus(servicesDim.status) : 'UNKNOWN'
  const releaseStatus = releaseDim ? sanitizeDisplayStatus(releaseDim.status) : 'UNKNOWN'
  const externalProbeStatus = externalProbeDim ? sanitizeDisplayStatus(externalProbeDim.status) : null
  const rawPriority = typeof data.priority === 'string' ? data.priority.trim().toUpperCase() : ''
  const migratorCritical = Array.isArray(servicesDim?.oneShotJobs)
    && servicesDim.oneShotJobs.some((job) => {
      if (!isPlainObject(job)) return false
      const st = typeof job.status === 'string' ? job.status.trim().toUpperCase() : ''
      const ec = typeof job.exitCode === 'number' && Number.isInteger(job.exitCode) ? job.exitCode : null
      return st === 'FAILED' || (ec !== null && ec !== 0)
    })

  const hasCriticalConflict =
    rawOverall === 'CRITICAL'
    || rawPriority === 'P1'
    || topImpact?.priority?.code === 'P1'
    || externalProbeStatus === 'CRITICAL'
    || (!hostEvidenceDegraded && (
      backupView.overallCode === 'CRITICAL'
      || servicesStatus === 'CRITICAL'
      || migratorCritical
      || releaseStatus === 'CRITICAL'
    ))

  const hasP2Conflict =
    rawPriority === 'P2'
    || topImpact?.priority?.code === 'P2'

  // Strict consistency without duplicating backend PR-1 policy engine:
  // 1) Never downgrade any proven CRITICAL/P1 signal.
  // 2) Never claim HEALTHY when P2 is active, dimensions are missing, degraded, conflicting, or source/dataQuality is non-OK.
  let effectiveOverall = rawOverall
  let overallReason = sanitizeDisplayText(data.overallReason, 'Belum diketahui', 300)
  let consistencyNote = ''

  if (hasCriticalConflict) {
    effectiveOverall = 'CRITICAL'
    if (rawOverall !== 'CRITICAL') {
      consistencyNote = 'Terdapat konflik antar dimensi: kondisi CRITICAL/P1 terdeteksi dan tetap dipertahankan.'
      overallReason = consistencyNote
    }
  } else if (rawOverall === 'HEALTHY') {
    if (hasP2Conflict) {
      effectiveOverall = 'ACTION_REQUIRED'
      consistencyNote = 'Terdapat konflik status: prioritas P2 aktif sehingga status tidak dapat dinyatakan sehat.'
      overallReason = consistencyNote
    } else if (!requiredDimsPresent) {
      effectiveOverall = 'UNKNOWN'
      consistencyNote = 'Dimensi wajib (layanan, perlindungan data, atau rilis) belum lengkap sehingga status tidak dapat dinyatakan sehat.'
      overallReason = consistencyNote
    } else if (sourceMeta.isDegraded) {
      effectiveOverall = sourceMeta.code === 'TIMEOUT' ? 'STALE' : 'UNKNOWN'
      consistencyNote = sourceMeta.message
      overallReason = consistencyNote
    } else if (dataQuality.overall !== 'HEALTHY') {
      effectiveOverall = dataQuality.overall === 'STALE' ? 'STALE' : dataQuality.overall === 'PARTIAL' ? 'WARNING' : 'UNKNOWN'
      consistencyNote = dataQuality.warningText || 'Kualitas data monitoring belum sehat.'
      overallReason = consistencyNote
    } else if (backupView.overallCode !== 'HEALTHY') {
      effectiveOverall = backupView.overallCode === 'STALE'
        ? 'STALE'
        : backupView.overallCode === 'WARNING' || backupView.overallCode === 'ACTION_REQUIRED'
          ? 'WARNING'
          : 'UNKNOWN'
      consistencyNote = backupView.overallReason || 'Bukti perlindungan data belum memenuhi syarat sehat.'
      overallReason = consistencyNote
    } else if (externalProbeStatus && externalProbeStatus !== 'HEALTHY') {
      effectiveOverall = externalProbeStatus === 'STALE'
        ? 'STALE'
        : externalProbeStatus === 'WARNING'
          ? 'WARNING'
          : 'UNKNOWN'
      consistencyNote = sanitizeDisplayText(externalProbeDim?.reason, 'Bukti probe eksternal independen belum sehat.', 250)
      overallReason = consistencyNote
    } else if (servicesStatus !== 'HEALTHY' || releaseStatus !== 'HEALTHY') {
      const nonHealthy = [servicesStatus, releaseStatus].filter((s) => s !== 'HEALTHY')
      if (nonHealthy.includes('WARNING') || nonHealthy.includes('ACTION_REQUIRED') || nonHealthy.includes('DEGRADED')) {
        effectiveOverall = 'WARNING'
      } else if (nonHealthy.includes('STALE')) {
        effectiveOverall = 'STALE'
      } else {
        effectiveOverall = 'UNKNOWN'
      }
      consistencyNote = 'Sebagian dimensi (layanan atau rilis) belum berstatus sehat.'
      overallReason = consistencyNote
    }
  }

  return {
    ok: true,
    value: {
      generatedAtText: formatBackupTimestampWib(meta.generatedAtUtc ?? null),
      snapshotFetchedAtText: formatBackupTimestampWib(meta.snapshotFetchedAtUtc ?? null),
      sourceState: sourceMeta.code,
      sourceMeta,
      historyState: historyMeta.code,
      historyMeta,
      cached: meta.cached === true,
      readOnly: meta.readOnly !== false,
      requiredDimsPresent,
      consistencyNote,
      dataQuality: {
        ...dataQuality,
        meta: getStatusMeta(dataQuality.overall),
      },
      overallStatus: effectiveOverall,
      overallMeta: getStatusMeta(effectiveOverall),
      overallReason,
      priority: getPriorityMeta(data.priority),
      topImpact,
      services: servicesDim,
      dataProtection: backupDp,
      backupView,
      externalProbe: externalProbeDim
        ? {
            status: externalProbeStatus,
            statusMeta: getStatusMeta(externalProbeStatus),
            observerPerspective: sanitizeDisplayText(externalProbeDim.observerPerspective, 'UNCONFIGURED', 32),
            httpStatus: isFiniteNonNeg(externalProbeDim.httpStatus) ? externalProbeDim.httpStatus : null,
            latencyMs: isFiniteNonNeg(externalProbeDim.latencyMs) ? externalProbeDim.latencyMs : null,
            measuredAtText: formatBackupTimestampWib(externalProbeDim.measuredAtUtc ?? null),
            reason: sanitizeDisplayText(externalProbeDim.reason, 'Status probe eksternal belum diketahui.', 220),
          }
        : null,
      storage: storageDim
        ? {
            status: storageDim.status === 'KNOWN' ? 'KNOWN' : 'UNKNOWN',
            freePercent: isFiniteNonNeg(storageDim.freePercent) ? storageDim.freePercent : null,
            freeBytes: isFiniteNonNeg(storageDim.freeBytes) ? storageDim.freeBytes : null,
          }
        : null,
      releaseIdentity: releaseDim,
    },
  }
}

export function buildServiceRows(servicesDim) {
  if (!isPlainObject(servicesDim)) {
    return {
      statusMeta: getStatusMeta('UNKNOWN'),
      coreSummaryText: 'Belum diketahui',
      coreRows: ['Backend', 'Frontend', 'PostgreSQL', 'Nginx'].map((name) => ({
        name,
        statusMeta: getStatusMeta('UNKNOWN'),
        detail: 'Detail layanan individual belum tersedia pada sumber monitoring.',
      })),
      migratorRows: [],
      uploadReadiness: {
        statusMeta: getStatusMeta('UNKNOWN'),
        writableText: 'Belum diketahui',
        measuredAtText: 'Belum diketahui',
        validUntilText: 'Belum diketahui',
      },
      latency: {
        trafficState: 'UNKNOWN',
        label: 'Belum diketahui',
        valueText: 'Belum diketahui',
        businessRequestCountText: 'Belum diketahui',
        probeRequestCountText: 'Belum diketahui',
      },
      maintenanceActive: false,
    }
  }

  const running = servicesDim.coreServicesRunning?.value
  const healthy = servicesDim.coreServicesHealthy?.value
  const total = servicesDim.coreServicesRunning?.total
  const hasCoreCounts = isFiniteNonNeg(running) && isFiniteNonNeg(total) && total > 0
  const hasHealthyCount = isFiniteNonNeg(healthy) && isFiniteNonNeg(total) && total > 0
  const coreSummaryText = hasCoreCounts
    ? hasHealthyCount
      ? `${running} dari ${total} berjalan · ${healthy} terverifikasi sehat`
      : `${running} dari ${total} layanan inti aktif`
    : 'Belum diketahui'
  const servicesStatusMeta = getStatusMeta(servicesDim.status)

  const rawDetails = Array.isArray(servicesDim.serviceDetails) ? servicesDim.serviceDetails.filter(isPlainObject) : []
  const coreRows = ['Backend', 'Frontend', 'PostgreSQL', 'Nginx'].map((name) => {
    const match = rawDetails.find((d) => typeof d.name === 'string' && d.name.trim().toLowerCase() === name.toLowerCase())
    if (match) {
      const stateLabel = sanitizeDisplayText(match.state, 'UNKNOWN', 24)
      const healthLabel = sanitizeDisplayText(match.health, 'UNKNOWN', 24)
      return {
        name,
        statusMeta: getStatusMeta(match.status),
        detail: healthLabel === 'NONE' && stateLabel === 'RUNNING'
          ? 'Berjalan tanpa health check (belum terverifikasi sehat).'
          : `Status container: ${stateLabel} · Health check: ${healthLabel}.`,
      }
    }
    return {
      name,
      statusMeta: getStatusMeta('UNKNOWN'),
      detail: hasCoreCounts
        ? `Rincian per-layanan belum tersedia (agregat aktif: ${running}/${total}). Tidak membaca Docker langsung.`
        : 'Detail layanan individual belum tersedia pada sumber monitoring.',
    }
  })

  const rawJobs = Array.isArray(servicesDim.oneShotJobs) ? servicesDim.oneShotJobs : []
  const migratorRows = rawJobs.filter(isPlainObject).map((job) => {
    const jobStatus = typeof job.status === 'string' ? job.status.trim().toUpperCase() : 'UNKNOWN'
    const exitCode = typeof job.exitCode === 'number' && Number.isInteger(job.exitCode) ? job.exitCode : null
    let statusCode = 'UNKNOWN'
    let label = 'Belum diketahui'
    if (jobStatus === 'FAILED' || (exitCode !== null && exitCode !== 0)) {
      statusCode = 'CRITICAL'
      label = jobStatus === 'RUNNING'
        ? `Gagal saat berjalan (exit code ${exitCode})`
        : `Gagal (exit code ${exitCode ?? 'tidak diketahui'})`
    } else if (jobStatus === 'RUNNING') {
      statusCode = 'WARNING'
      label = 'Sedang berjalan'
    } else if (jobStatus === 'COMPLETED' && exitCode === 0) {
      statusCode = 'HEALTHY'
      label = 'Normal (Selesai, exit code 0)'
    }
    return {
      logicalId: sanitizeDisplayText(job.logicalId, 'migrator', 80),
      statusMeta: getStatusMeta(statusCode),
      label,
      exitCodeText: exitCode !== null ? String(exitCode) : 'Belum diketahui',
    }
  })

  const up = isPlainObject(servicesDim.uploadReadinessEvidence) ? servicesDim.uploadReadinessEvidence : null
  const uploadReadiness = {
    statusMeta: getStatusMeta(up?.status ?? 'UNKNOWN'),
    writableText: up?.writable === true ? 'Dapat ditulis' : up?.writable === false ? 'Tidak dapat ditulis' : 'Belum diketahui',
    measuredAtText: formatBackupTimestampWib(up?.measuredAtUtc ?? null),
    validUntilText: formatBackupTimestampWib(up?.validUntilUtc ?? null),
  }

  const lat = isPlainObject(servicesDim.apiLatencyP95) ? servicesDim.apiLatencyP95 : null
  const trafficState = typeof lat?.trafficState === 'string' ? lat.trafficState : 'UNKNOWN'
  const latency = {
    trafficState,
    label: trafficState === 'NO_TRAFFIC'
      ? 'Tidak ada trafik'
      : sanitizeDisplayText(lat?.label, 'Belum diketahui', 60),
    valueText: trafficState === 'NO_TRAFFIC'
      ? 'Tidak ada trafik bisnis'
      : isFiniteNonNeg(lat?.value)
        ? `${lat.value} ms`
        : 'Belum diketahui',
    businessRequestCountText: isFiniteNonNeg(lat?.businessRequestCount) ? String(lat.businessRequestCount) : 'Belum diketahui',
    probeRequestCountText: isFiniteNonNeg(lat?.probeRequestCount) ? String(lat.probeRequestCount) : 'Belum diketahui',
    sampleNote: lat?.p95Sampled === true && isFiniteNonNeg(lat?.latencySampleCount)
      ? `P95 dihitung dari ${lat.latencySampleCount} sampel terbaru (memori terbatas).`
      : null,
  }

  return {
    statusMeta: servicesStatusMeta,
    coreSummaryText,
    coreRows,
    migratorRows,
    uploadReadiness,
    latency,
    maintenanceActive: servicesDim.maintenanceActive === true,
  }
}

export function buildReleaseView(releaseDim, summaryValue) {
  const rel = isPlainObject(releaseDim) ? releaseDim : null
  const shaRe = /^[a-f0-9]{40}$/i
  const pointerSha = typeof rel?.activePointerSha === 'string' && shaRe.test(rel.activePointerSha.trim())
    ? rel.activePointerSha.trim().toLowerCase()
    : null
  const manifestSha = typeof rel?.releaseManifestSha === 'string' && shaRe.test(rel.releaseManifestSha.trim())
    ? rel.releaseManifestSha.trim().toLowerCase()
    : null
  const match = rel?.runningDigestMatch === 'MATCH' || rel?.runningDigestMatch === 'MISMATCH'
    ? rel.runningDigestMatch
    : 'UNKNOWN'

  return {
    appVersionText: 'Belum tersedia dari sumber monitoring (tidak memakai versi statis)',
    activePointerSha: pointerSha,
    releaseManifestSha: manifestSha,
    runningDigestMatch: match,
    runningDigestLabel: match === 'MATCH' ? 'Cocok' : match === 'MISMATCH' ? 'Tidak cocok' : 'Belum diketahui',
    runningDigestMeta: getStatusMeta(match === 'MATCH' ? 'VERIFIED' : match === 'MISMATCH' ? 'WARNING' : 'UNKNOWN'),
    statusMeta: getStatusMeta(rel?.status ?? 'UNKNOWN'),
    measuredAtText: summaryValue?.snapshotFetchedAtText || summaryValue?.generatedAtText || 'Belum diketahui',
    backupManifestVersionIgnored: rel?.backupManifestVersionIgnored === true,
  }
}

export function normalizeTrendsPayload(raw) {
  if (!isPlainObject(raw) || raw.success !== true || !isPlainObject(raw.data) || !Array.isArray(raw.data.series)) {
    return { ok: false, error: 'Format respons data tren tidak valid atau rusak.' }
  }
  const meta = isPlainObject(raw.meta) ? raw.meta : {}
  const sourceMeta = classifySourceState(meta.sourceState)
  const series = []
  let invalidSeriesCount = 0
  let invalidPointCount = 0

  for (const s of raw.data.series) {
    if (!isPlainObject(s) || !Array.isArray(s.points)) {
      invalidSeriesCount += 1
      continue
    }
    const points = []
    for (const pt of s.points) {
      if (!isPlainObject(pt) || typeof pt.measuredAtUtc !== 'string') {
        invalidPointCount += 1
        continue
      }
      const ms = new Date(pt.measuredAtUtc).getTime()
      if (!Number.isFinite(ms)) {
        invalidPointCount += 1
        continue
      }
      const noTraffic = pt.trafficState === 'NO_TRAFFIC' || pt.sampleCount === 0
      const value = !noTraffic && isFiniteNonNeg(pt.value) ? pt.value : null
      points.push({
        ms,
        measuredAtUtc: pt.measuredAtUtc,
        labelWib: formatBackupTimestampWib(pt.measuredAtUtc),
        value,
        trafficState: noTraffic ? 'NO_TRAFFIC' : (pt.trafficState || 'UNKNOWN'),
        note: pt.note ? sanitizeDisplayText(pt.note, '', 160) : null,
      })
    }
    points.sort((a, b) => a.ms - b.ms)
    series.push({
      logicalId: sanitizeDisplayText(s.logicalId, 'series', 80),
      label: sanitizeDisplayText(s.label, 'Indikator', 120),
      unit: sanitizeDisplayText(s.unit, '', 20),
      sourceId: sanitizeDisplayText(s.sourceId, 'unknown', 80),
      points,
    })
  }

  return {
    ok: true,
    value: {
      requestedRange: sanitizeDisplayText(meta.requestedRange, '24h', 10),
      availableFromText: formatBackupTimestampWib(meta.availableFromUtc ?? null),
      availableToText: formatBackupTimestampWib(meta.availableToUtc ?? null),
      sourceState: sourceMeta.code,
      sourceMeta,
      isPartial: (invalidSeriesCount > 0 || invalidPointCount > 0) || (sourceMeta.isDegraded && series.length > 0),
      probeTrafficExcluded: meta.probeTrafficExcluded !== false,
      invalidSeriesCount,
      invalidPointCount,
      series,
    },
  }
}

/**
 * Generates disjoint SVG polyline segments so NO_TRAFFIC (null) gaps are never fabricated.
 */
export function buildSvgTrendSegments(points, width = 600, height = 140, pad = 16) {
  if (!Array.isArray(points) || points.length === 0) {
    return { segments: [], dots: [], minVal: null, maxVal: null, hasNumericData: false }
  }
  const numeric = points.filter((p) => typeof p.value === 'number' && Number.isFinite(p.value))
  if (numeric.length === 0) {
    return { segments: [], dots: [], minVal: null, maxVal: null, hasNumericData: false }
  }
  const minMs = points[0].ms
  const maxMs = points[points.length - 1].ms
  const msSpan = Math.max(1, maxMs - minMs)

  const values = numeric.map((p) => p.value)
  const minVal = Math.min(...values)
  const maxVal = Math.max(...values)
  const valSpan = Math.max(1, maxVal - minVal)

  const xOf = (ms) => pad + ((ms - minMs) / msSpan) * (width - pad * 2)
  const yOf = (val) => height - pad - ((val - minVal) / valSpan) * (height - pad * 2)

  const segments = []
  let current = []
  const dots = []

  for (const pt of points) {
    if (typeof pt.value === 'number' && Number.isFinite(pt.value)) {
      const x = Number(xOf(pt.ms).toFixed(1))
      const y = Number(yOf(pt.value).toFixed(1))
      current.push(`${x},${y}`)
      dots.push({ x, y, value: pt.value, labelWib: pt.labelWib })
    } else if (current.length > 0) {
      if (current.length >= 2) segments.push(current.join(' '))
      current = []
    }
  }
  if (current.length >= 2) segments.push(current.join(' '))

  return { segments, dots, minVal, maxVal, hasNumericData: true }
}

export function formatEventTiming(timing) {
  if (isPlainObject(timing) && timing.known === true && isFiniteNonNeg(timing.value)) {
    return `${timing.value} detik`
  }
  return 'Belum diketahui'
}

export function normalizeEventsPayload(raw) {
  if (!isPlainObject(raw) || raw.success !== true || !isPlainObject(raw.data) || !Array.isArray(raw.data.items)) {
    return { ok: false, error: 'Format respons daftar kejadian tidak valid atau rusak.' }
  }
  const meta = isPlainObject(raw.meta) ? raw.meta : {}
  const sourceMeta = classifySourceState(meta.sourceState)
  const pg = isPlainObject(meta.pagination) ? meta.pagination : {}
  const page = Number.isInteger(pg.page) && pg.page >= 1 ? pg.page : 1
  const limit = Number.isInteger(pg.limit) && pg.limit >= 1 ? pg.limit : 20
  const totalItems = Number.isInteger(pg.totalItems) && pg.totalItems >= 0 ? pg.totalItems : 0
  const totalPages = Number.isInteger(pg.totalPages) && pg.totalPages >= 0 ? pg.totalPages : 0

  let rejectedCount = 0
  const items = []
  for (const item of raw.data.items) {
    if (!isPlainObject(item) || typeof item.eventId !== 'string' || !item.eventId.trim()) {
      rejectedCount += 1
      continue
    }
    const state = item.state === 'OPEN' || item.state === 'RESOLVED' ? item.state : 'UNKNOWN'
    items.push({
      eventId: sanitizeDisplayText(item.eventId, 'UNKNOWN', 80),
      priorityMeta: getPriorityMeta(item.priority),
      state,
      stateMeta: getStatusMeta(state === 'OPEN' ? 'WARNING' : state === 'RESOLVED' ? 'VERIFIED' : 'UNKNOWN'),
      stateLabel: state === 'OPEN' ? 'Terbuka (OPEN)' : state === 'RESOLVED' ? 'Selesai (RESOLVED)' : 'Belum diketahui',
      reason: sanitizeDisplayText(item.reason, 'Keterangan tidak tersedia.', 300),
      incidentStartedText: formatBackupTimestampWib(item.incidentStartedAtUtc ?? null),
      firstDetectedText: formatBackupTimestampWib(item.firstDetectedAtUtc ?? item.detectedAtUtc ?? null),
      detectionDelayText: formatEventTiming(item.detectionDelaySec),
      officerResponseText: formatEventTiming(item.officerResponseSec),
      pic: sanitizeDisplayText(item.pic, 'Belum ditetapkan', 80),
      firstAction: sanitizeDisplayText(item.firstAction, 'Tinjau kondisi sistem.', 250),
      runbookRef: typeof item.runbookRef === 'string' && /^RUNBOOK-[A-Z0-9-]{2,40}$/.test(item.runbookRef.trim())
        ? item.runbookRef.trim()
        : null,
    })
  }

  return {
    ok: true,
    value: {
      sourceState: sourceMeta.code,
      sourceMeta,
      isPartial: rejectedCount > 0 || (sourceMeta.isDegraded && items.length > 0),
      pagination: { page, limit, totalItems, totalPages },
      rejectedCount,
      items,
      actionsDeferred: Array.isArray(meta.actionsDeferred) ? meta.actionsDeferred : ['ACKNOWLEDGE', 'RESOLVE'],
    },
  }
}
