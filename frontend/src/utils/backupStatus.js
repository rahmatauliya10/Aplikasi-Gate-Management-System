import { formatPlantDateTime } from './displayTime'

export const OFFICIAL_RPO_HOURS = 6
export const OFFICIAL_RPO_MS = OFFICIAL_RPO_HOURS * 60 * 60 * 1000

const STATUS_META_MAP = {
  VERIFIED: {
    code: 'VERIFIED',
    label: 'Terverifikasi',
    icon: 'check_circle',
    tone: 'emerald',
    badgeClass: 'bg-emerald-100 text-emerald-800 border-emerald-200 dark:bg-emerald-950/60 dark:text-emerald-300 dark:border-emerald-800',
    solidBadgeClass: 'bg-emerald-600 text-white',
    textClass: 'text-emerald-700 dark:text-emerald-400',
    bannerClass: 'bg-emerald-50/80 dark:bg-emerald-950/30 border-emerald-200 dark:border-emerald-800 text-emerald-900 dark:text-emerald-100',
    dotClass: 'bg-emerald-500',
  },
  HEALTHY: {
    code: 'HEALTHY',
    label: 'Sehat',
    icon: 'verified_user',
    tone: 'emerald',
    badgeClass: 'bg-emerald-100 text-emerald-800 border-emerald-200 dark:bg-emerald-950/60 dark:text-emerald-300 dark:border-emerald-800',
    solidBadgeClass: 'bg-emerald-600 text-white',
    textClass: 'text-emerald-700 dark:text-emerald-400',
    bannerClass: 'bg-emerald-50/80 dark:bg-emerald-950/30 border-emerald-200 dark:border-emerald-800 text-emerald-900 dark:text-emerald-100',
    dotClass: 'bg-emerald-500',
  },
  PROVEN: {
    code: 'PROVEN',
    label: 'Terbukti',
    icon: 'verified',
    tone: 'emerald',
    badgeClass: 'bg-emerald-100 text-emerald-800 border-emerald-200 dark:bg-emerald-950/60 dark:text-emerald-300 dark:border-emerald-800',
    solidBadgeClass: 'bg-emerald-600 text-white',
    textClass: 'text-emerald-700 dark:text-emerald-400',
    bannerClass: 'bg-emerald-50/80 dark:bg-emerald-950/30 border-emerald-200 dark:border-emerald-800 text-emerald-900 dark:text-emerald-100',
    dotClass: 'bg-emerald-500',
  },
  PASSED: {
    code: 'PASSED',
    label: 'Lulus',
    icon: 'check_circle',
    tone: 'emerald',
    badgeClass: 'bg-emerald-100 text-emerald-800 border-emerald-200 dark:bg-emerald-950/60 dark:text-emerald-300 dark:border-emerald-800',
    solidBadgeClass: 'bg-emerald-600 text-white',
    textClass: 'text-emerald-700 dark:text-emerald-400',
    bannerClass: 'bg-emerald-50/80 dark:bg-emerald-950/30 border-emerald-200 dark:border-emerald-800 text-emerald-900 dark:text-emerald-100',
    dotClass: 'bg-emerald-500',
  },
  PROTECTED: {
    code: 'PROTECTED',
    label: 'Terlindungi (Legacy)',
    icon: 'verified_user',
    tone: 'emerald',
    badgeClass: 'bg-emerald-100 text-emerald-800 border-emerald-200 dark:bg-emerald-950/60 dark:text-emerald-300 dark:border-emerald-800',
    solidBadgeClass: 'bg-emerald-600 text-white',
    textClass: 'text-emerald-700 dark:text-emerald-400',
    bannerClass: 'bg-emerald-50/80 dark:bg-emerald-950/30 border-emerald-200 dark:border-emerald-800 text-emerald-900 dark:text-emerald-100',
    dotClass: 'bg-emerald-500',
  },
  WARNING: {
    code: 'WARNING',
    label: 'Perlu perhatian',
    icon: 'warning',
    tone: 'amber',
    badgeClass: 'bg-amber-100 text-amber-800 border-amber-200 dark:bg-amber-950/60 dark:text-amber-300 dark:border-amber-800',
    solidBadgeClass: 'bg-amber-600 text-white',
    textClass: 'text-amber-700 dark:text-amber-400',
    bannerClass: 'bg-amber-50/80 dark:bg-amber-950/30 border-amber-200 dark:border-amber-800 text-amber-900 dark:text-amber-100',
    dotClass: 'bg-amber-500',
  },
  ACTION_REQUIRED: {
    code: 'ACTION_REQUIRED',
    label: 'Perlu tindakan',
    icon: 'warning',
    tone: 'amber',
    badgeClass: 'bg-amber-100 text-amber-800 border-amber-200 dark:bg-amber-950/60 dark:text-amber-300 dark:border-amber-800',
    solidBadgeClass: 'bg-amber-600 text-white',
    textClass: 'text-amber-700 dark:text-amber-400',
    bannerClass: 'bg-amber-50/80 dark:bg-amber-950/30 border-amber-200 dark:border-amber-800 text-amber-900 dark:text-amber-100',
    dotClass: 'bg-amber-500',
  },
  DEGRADED: {
    code: 'DEGRADED',
    label: 'Perlu perhatian',
    icon: 'warning',
    tone: 'amber',
    badgeClass: 'bg-amber-100 text-amber-800 border-amber-200 dark:bg-amber-950/60 dark:text-amber-300 dark:border-amber-800',
    solidBadgeClass: 'bg-amber-600 text-white',
    textClass: 'text-amber-700 dark:text-amber-400',
    bannerClass: 'bg-amber-50/80 dark:bg-amber-950/30 border-amber-200 dark:border-amber-800 text-amber-900 dark:text-amber-100',
    dotClass: 'bg-amber-500',
  },
  PENDING: {
    code: 'PENDING',
    label: 'Menunggu verifikasi',
    icon: 'schedule',
    tone: 'amber',
    badgeClass: 'bg-amber-100 text-amber-800 border-amber-200 dark:bg-amber-950/60 dark:text-amber-300 dark:border-amber-800',
    solidBadgeClass: 'bg-amber-600 text-white',
    textClass: 'text-amber-700 dark:text-amber-400',
    bannerClass: 'bg-amber-50/80 dark:bg-amber-950/30 border-amber-200 dark:border-amber-800 text-amber-900 dark:text-amber-100',
    dotClass: 'bg-amber-500',
  },
  NOT_PROVEN: {
    code: 'NOT_PROVEN',
    label: 'Belum terbukti',
    icon: 'help_outline',
    tone: 'amber',
    badgeClass: 'bg-amber-100 text-amber-800 border-amber-200 dark:bg-amber-950/60 dark:text-amber-300 dark:border-amber-800',
    solidBadgeClass: 'bg-amber-600 text-white',
    textClass: 'text-amber-700 dark:text-amber-400',
    bannerClass: 'bg-amber-50/80 dark:bg-amber-950/30 border-amber-200 dark:border-amber-800 text-amber-900 dark:text-amber-100',
    dotClass: 'bg-amber-500',
  },
  FAILED: {
    code: 'FAILED',
    label: 'Gagal',
    icon: 'cancel',
    tone: 'rose',
    badgeClass: 'bg-rose-100 text-rose-800 border-rose-200 dark:bg-rose-950/60 dark:text-rose-300 dark:border-rose-800',
    solidBadgeClass: 'bg-rose-600 text-white',
    textClass: 'text-rose-700 dark:text-rose-400',
    bannerClass: 'bg-rose-50/80 dark:bg-rose-950/30 border-rose-200 dark:border-rose-800 text-rose-900 dark:text-rose-100',
    dotClass: 'bg-rose-500',
  },
  CRITICAL: {
    code: 'CRITICAL',
    label: 'Kritis',
    icon: 'gpp_bad',
    tone: 'rose',
    badgeClass: 'bg-rose-100 text-rose-800 border-rose-200 dark:bg-rose-950/60 dark:text-rose-300 dark:border-rose-800',
    solidBadgeClass: 'bg-rose-600 text-white',
    textClass: 'text-rose-700 dark:text-rose-400',
    bannerClass: 'bg-rose-50/80 dark:bg-rose-950/30 border-rose-200 dark:border-rose-800 text-rose-900 dark:text-rose-100',
    dotClass: 'bg-rose-500',
  },
  STALE: {
    code: 'STALE',
    label: 'Data kedaluwarsa',
    icon: 'history_toggle_off',
    tone: 'orange',
    badgeClass: 'bg-orange-100 text-orange-800 border-orange-200 dark:bg-orange-950/60 dark:text-orange-300 dark:border-orange-800',
    solidBadgeClass: 'bg-orange-600 text-white',
    textClass: 'text-orange-700 dark:text-orange-400',
    bannerClass: 'bg-orange-50/80 dark:bg-orange-950/30 border-orange-200 dark:border-orange-800 text-orange-900 dark:text-orange-100',
    dotClass: 'bg-orange-500',
  },
  NONE: {
    code: 'NONE',
    label: 'Belum tersedia',
    icon: 'remove_circle_outline',
    tone: 'slate',
    badgeClass: 'bg-slate-100 text-slate-700 border-slate-200 dark:bg-slate-800 dark:text-slate-300 dark:border-slate-700',
    solidBadgeClass: 'bg-slate-600 text-white',
    textClass: 'text-slate-600 dark:text-slate-400',
    bannerClass: 'bg-slate-50 dark:bg-slate-800/60 border-slate-200 dark:border-slate-700 text-slate-900 dark:text-slate-100',
    dotClass: 'bg-slate-400',
  },
  UNKNOWN: {
    code: 'UNKNOWN',
    label: 'Belum diketahui',
    icon: 'help_outline',
    tone: 'slate',
    badgeClass: 'bg-slate-100 text-slate-700 border-slate-200 dark:bg-slate-800 dark:text-slate-300 dark:border-slate-700',
    solidBadgeClass: 'bg-slate-600 text-white',
    textClass: 'text-slate-600 dark:text-slate-400',
    bannerClass: 'bg-slate-50 dark:bg-slate-800/60 border-slate-200 dark:border-slate-700 text-slate-900 dark:text-slate-100',
    dotClass: 'bg-slate-400',
  },
}

const BACKUP_TYPE_LABELS = {
  AUTOMATIC_6HR: 'Otomatis (Target 6 jam)',
  MANUAL_EXPLICIT: 'Manual',
  MANUAL_PRE_UPDATE: 'Manual Pra-Update',
  AUTO_PRE_RESTORE: 'Otomatis Pra-Restore',
}

export function sanitizeDisplayStatus(raw) {
  if (typeof raw !== 'string') return 'UNKNOWN'
  const normalized = raw.trim().toUpperCase()
  return Object.prototype.hasOwnProperty.call(STATUS_META_MAP, normalized)
    ? normalized
    : 'UNKNOWN'
}

export function getStatusMeta(rawStatus) {
  const key = sanitizeDisplayStatus(rawStatus)
  return STATUS_META_MAP[key]
}

export function getBackupTypeLabel(type) {
  if (typeof type !== 'string') return 'Belum diketahui'
  const key = type.trim().toUpperCase()
  return BACKUP_TYPE_LABELS[key] || 'Belum diketahui'
}

export function createEmptyBackupStatus() {
  return {
    status: 'UNKNOWN',
    targetRpoHours: OFFICIAL_RPO_HOURS,
    lastBackupAgeHours: null,
    lastBackupTimestamp: null,
    localBackupStatus: 'UNKNOWN',
    offsiteBackupStatus: 'UNKNOWN',
    lastRestoreTestDate: null,
    lastRestoreTestStatus: 'UNKNOWN',
    storageFreeBytes: null,
    storagePercent: null,
    storageStatus: 'UNKNOWN',
  }
}

export function formatBackupAgeHours(value) {
  if (value === null || value === undefined) {
    return { text: 'Belum diketahui', valid: false, isZero: false, reason: 'UNKNOWN' }
  }
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0) {
    return { text: 'Data tidak valid', valid: false, isZero: false, reason: 'INVALID' }
  }
  if (value === 0) {
    return { text: '0.0 jam / Baru saja', valid: true, isZero: true, reason: null }
  }
  return { text: `${value.toFixed(1)} jam`, valid: true, isZero: false, reason: null }
}

export function formatBackupAgeFromMs(ageMs) {
  if (ageMs === null || ageMs === undefined) {
    return { text: 'Belum diketahui', valid: false, isZero: false, reason: 'UNKNOWN' }
  }
  if (typeof ageMs !== 'number' || !Number.isFinite(ageMs) || ageMs < 0) {
    return { text: 'Data tidak valid', valid: false, isZero: false, reason: 'INVALID' }
  }
  return formatBackupAgeHours(ageMs / (1000 * 60 * 60))
}

export function formatDurationMinutes(durationMs) {
  if (typeof durationMs !== 'number' || !Number.isFinite(durationMs) || durationMs < 0) {
    return 'Belum diketahui'
  }
  const minutes = durationMs / (1000 * 60)
  return minutes < 1 && minutes > 0
    ? '< 1 menit'
    : `${Math.round(minutes)} menit`
}

export function formatDurationSeconds(seconds) {
  if (typeof seconds !== 'number' || !Number.isFinite(seconds) || seconds < 0) {
    return 'Belum diketahui'
  }
  if (seconds < 60) {
    return `${Math.round(seconds)} detik`
  }
  const mins = Math.floor(seconds / 60)
  const rem = Math.round(seconds % 60)
  return rem > 0 ? `${mins} menit ${rem} detik` : `${mins} menit`
}

export function formatBackupTimestampWib(value) {
  if (value === null || value === undefined || value === '') {
    return 'Belum diketahui'
  }
  const formatted = formatPlantDateTime(value)
  return formatted === '-' ? 'Belum diketahui' : formatted
}

export function formatBackupBytes(bytes) {
  if (typeof bytes !== 'number' || !Number.isFinite(bytes) || bytes < 0) {
    return 'Belum diketahui'
  }
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`
  if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`
}

export function formatBackupRecordCount(recordCounts) {
  if (!recordCounts || typeof recordCounts !== 'object' || Array.isArray(recordCounts)) {
    return 'Belum diketahui'
  }
  const values = Object.values(recordCounts)
  if (values.length === 0) return 'Belum diketahui'
  let total = 0
  for (const val of values) {
    if (typeof val !== 'number' || !Number.isFinite(val) || val < 0) {
      return 'Belum diketahui'
    }
    total += val
  }
  return `${total.toLocaleString('id-ID')} entri`
}

export function getHistoryIntegrityLabel(item) {
  if (!item || typeof item !== 'object') {
    return { status: 'UNKNOWN', label: 'Belum diketahui' }
  }
  const hasChecksum = Boolean(
    item.checksums && typeof item.checksums.dump === 'string' && item.checksums.dump.trim().length > 0,
  )
  const hasSignature = Boolean(
    typeof item.signature === 'string' && item.signature.trim().length > 0,
  )
  if (hasChecksum && hasSignature) {
    // Presence of checksum/HMAC field does not equal backend-verified HMAC proof.
    return { status: 'PENDING', label: 'Checksum & HMAC tercatat (perlu verifikasi)' }
  }
  if (hasChecksum) {
    return { status: 'PENDING', label: 'Checksum tercatat (HMAC belum tersedia)' }
  }
  return { status: 'UNKNOWN', label: 'Belum diketahui' }
}

export function getHistoryFailureNote(item) {
  if (!item || typeof item !== 'object') return 'Data tidak valid'
  const local = sanitizeDisplayStatus(item.localStatus)
  const offsite = sanitizeDisplayStatus(item.offsiteStatus)
  if (local === 'FAILED') return 'Pembuatan backup lokal gagal.'
  if (offsite === 'FAILED') return 'Penyalinan ke NAS gagal.'
  if (offsite === 'PENDING') return 'Salinan NAS masih menunggu verifikasi.'
  if (local === 'UNKNOWN' || offsite === 'UNKNOWN') return 'Bukti status belum lengkap.'
  return '-'
}

export function buildManualBackupFeedback(manifest) {
  const idLabel = manifest && typeof manifest.backupId === 'string' && manifest.backupId.trim()
    ? ` ${manifest.backupId.trim()}`
    : ''
  const local = sanitizeDisplayStatus(manifest?.localStatus)
  const offsite = sanitizeDisplayStatus(manifest?.offsiteStatus)

  if (local === 'FAILED') {
    return {
      type: 'error',
      text: `Pembuatan backup${idLabel} gagal. Periksa log server dan kapasitas penyimpanan.`,
    }
  }
  if (local === 'VERIFIED' && offsite === 'VERIFIED') {
    return {
      type: 'success',
      text: `Backup${idLabel} berhasil dibuat secara lokal dan salinan NAS terverifikasi. Lokasi fisik independen tetap memerlukan bukti terpisah.`,
    }
  }
  if (local === 'VERIFIED' && offsite === 'PENDING') {
    return {
      type: 'warning',
      text: `Backup${idLabel} berhasil disimpan secara lokal, tetapi salinan NAS masih menunggu verifikasi.`,
    }
  }
  if (local === 'VERIFIED' && offsite === 'FAILED') {
    return {
      type: 'warning',
      text: `Backup${idLabel} berhasil disimpan secara lokal, tetapi salinan NAS gagal.`,
    }
  }
  return {
    type: 'warning',
    text: `Status backup${idLabel} belum dapat diverifikasi sepenuhnya. Muat ulang daftar untuk memeriksa bukti terbaru.`,
  }
}

export function mapApiError(error, context = 'backup') {
  const httpStatus = error?.response?.status
  if (httpStatus === 401) {
    return {
      code: 'UNAUTHORIZED',
      message: 'Sesi login Anda tidak valid atau telah berakhir. Silakan masuk kembali.',
    }
  }
  if (httpStatus === 403) {
    return {
      code: 'FORBIDDEN',
      message: 'Anda tidak memiliki otorisasi ADMIN untuk melihat informasi ini.',
    }
  }
  if (httpStatus === 404) {
    return {
      code: context === 'monitoring' ? 'DISABLED' : 'NOT_FOUND',
      message: context === 'monitoring'
        ? 'Monitoring kesehatan sistem (PR-2) sedang nonaktif.'
        : 'Layanan data backup tidak ditemukan.',
    }
  }
  return {
    code: 'UNAVAILABLE',
    message: context === 'monitoring'
      ? 'Layanan monitoring sedang tidak dapat dijangkau. Menampilkan data backup yang tersedia.'
      : 'Gagal mengambil data status backup. Periksa koneksi jaringan lalu coba lagi.',
  }
}

/**
 * Builds the honest dashboard view-model strictly from backend responses.
 * Consumes PR-2 `dataProtection` directly when available without duplicating RPO/policy logic.
 */
export function resolveBackupDashboardView({
  legacyStatus = null,
  monitoringDataProtection = null,
  monitoringState = 'IDLE',
  monitoringOverallStatus = null,
  history = [],
  loadError = null,
}) {
  const hasMonitoring = Boolean(
    monitoringDataProtection && typeof monitoringDataProtection === 'object',
  )
  const hasLegacy = Boolean(legacyStatus && typeof legacyStatus === 'object')
  const hasHistory = Array.isArray(history) && history.length > 0

  let overallCode = 'UNKNOWN'
  let overallReason = 'Bukti status perlindungan data belum tersedia.'
  let sourceLabel = 'Belum ada bukti'

  if (loadError && !hasMonitoring) {
    overallCode = 'UNKNOWN'
    overallReason = loadError.message
    sourceLabel = 'Gagal memuat'
  } else if (hasMonitoring) {
    overallCode = sanitizeDisplayStatus(monitoringDataProtection.status)
    sourceLabel = 'Monitoring PR-2'
    if (overallCode === 'HEALTHY') {
      overallReason = 'Backup otomatis dalam target 6 jam, integritas terverifikasi, dan salinan independen terbukti.'
    } else if (overallCode === 'CRITICAL') {
      overallReason = 'Ditemukan masalah kritis pada backup atau integritas data. Periksa bukti terbaru tanpa auto-restore.'
    } else if (overallCode === 'WARNING' || overallCode === 'ACTION_REQUIRED') {
      if (monitoringDataProtection.automaticSchedule?.isOverdue) {
        overallReason = 'Jadwal backup otomatis melewati target 6 jam; backup manual tidak menutupi keterlambatan otomatis.'
      } else if (monitoringDataProtection.independentCopy?.status !== 'PROVEN') {
        overallReason = 'Salinan fisik independen belum terbukti atau perlu verifikasi lanjutan.'
      } else if (monitoringDataProtection.rtoGovernance?.actualRestoreDuration?.status === 'FAILED') {
        overallReason = 'Uji restore terakhir gagal dan memerlukan peninjauan IT.'
      } else {
        overallReason = 'Status perlindungan data memerlukan perhatian.'
      }
    } else if (overallCode === 'STALE') {
      overallReason = 'Data indikator monitoring telah melewati masa berlaku.'
    } else {
      overallReason = 'Bukti monitoring backup belum lengkap atau belum dapat diverifikasi.'
    }
  } else if (hasLegacy) {
    sourceLabel = 'API backup legacy'
    const rawLegacy = typeof legacyStatus.status === 'string'
      ? legacyStatus.status.trim().toUpperCase()
      : ''
    if (!hasHistory && !legacyStatus.lastBackupTimestamp) {
      overallCode = 'UNKNOWN'
      overallReason = 'Belum ada riwayat backup yang tercatat. Status perlindungan belum dapat dinyatakan sehat.'
    } else if (rawLegacy === 'CRITICAL') {
      overallCode = 'CRITICAL'
      overallReason = 'Status backup legacy melaporkan kondisi kritis atau melewati batas 6 jam.'
    } else if (rawLegacy === 'DEGRADED') {
      overallCode = 'WARNING'
      overallReason = 'Salinan NAS belum terverifikasi atau terjadi penurunan status perlindungan.'
    } else if (rawLegacy === 'PROTECTED') {
      // Never claim HEALTHY solely from legacy API without independent copy & integrity proof.
      overallCode = 'WARNING'
      overallReason = 'Backup lokal & NAS tercatat oleh API legacy, namun verifikasi integritas & salinan independen belum tersedia dari monitoring.'
    } else {
      overallCode = 'UNKNOWN'
      overallReason = 'Status backup dari API legacy belum diketahui.'
    }
  }

  const autoSchedule = hasMonitoring ? monitoringDataProtection.automaticSchedule : null
  const localPoint = hasMonitoring ? monitoringDataProtection.latestValidLocalPoint : null
  const integrity = hasMonitoring ? monitoringDataProtection.integrity : null
  const independentCopy = hasMonitoring ? monitoringDataProtection.independentCopy : null
  const rtoGovernance = hasMonitoring ? monitoringDataProtection.rtoGovernance : null
  const backupFailure = hasMonitoring ? monitoringDataProtection.backupFailure : null

  const storageKnown = hasLegacy && legacyStatus.storageStatus === 'KNOWN'
  const restoreDrillStatus = hasMonitoring
    ? sanitizeDisplayStatus(rtoGovernance?.actualRestoreDuration?.status)
    : hasLegacy
      ? sanitizeDisplayStatus(legacyStatus.lastRestoreTestStatus)
      : 'UNKNOWN'
  const restoreDrillDate = hasMonitoring
    ? rtoGovernance?.actualRestoreDuration?.testedAtUtc ?? null
    : hasLegacy
      ? legacyStatus.lastRestoreTestDate ?? null
      : null
  const restoreDrillDurationSec = hasMonitoring
    ? rtoGovernance?.actualRestoreDuration?.value ?? null
    : null

  return {
    overallMeta: getStatusMeta(overallCode),
    overallCode,
    overallReason,
    sourceLabel,
    monitoringState,
    monitoringOverallCode: monitoringOverallStatus
      ? sanitizeDisplayStatus(monitoringOverallStatus)
      : null,
    targetRpoHours: OFFICIAL_RPO_HOURS,
    // Strictly NEVER derive automatic backup age from legacy lastBackupAgeHours.
    automaticBackup: {
      available: Boolean(autoSchedule),
      age: autoSchedule ? formatBackupAgeFromMs(autoSchedule.ageMs) : formatBackupAgeHours(null),
      timestamp: formatBackupTimestampWib(autoSchedule?.latestValidAtUtc ?? null),
      isOverdue: autoSchedule?.isOverdue === true,
      overdueText: autoSchedule?.isOverdue
        ? formatDurationMinutes(autoSchedule.overdueMs)
        : null,
      status: autoSchedule ? sanitizeDisplayStatus(autoSchedule.status) : 'UNKNOWN',
      latestAttemptAt: formatBackupTimestampWib(autoSchedule?.latestAttemptAtUtc ?? null),
      latestAttemptStatus: autoSchedule?.latestAttemptResult
        ? sanitizeDisplayStatus(autoSchedule.latestAttemptResult)
        : 'UNKNOWN',
      latestAttemptFailed: autoSchedule?.latestAttemptFailed === true,
    },
    localRecoveryPoint: {
      age: localPoint
        ? formatBackupAgeFromMs(localPoint.ageMs)
        : hasLegacy
          ? formatBackupAgeHours(legacyStatus.lastBackupAgeHours)
          : formatBackupAgeHours(null),
      timestamp: formatBackupTimestampWib(
        localPoint?.sourceCreatedAtUtc ?? (hasLegacy ? legacyStatus.lastBackupTimestamp : null),
      ),
      backupTypeLabel: localPoint?.backupType
        ? getBackupTypeLabel(localPoint.backupType)
        : 'Belum diketahui',
      withinRpoWindow: localPoint ? localPoint.withinRpoWindow : null,
      sourceNote: localPoint
        ? 'Dari monitoring PR-2'
        : hasLegacy
          ? 'Dari field legacy (dapat berasal dari backup manual)'
          : 'Sumber belum tersedia',
    },
    latestAttempt: {
      timestamp: formatBackupTimestampWib(
        backupFailure?.failureVisible
          ? backupFailure.failedAtUtc
          : autoSchedule?.latestAttemptAtUtc ?? null,
      ),
      status: backupFailure?.failureVisible
        ? 'FAILED'
        : autoSchedule?.latestAttemptResult
          ? sanitizeDisplayStatus(autoSchedule.latestAttemptResult)
          : 'UNKNOWN',
    },
    localStatusMeta: getStatusMeta(hasLegacy ? legacyStatus.localBackupStatus : 'UNKNOWN'),
    nasStatusMeta: getStatusMeta(hasLegacy ? legacyStatus.offsiteBackupStatus : 'UNKNOWN'),
    integrityMeta: getStatusMeta(integrity?.status ?? 'UNKNOWN'),
    integrityNote: integrity?.status === 'VERIFIED'
      ? 'Checksum & HMAC terverifikasi oleh monitoring.'
      : integrity?.status === 'FAILED'
        ? (integrity.latestFailureReason || 'Verifikasi integritas gagal.')
        : 'Bukti verifikasi checksum/HMAC belum tersedia.',
    hmacScopeNote: integrity?.hmacScopeNote ?? null,
    independentCopyMeta: getStatusMeta(independentCopy?.status ?? 'UNKNOWN'),
    independentCopyNote: independentCopy?.reason
      || 'Salinan NAS tidak otomatis dianggap salinan fisik independen.',
    independentCopyChecks: independentCopy?.matchedChecks || null,
    restoreDrillMeta: getStatusMeta(restoreDrillStatus),
    restoreDrillDate: formatBackupTimestampWib(restoreDrillDate),
    restoreDrillDurationText: formatDurationSeconds(restoreDrillDurationSec),
    rtoProposedNote: 'Usulan RTO 30 menit belum disetujui sebagai kebijakan resmi (menunggu IT).',
    storage: {
      known: storageKnown,
      percent: storageKnown && typeof legacyStatus.storagePercent === 'number' && Number.isFinite(legacyStatus.storagePercent)
        ? legacyStatus.storagePercent
        : null,
      freeText: storageKnown ? formatBackupBytes(legacyStatus.storageFreeBytes) : 'Belum diketahui',
    },
  }
}
