import { formatPlantDateTime } from './displayTime'

export const OFFICIAL_RPO_HOURS = 6
export const OFFICIAL_RPO_MS = OFFICIAL_RPO_HOURS * 60 * 60 * 1000
// Aligned with backend Express JSON parser limit (app.config.ts: limit '10mb').
export const MAX_RESTORE_JSON_FILE_BYTES = 10 * 1024 * 1024
// Aligned with backend exportPortableBackupBundle(backupId) contract.
export const BUNDLE_BACKUP_ID_RE = /^BKP-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d+Z$/
// Upper bound for safe in-browser JSON bundle validation (prevents browser OOM on large bundles).
export const MAX_BUNDLE_VALIDATION_BYTES = 25 * 1024 * 1024

export function estimateUtf8ByteLength(text) {
  if (typeof text !== 'string') return 0
  if (typeof TextEncoder !== 'undefined') {
    return new TextEncoder().encode(text).byteLength
  }
  return text.length * 3
}

export function areIndependentCopyChecksComplete(independentCopy) {
  if (!isPlainObject(independentCopy)) return false
  if (sanitizeDisplayStatus(independentCopy.status) !== 'PROVEN') return false
  const checks = independentCopy.matchedChecks
  return Boolean(
    isPlainObject(checks)
      && checks.itLocationSeparate === true
      && checks.backupIdMatch === true
      && checks.sourceTimestampMatch === true
      && checks.destinationIntegrityVerified === true
      && checks.verificationTimeValid === true,
  )
}

/**
 * Validates basic structural contract of a downloaded .gmsbackup bundle before saving.
 * Never claims cryptographic HMAC verification from the frontend.
 */
export function validateBackupBundlePayload(rawText, expectedBackupId) {
  if (typeof rawText !== 'string' || !rawText.trim()) {
    return { valid: false, reason: 'Isi bundle riwayat kosong atau tidak dapat dibaca.' }
  }
  if (estimateUtf8ByteLength(rawText) > MAX_BUNDLE_VALIDATION_BYTES) {
    return {
      valid: false,
      reason: 'Ukuran bundle riwayat melebihi batas validasi aman browser (25 MB). Gunakan prosedur operator berwenang.',
    }
  }
  let parsed
  try {
    parsed = JSON.parse(rawText)
  } catch {
    return { valid: false, reason: 'Format bundle riwayat bukan JSON yang valid.' }
  }
  if (!isPlainObject(parsed)) {
    return { valid: false, reason: 'Struktur bundle riwayat tidak valid.' }
  }
  const meta = parsed.metadata
  const manifest = parsed.manifest
  if (!isPlainObject(meta) || meta.system !== 'GMS_GATE_MANAGEMENT_SYSTEM') {
    return { valid: false, reason: 'Metadata sistem bundle riwayat tidak sesuai GMS.' }
  }
  if (meta.bundleType !== 'PORTABLE_DISASTER_RECOVERY') {
    return { valid: false, reason: 'Tipe bundle riwayat tidak sesuai kontrak pemulihan GMS.' }
  }
  if (!expectedBackupId || meta.backupId !== expectedBackupId) {
    return { valid: false, reason: 'ID backup pada metadata bundle tidak sesuai baris yang dipilih.' }
  }
  if (
    !isPlainObject(manifest)
    || manifest.backupId !== expectedBackupId
    || sanitizeDisplayStatus(manifest.localStatus) !== 'VERIFIED'
  ) {
    return { valid: false, reason: 'Manifest di dalam bundle tidak tersedia atau tidak konsisten dengan baris yang dipilih.' }
  }
  if (typeof parsed.dumpBase64 !== 'string' || parsed.dumpBase64.trim().length === 0) {
    return { valid: false, reason: 'Artefak dump di dalam bundle kosong atau tidak tersedia di server.' }
  }
  if (typeof parsed.signature !== 'string' || parsed.signature.trim().length === 0) {
    return { valid: false, reason: 'Signature bundle tidak tersedia (verifikasi HMAC wajib di sisi server/operator).' }
  }
  return { valid: true, reason: null }
}

const ALLOWED_DATA_QUALITY = new Set(['HEALTHY', 'PARTIAL', 'STALE', 'UNKNOWN'])
const MANUAL_BACKUP_TYPES = new Set(['MANUAL_EXPLICIT', 'MANUAL_PRE_UPDATE'])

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
  PARTIAL: {
    code: 'PARTIAL',
    label: 'Parsial',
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

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
}

function parseTimestampMs(value) {
  if (value === null || value === undefined || value === '') return null
  const ms = new Date(value).getTime()
  return Number.isFinite(ms) ? ms : null
}

function isFiniteNonNegative(value) {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0
}

export function isValidBundleBackupId(backupId) {
  return typeof backupId === 'string' && BUNDLE_BACKUP_ID_RE.test(backupId.trim())
}

export function canDownloadHistoryBundle(item) {
  return Boolean(
    isPlainObject(item)
      && isValidBundleBackupId(item.backupId)
      && sanitizeDisplayStatus(item.localStatus) === 'VERIFIED',
  )
}

export function sanitizeDownloadFilename(rawName, fallback) {
  if (typeof rawName !== 'string') return fallback
  const base = rawName.split(/[\\/]/).pop() || ''
  const cleaned = base.replace(/[^A-Za-z0-9._-]/g, '_').replace(/^\.+/, '').slice(0, 120)
  return cleaned || fallback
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
  if (!isFiniteNonNegative(value)) {
    return { text: 'Data tidak valid', valid: false, isZero: false, reason: 'INVALID' }
  }
  if (value === 0) {
    return { text: '0.0 jam / Baru saja', valid: true, isZero: true, reason: null }
  }
  return { text: `${value.toFixed(1)} jam`, valid: true, isZero: false, reason: null }
}

/**
 * Formats millisecond duration into readable Indonesian text (e.g. "6 jam 12 menit", "17 menit").
 * Preserves exact zero as "0.0 jam / Baru saja" when used for backup age.
 */
export function formatDurationHuman(durationMs, { zeroLabel = '0 menit' } = {}) {
  if (typeof durationMs !== 'number' || !Number.isFinite(durationMs) || durationMs < 0) {
    return 'Data tidak valid'
  }
  if (durationMs === 0) return zeroLabel
  const totalSeconds = Math.floor(durationMs / 1000)
  if (totalSeconds < 60) return '< 1 menit'
  const totalMinutes = Math.floor(durationMs / (1000 * 60))
  const hours = Math.floor(totalMinutes / 60)
  const minutes = totalMinutes % 60
  if (hours === 0) return `${minutes} menit`
  if (minutes === 0) return `${hours} jam`
  return `${hours} jam ${minutes} menit`
}

export function formatBackupAgeFromMs(ageMs) {
  if (ageMs === null || ageMs === undefined) {
    return { text: 'Belum diketahui', valid: false, isZero: false, reason: 'UNKNOWN' }
  }
  if (!isFiniteNonNegative(ageMs)) {
    return { text: 'Data tidak valid', valid: false, isZero: false, reason: 'INVALID' }
  }
  if (ageMs === 0) {
    return { text: '0.0 jam / Baru saja', valid: true, isZero: true, reason: null }
  }
  return {
    text: formatDurationHuman(ageMs),
    valid: true,
    isZero: false,
    reason: null,
  }
}

export function formatDurationMinutes(durationMs) {
  if (durationMs === null || durationMs === undefined || !isFiniteNonNegative(durationMs)) {
    return 'Belum diketahui'
  }
  if (durationMs > 0 && durationMs < 60 * 1000) {
    return '< 1 menit'
  }
  return formatDurationHuman(durationMs, { zeroLabel: '0 menit' })
}

export function formatDurationSeconds(seconds) {
  if (!isFiniteNonNegative(seconds)) {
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
  if (!isFiniteNonNegative(bytes)) {
    return 'Belum diketahui'
  }
  if (bytes < 1024) return `${bytes} B`
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`
  if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`
}

export function formatBackupRecordCount(recordCounts) {
  if (!isPlainObject(recordCounts)) {
    return 'Belum diketahui'
  }
  const values = Object.values(recordCounts)
  if (values.length === 0) return 'Belum diketahui'
  let total = 0
  for (const val of values) {
    if (!isFiniteNonNegative(val)) {
      return 'Belum diketahui'
    }
    total += val
  }
  return `${total.toLocaleString('id-ID')} entri`
}

/**
 * Validates and sanitizes raw backup history payload so corrupt records
 * never cause rendering errors and rejected/duplicate counts are surfaced honestly.
 */
export function sanitizeBackupHistory(rawHistory) {
  if (rawHistory === null || rawHistory === undefined) {
    return {
      items: [],
      rejectedCount: 0,
      duplicateCount: 0,
      isCorruptPayload: rawHistory === null,
    }
  }
  if (!Array.isArray(rawHistory)) {
    return {
      items: [],
      rejectedCount: 1,
      duplicateCount: 0,
      isCorruptPayload: true,
    }
  }

  const seenIds = new Set()
  const items = []
  let rejectedCount = 0
  let duplicateCount = 0

  for (const rawItem of rawHistory) {
    if (!isPlainObject(rawItem)) {
      rejectedCount += 1
      continue
    }
    const rawId = typeof rawItem.backupId === 'string' ? rawItem.backupId.trim() : ''
    if (!rawId || rawId.length > 128 || /[\0\r\n\t]/.test(rawId)) {
      rejectedCount += 1
      continue
    }
    if (seenIds.has(rawId)) {
      rejectedCount += 1
      duplicateCount += 1
      continue
    }
    const createdMs = parseTimestampMs(rawItem.createdAt)
    if (createdMs === null) {
      rejectedCount += 1
      continue
    }
    seenIds.add(rawId)

    const rawType = typeof rawItem.backupType === 'string' ? rawItem.backupType.trim().toUpperCase() : ''
    const backupType = Object.prototype.hasOwnProperty.call(BACKUP_TYPE_LABELS, rawType)
      ? rawType
      : 'UNKNOWN'

    const localStatus = sanitizeDisplayStatus(rawItem.localStatus)
    const offsiteStatus = sanitizeDisplayStatus(rawItem.offsiteStatus)

    const rawSize = rawItem.fileSizeBytes ?? rawItem.dumpSizeBytes ?? null
    const fileSizeBytes = isFiniteNonNegative(rawSize) ? rawSize : null

    let recordCounts = null
    if (isPlainObject(rawItem.recordCounts)) {
      const vals = Object.values(rawItem.recordCounts)
      if (vals.length > 0 && vals.every((v) => isFiniteNonNegative(v))) {
        recordCounts = { ...rawItem.recordCounts }
      }
    }

    const dumpChecksum =
      isPlainObject(rawItem.checksums) && typeof rawItem.checksums.dump === 'string' && rawItem.checksums.dump.trim()
        ? rawItem.checksums.dump.trim()
        : null
    const signature =
      typeof rawItem.signature === 'string' && rawItem.signature.trim()
        ? rawItem.signature.trim()
        : null

    items.push({
      backupId: rawId,
      backupType,
      createdAt: new Date(createdMs).toISOString(),
      createdAtMs: createdMs,
      localStatus,
      offsiteStatus,
      recordCounts,
      fileSizeBytes,
      checksums: dumpChecksum ? { dump: dumpChecksum } : null,
      signature,
    })
  }

  return {
    items,
    rejectedCount,
    duplicateCount,
    isCorruptPayload: false,
  }
}

export function getHistoryIntegrityLabel(item) {
  if (!isPlainObject(item)) {
    return { status: 'UNKNOWN', label: 'Belum diketahui' }
  }
  const hasChecksum = Boolean(
    item.checksums && typeof item.checksums.dump === 'string' && item.checksums.dump.trim().length > 0,
  )
  const hasSignature = Boolean(
    typeof item.signature === 'string' && item.signature.trim().length > 0,
  )
  if (hasChecksum && hasSignature) {
    return { status: 'PENDING', label: 'Checksum & HMAC tercatat (perlu verifikasi)' }
  }
  if (hasChecksum) {
    return { status: 'PENDING', label: 'Checksum tercatat (HMAC belum tersedia)' }
  }
  return { status: 'UNKNOWN', label: 'Belum diketahui' }
}

export function getHistoryFailureNote(item) {
  if (!isPlainObject(item)) return 'Data tidak valid'
  const local = sanitizeDisplayStatus(item.localStatus)
  const offsite = sanitizeDisplayStatus(item.offsiteStatus)
  if (local === 'FAILED') return 'Pembuatan backup lokal gagal.'
  if (offsite === 'FAILED') return 'Penyalinan ke NAS gagal.'
  if (offsite === 'PENDING') return 'Salinan NAS masih menunggu verifikasi.'
  if (local === 'UNKNOWN' || offsite === 'UNKNOWN') return 'Bukti status belum lengkap.'
  return '-'
}

export function buildManualBackupFeedback(manifest) {
  const idLabel = isPlainObject(manifest) && typeof manifest.backupId === 'string' && manifest.backupId.trim()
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
        ? 'Layanan pemantauan kesehatan sistem sedang nonaktif.'
        : 'Layanan data backup tidak ditemukan.',
    }
  }
  return {
    code: 'UNAVAILABLE',
    message: context === 'monitoring'
      ? 'Layanan pemantauan sedang tidak dapat dijangkau. Menampilkan data backup yang tersedia.'
      : 'Gagal mengambil data status backup. Periksa koneksi jaringan lalu coba lagi.',
  }
}

export function normalizeMonitoringDataQuality(rawDataQuality) {
  if (!isPlainObject(rawDataQuality)) {
    return {
      provided: false,
      overall: 'UNKNOWN',
      corruptRecordCount: 0,
      rejectedBackupRecordCount: 0,
      missingCriticalSourceIds: [],
      warningText: 'Informasi kualitas data monitoring belum tersedia.',
    }
  }
  const rawOverall = typeof rawDataQuality.overall === 'string'
    ? rawDataQuality.overall.trim().toUpperCase()
    : 'UNKNOWN'
  const overall = ALLOWED_DATA_QUALITY.has(rawOverall) ? rawOverall : 'UNKNOWN'
  const corruptRecordCount =
    Number.isInteger(rawDataQuality.corruptRecordCount) && rawDataQuality.corruptRecordCount >= 0
      ? rawDataQuality.corruptRecordCount
      : 0
  const rejectedBackupRecordCount =
    Number.isInteger(rawDataQuality.rejectedBackupRecordCount) && rawDataQuality.rejectedBackupRecordCount >= 0
      ? rawDataQuality.rejectedBackupRecordCount
      : 0
  const missingCriticalSourceIds = Array.isArray(rawDataQuality.missingCriticalSourceIds)
    ? rawDataQuality.missingCriticalSourceIds.filter((s) => typeof s === 'string' && s.trim().length > 0)
    : []

  let warningText = ''
  if (overall === 'STALE') {
    warningText = 'Sebagian sumber data monitoring sudah kedaluwarsa. Verifikasi kembali kesegaran bukti sebelum mengambil keputusan.'
  } else if (overall === 'PARTIAL') {
    const details = []
    if (corruptRecordCount > 0) details.push(`${corruptRecordCount} entri riwayat korup`)
    if (rejectedBackupRecordCount > 0) details.push(`${rejectedBackupRecordCount} metadata backup ditolak`)
    if (missingCriticalSourceIds.length > 0) details.push('sumber kritis belum lengkap')
    warningText = details.length > 0
      ? `Kualitas data monitoring bersifat parsial (${details.join(', ')}).`
      : 'Kualitas data monitoring bersifat parsial. Beberapa bukti sumber belum lengkap.'
  } else if (overall === 'UNKNOWN') {
    warningText = 'Kualitas data monitoring belum diketahui atau sumber bukti tidak tersedia.'
  }

  return {
    provided: true,
    overall,
    corruptRecordCount,
    rejectedBackupRecordCount,
    missingCriticalSourceIds,
    warningText,
  }
}

/**
 * Validates that a monitoring HEALTHY claim is backed by complete, consistent
 * supporting evidence matching the monitoring API contract (never blindly trusted).
 */
export function hasSufficientHealthyProof(dp, dataQuality = null) {
  if (!isPlainObject(dp)) return false
  if (sanitizeDisplayStatus(dp.status) !== 'HEALTHY') return false

  const auto = dp.automaticSchedule
  const local = dp.latestValidLocalPoint
  const integrity = dp.integrity
  const copy = dp.independentCopy
  const checks = copy?.matchedChecks

  const autoValid = Boolean(
    isPlainObject(auto)
      && sanitizeDisplayStatus(auto.status) === 'HEALTHY'
      && auto.isOverdue === false
      && auto.latestAttemptFailed === false
      && isFiniteNonNegative(auto.ageMs)
      && auto.ageMs <= OFFICIAL_RPO_MS
      && parseTimestampMs(auto.latestValidAtUtc) !== null,
  )
  const localValid = Boolean(
    isPlainObject(local)
      && local.withinRpoWindow === true
      && isFiniteNonNegative(local.ageMs)
      && local.ageMs <= OFFICIAL_RPO_MS
      && parseTimestampMs(local.sourceCreatedAtUtc) !== null,
  )
  const integrityValid = Boolean(
    isPlainObject(integrity)
      && sanitizeDisplayStatus(integrity.status) === 'VERIFIED',
  )
  const copyValid = Boolean(
    isPlainObject(copy)
      && sanitizeDisplayStatus(copy.status) === 'PROVEN'
      && isPlainObject(checks)
      && checks.itLocationSeparate === true
      && checks.backupIdMatch === true
      && checks.sourceTimestampMatch === true
      && checks.destinationIntegrityVerified === true
      && checks.verificationTimeValid === true,
  )
  const noActiveFailure = dp.backupFailure?.failureVisible !== true
  const drillNotFailed = sanitizeDisplayStatus(dp.rtoGovernance?.actualRestoreDuration?.status) !== 'FAILED'
  const qualityClean =
    !dataQuality
    || (dataQuality.overall === 'HEALTHY'
      && dataQuality.corruptRecordCount === 0
      && dataQuality.rejectedBackupRecordCount === 0)

  return autoValid && localValid && integrityValid && copyValid && noActiveFailure && drillNotFailed && qualityClean
}

function resolveRestoreDrillView(monitoringDp, legacyStatus) {
  const monDrill = isPlainObject(monitoringDp?.rtoGovernance?.actualRestoreDuration)
    ? monitoringDp.rtoGovernance.actualRestoreDuration
    : null
  const monStatus = monDrill ? sanitizeDisplayStatus(monDrill.status) : 'UNKNOWN'
  const monMs = monDrill ? parseTimestampMs(monDrill.testedAtUtc) : null
  const monDurationSec = monDrill && isFiniteNonNegative(monDrill.value) ? monDrill.value : null

  const legStatus = isPlainObject(legacyStatus)
    ? sanitizeDisplayStatus(legacyStatus.lastRestoreTestStatus)
    : 'UNKNOWN'
  const legMs = isPlainObject(legacyStatus) ? parseTimestampMs(legacyStatus.lastRestoreTestDate) : null

  const hasMonKnown = monStatus !== 'UNKNOWN' && monStatus !== 'NONE'
  const hasLegKnown = legStatus !== 'UNKNOWN' && legStatus !== 'NONE'

  let status = 'UNKNOWN'
  let testedAtRaw = null
  let source = 'Belum tersedia'
  let durationSec = monDurationSec
  let conflictNote = ''

  if (hasMonKnown && hasLegKnown && monStatus !== legStatus) {
    // Conflict between sources: compare valid timestamps; if ambiguous/equal, keep FAILED visible.
    if (monMs !== null && legMs !== null && monMs > legMs) {
      status = monStatus
      testedAtRaw = monDrill.testedAtUtc
      source = 'Monitoring'
      conflictNote = `Sumber legacy sebelumnya mencatat ${getStatusMeta(legStatus).label} pada ${formatBackupTimestampWib(legacyStatus.lastRestoreTestDate)}.`
    } else if (monMs !== null && legMs !== null && legMs > monMs) {
      status = legStatus
      testedAtRaw = legacyStatus.lastRestoreTestDate
      source = 'API Backup Legacy'
      durationSec = null
      conflictNote = `Sumber monitoring sebelumnya mencatat ${getStatusMeta(monStatus).label} pada ${formatBackupTimestampWib(monDrill.testedAtUtc)}.`
    } else if (monStatus === 'FAILED' || legStatus === 'FAILED') {
      status = 'FAILED'
      testedAtRaw = monStatus === 'FAILED' ? monDrill?.testedAtUtc : legacyStatus?.lastRestoreTestDate
      source = monStatus === 'FAILED' ? 'Monitoring' : 'API Backup Legacy'
      conflictNote = 'Bukti pengujian pemulihan bertentangan dengan waktu tidak lengkap; kegagalan tetap ditampilkan.'
    } else {
      status = monStatus
      testedAtRaw = monDrill?.testedAtUtc
      source = 'Monitoring'
      conflictNote = 'Bukti pengujian pemulihan berbeda antar sumber.'
    }
  } else if (hasMonKnown) {
    status = monStatus
    testedAtRaw = monDrill?.testedAtUtc ?? null
    source = 'Monitoring'
  } else if (hasLegKnown) {
    // Never let monitoring UNKNOWN hide a previously proven legacy FAILED result.
    status = legStatus
    testedAtRaw = legacyStatus.lastRestoreTestDate ?? null
    source = 'API Backup Legacy'
    durationSec = null
    if (monitoringDp && monStatus === 'UNKNOWN' && legStatus === 'FAILED') {
      conflictNote = 'Status monitoring belum diketahui; kegagalan uji pemulihan dari API legacy tetap ditampilkan.'
    }
  }

  return {
    meta: getStatusMeta(status),
    status,
    dateText: formatBackupTimestampWib(testedAtRaw),
    durationText: formatDurationSeconds(durationSec),
    source,
    conflictNote,
  }
}

/**
 * Builds the honest dashboard view-model strictly from backend responses.
 * Separates data protection status from monitoring data quality, validates HEALTHY
 * evidence, preserves confirmed CRITICAL states, and keeps cross-source groups atomic.
 */
export function resolveBackupDashboardView({
  legacyStatus = null,
  monitoringDataProtection = null,
  monitoringDataQuality = null,
  monitoringState = 'IDLE',
  monitoringOverallStatus = null,
  historicalOnlyStatus = null,
  history = [],
  loadError = null,
}) {
  const hasMonitoring = isPlainObject(monitoringDataProtection)
  const hasLegacy = isPlainObject(legacyStatus)
  const validHistory = Array.isArray(history) ? history.filter((h) => isPlainObject(h) && parseTimestampMs(h.createdAt) !== null) : []
  const hasHistory = validHistory.length > 0
  const dataQuality = normalizeMonitoringDataQuality(monitoringDataQuality)

  const rawLegacyStatus = hasLegacy && typeof legacyStatus.status === 'string'
    ? legacyStatus.status.trim().toUpperCase()
    : ''
  const rawMonStatus = hasMonitoring ? sanitizeDisplayStatus(monitoringDataProtection.status) : 'UNKNOWN'

  const restoreDrill = resolveRestoreDrillView(monitoringDataProtection, legacyStatus)
  const rawIndependentCopy = hasMonitoring && isPlainObject(monitoringDataProtection.independentCopy)
    ? monitoringDataProtection.independentCopy
    : null
  const rawIndependentStatus = sanitizeDisplayStatus(rawIndependentCopy?.status ?? 'UNKNOWN')
  const independentChecksValid = areIndependentCopyChecksComplete(rawIndependentCopy)
  const effectiveIndependentStatus =
    rawIndependentStatus === 'PROVEN' && !independentChecksValid
      ? 'NOT_PROVEN'
      : rawIndependentStatus
  const independentIncompleteConflict = rawIndependentStatus === 'PROVEN' && !independentChecksValid

  const forcedHistorical =
    historicalOnlyStatus === 'STALE' || historicalOnlyStatus === 'UNKNOWN'
      ? historicalOnlyStatus
      : null
  const isHistoricalHostEvidence =
    hasMonitoring &&
    (forcedHistorical !== null ||
      rawMonStatus === 'STALE' ||
      (rawMonStatus === 'UNKNOWN' && effectiveIndependentStatus === 'FAILED'))

  let overallCode = 'UNKNOWN'
  let overallReason = 'Bukti status perlindungan data belum tersedia.'
  let sourceLabel = 'Belum ada bukti'
  let sourceConflictNote = ''

  if (loadError && !hasMonitoring) {
    overallCode = 'UNKNOWN'
    overallReason = loadError.message
    sourceLabel = 'Gagal memuat'
  } else if (hasMonitoring) {
    sourceLabel = 'Sistem Monitoring'
    if (forcedHistorical) {
      // Host snapshot is stale/unreadable: display historical values read-only without promoting a new active CRITICAL.
      overallCode = forcedHistorical
      overallReason = forcedHistorical === 'STALE'
        ? 'Bukti snapshot host telah kedaluwarsa. Menampilkan catatan historis terakhir tanpa mempromosikan kegagalan aktif baru.'
        : 'Bukti snapshot host gagal dibaca atau belum tersedia. Menampilkan catatan historis terakhir tanpa mempromosikan kegagalan aktif baru.'
    } else if (
      rawMonStatus === 'CRITICAL' ||
      (effectiveIndependentStatus === 'FAILED' && rawMonStatus !== 'STALE' && rawMonStatus !== 'UNKNOWN')
    ) {
      // Preserve proven CRITICAL/P1 (including active destination integrity FAILED) when monitoring evidence is valid.
      overallCode = 'CRITICAL'
      overallReason = 'Ditemukan masalah kritis pada backup atau integritas data. Periksa bukti terbaru tanpa auto-restore.'
    } else if (hasLegacy && rawLegacyStatus === 'CRITICAL' && rawMonStatus === 'HEALTHY') {
      // Cross-source conflict: never display green HEALTHY when legacy API confirms CRITICAL.
      overallCode = 'CRITICAL'
      sourceLabel = 'Konflik Sumber (Monitoring & Legacy)'
      sourceConflictNote = 'Konflik bukti sumber: monitoring melaporkan sehat sementara API backup legacy melaporkan CRITICAL. Kegagalan terkonfirmasi tetap dipertahankan.'
      overallReason = sourceConflictNote
    } else if (rawMonStatus === 'HEALTHY') {
      if (restoreDrill.status === 'FAILED') {
        overallCode = 'WARNING'
        sourceConflictNote = 'Pengujian pemulihan terakhir yang sah berstatus Gagal, sehingga status perlindungan minimal Perlu perhatian.'
        overallReason = sourceConflictNote
      } else if (independentIncompleteConflict) {
        overallCode = 'WARNING'
        sourceConflictNote = 'Klaim salinan independen tidak lengkap (salah satu pemeriksaan bukti bernilai false atau hilang).'
        overallReason = sourceConflictNote
      } else if (hasSufficientHealthyProof(monitoringDataProtection, dataQuality)) {
        overallCode = 'HEALTHY'
        overallReason = 'Backup otomatis dalam target 6 jam, integritas terverifikasi, salinan independen terbukti, dan kualitas data monitoring sehat.'
      } else if (dataQuality.provided && dataQuality.overall === 'STALE') {
        overallCode = 'STALE'
        overallReason = 'Status backup dilaporkan sehat, tetapi kualitas data monitoring sudah kedaluwarsa. Verifikasi kembali bukti terbaru.'
      } else if (dataQuality.provided && dataQuality.overall === 'PARTIAL') {
        overallCode = 'WARNING'
        overallReason = 'Status backup dilaporkan sehat, namun sebagian sumber data monitoring bersifat parsial.'
      } else {
        overallCode = 'UNKNOWN'
        overallReason = 'Respons monitoring melaporkan sehat, tetapi bukti pendukung belum lengkap atau tidak konsisten.'
      }
    } else if (rawMonStatus === 'WARNING' || rawMonStatus === 'ACTION_REQUIRED') {
      overallCode = rawMonStatus
      if (monitoringDataProtection.automaticSchedule?.isOverdue) {
        overallReason = 'Jadwal backup otomatis melewati target 6 jam; backup manual tidak menutupi keterlambatan otomatis.'
      } else if (monitoringDataProtection.independentCopy?.status !== 'PROVEN') {
        overallReason = 'Salinan fisik independen belum terbukti atau perlu verifikasi lanjutan.'
      } else if (sanitizeDisplayStatus(monitoringDataProtection.rtoGovernance?.actualRestoreDuration?.status) === 'FAILED') {
        overallReason = 'Pengujian pemulihan terakhir gagal dan memerlukan peninjauan IT.'
      } else {
        overallReason = 'Status perlindungan data memerlukan perhatian.'
      }
    } else if (rawMonStatus === 'STALE') {
      overallCode = 'STALE'
      overallReason = 'Data indikator monitoring telah melewati masa berlaku.'
    } else if (hasLegacy && rawLegacyStatus === 'CRITICAL') {
      // Do not downgrade confirmed legacy CRITICAL when monitoring reports UNKNOWN.
      overallCode = 'CRITICAL'
      sourceLabel = 'API Backup Legacy'
      overallReason = 'Backend melaporkan kondisi backup kritis atau belum tersedia backup lokal valid dalam batas 6 jam.'
    } else {
      overallCode = 'UNKNOWN'
      overallReason = 'Bukti monitoring backup belum lengkap atau belum dapat diverifikasi.'
    }
  } else if (hasLegacy) {
    sourceLabel = 'API Backup Legacy'
    if (rawLegacyStatus === 'CRITICAL') {
      // Preserve explicit backend CRITICAL even when history is empty and timestamp is null.
      overallCode = 'CRITICAL'
      overallReason = 'Backend melaporkan kondisi backup kritis atau belum tersedia backup lokal valid dalam batas 6 jam.'
    } else if (!hasHistory && parseTimestampMs(legacyStatus.lastBackupTimestamp) === null) {
      overallCode = 'UNKNOWN'
      overallReason = 'Belum ada riwayat backup yang tercatat. Status perlindungan belum dapat dinyatakan sehat.'
    } else if (rawLegacyStatus === 'DEGRADED') {
      overallCode = 'WARNING'
      overallReason = 'Salinan NAS belum terverifikasi atau terjadi penurunan status perlindungan.'
    } else if (restoreDrill.status === 'FAILED') {
      overallCode = 'WARNING'
      overallReason = 'Pengujian pemulihan terakhir gagal dan memerlukan peninjauan IT.'
    } else if (rawLegacyStatus === 'PROTECTED') {
      overallCode = 'WARNING'
      overallReason = 'Backup lokal dan NAS tercatat oleh API legacy, namun bukti integritas dan salinan independen belum tersedia dari monitoring.'
    } else {
      overallCode = 'UNKNOWN'
      overallReason = 'Status backup dari API legacy belum diketahui.'
    }
  }

  const autoSchedule = hasMonitoring && isPlainObject(monitoringDataProtection.automaticSchedule)
    ? monitoringDataProtection.automaticSchedule
    : null
  const monLocalPoint = hasMonitoring && isPlainObject(monitoringDataProtection.latestValidLocalPoint)
    ? monitoringDataProtection.latestValidLocalPoint
    : null
  const integrity = hasMonitoring && isPlainObject(monitoringDataProtection.integrity)
    ? monitoringDataProtection.integrity
    : null
  const independentCopy = hasMonitoring && isPlainObject(monitoringDataProtection.independentCopy)
    ? monitoringDataProtection.independentCopy
    : null
  const backupFailure = hasMonitoring && isPlainObject(monitoringDataProtection.backupFailure)
    ? monitoringDataProtection.backupFailure
    : null

  // Koreksi 09: Keep local recovery point group atomic (no cross-source field mixing).
  const monLocalHasData = Boolean(
    monLocalPoint
      && (parseTimestampMs(monLocalPoint.sourceCreatedAtUtc) !== null
        || isFiniteNonNegative(monLocalPoint.ageMs)),
  )
  const legacyLocalHasCompletePair = Boolean(
    hasLegacy
      && parseTimestampMs(legacyStatus.lastBackupTimestamp) !== null
      && isFiniteNonNegative(legacyStatus.lastBackupAgeHours),
  )

  let localRecoveryPoint
  if (monLocalHasData) {
    localRecoveryPoint = {
      age: formatBackupAgeFromMs(monLocalPoint.ageMs ?? null),
      timestamp: formatBackupTimestampWib(monLocalPoint.sourceCreatedAtUtc ?? null),
      backupTypeLabel: monLocalPoint.backupType
        ? getBackupTypeLabel(monLocalPoint.backupType)
        : 'Belum diketahui',
      withinRpoWindow: typeof monLocalPoint.withinRpoWindow === 'boolean'
        ? monLocalPoint.withinRpoWindow
        : null,
      sourceNote: 'Sumber: Sistem Monitoring',
    }
  } else if (legacyLocalHasCompletePair) {
    localRecoveryPoint = {
      age: formatBackupAgeHours(legacyStatus.lastBackupAgeHours),
      timestamp: formatBackupTimestampWib(legacyStatus.lastBackupTimestamp),
      backupTypeLabel: 'Belum diketahui',
      withinRpoWindow: null,
      sourceNote: 'Fallback API Backup Legacy (bukan khusus otomatis)',
    }
  } else {
    localRecoveryPoint = {
      age: formatBackupAgeHours(null),
      timestamp: 'Belum diketahui',
      backupTypeLabel: 'Belum diketahui',
      withinRpoWindow: null,
      sourceNote: 'Data titik pemulihan lokal belum tersedia',
    }
  }

  // Koreksi 08: Separate auto attempt, manual attempt, all-types latest attempt, and active auto failure.
  const sortedHistory = [...validHistory].sort(
    (a, b) => (parseTimestampMs(b.createdAt) ?? 0) - (parseTimestampMs(a.createdAt) ?? 0),
  )
  const latestManualFromHistory = sortedHistory.find((h) => MANUAL_BACKUP_TYPES.has(h.backupType)) ?? null
  const latestAutoFromHistory = sortedHistory.find((h) => h.backupType === 'AUTOMATIC_6HR') ?? null

  const autoAttemptCandidates = []
  if (autoSchedule && parseTimestampMs(autoSchedule.latestAttemptAtUtc) !== null) {
    autoAttemptCandidates.push({
      ms: parseTimestampMs(autoSchedule.latestAttemptAtUtc),
      raw: autoSchedule.latestAttemptAtUtc,
      status: sanitizeDisplayStatus(autoSchedule.latestAttemptResult),
      source: 'Sistem Monitoring',
    })
  }
  if (latestAutoFromHistory) {
    autoAttemptCandidates.push({
      ms: parseTimestampMs(latestAutoFromHistory.createdAt),
      raw: latestAutoFromHistory.createdAt,
      status: sanitizeDisplayStatus(latestAutoFromHistory.localStatus),
      source: 'Riwayat Backup',
    })
  }
  autoAttemptCandidates.sort((a, b) => b.ms - a.ms)
  const bestAutoAttempt = autoAttemptCandidates[0] ?? null

  const manualAttemptCandidates = []
  if (latestManualFromHistory) {
    manualAttemptCandidates.push({
      ms: parseTimestampMs(latestManualFromHistory.createdAt),
      raw: latestManualFromHistory.createdAt,
      status: sanitizeDisplayStatus(latestManualFromHistory.localStatus),
      backupTypeLabel: getBackupTypeLabel(latestManualFromHistory.backupType),
      source: 'Riwayat Backup',
    })
  }
  if (monLocalHasData && MANUAL_BACKUP_TYPES.has(monLocalPoint.backupType) && parseTimestampMs(monLocalPoint.sourceCreatedAtUtc) !== null) {
    manualAttemptCandidates.push({
      ms: parseTimestampMs(monLocalPoint.sourceCreatedAtUtc),
      raw: monLocalPoint.sourceCreatedAtUtc,
      status: 'VERIFIED',
      backupTypeLabel: getBackupTypeLabel(monLocalPoint.backupType),
      source: 'Sistem Monitoring',
    })
  }
  if (
    backupFailure?.failureVisible === true
    && MANUAL_BACKUP_TYPES.has(String(backupFailure.backupType || '').trim().toUpperCase())
    && parseTimestampMs(backupFailure.failedAtUtc) !== null
  ) {
    manualAttemptCandidates.push({
      ms: parseTimestampMs(backupFailure.failedAtUtc),
      raw: backupFailure.failedAtUtc,
      status: 'FAILED',
      backupTypeLabel: getBackupTypeLabel(backupFailure.backupType),
      source: 'Sistem Monitoring',
    })
  }
  manualAttemptCandidates.sort((a, b) => b.ms - a.ms)
  const bestManualAttempt = manualAttemptCandidates[0] ?? null

  const allAttemptCandidates = []
  if (sortedHistory[0]) {
    allAttemptCandidates.push({
      ms: parseTimestampMs(sortedHistory[0].createdAt),
      raw: sortedHistory[0].createdAt,
      status: sanitizeDisplayStatus(sortedHistory[0].localStatus),
      backupTypeLabel: getBackupTypeLabel(sortedHistory[0].backupType),
      source: 'Riwayat Backup',
    })
  }
  if (bestAutoAttempt) {
    allAttemptCandidates.push({
      ...bestAutoAttempt,
      backupTypeLabel: getBackupTypeLabel('AUTOMATIC_6HR'),
    })
  }
  if (backupFailure?.failureVisible && parseTimestampMs(backupFailure.failedAtUtc) !== null) {
    allAttemptCandidates.push({
      ms: parseTimestampMs(backupFailure.failedAtUtc),
      raw: backupFailure.failedAtUtc,
      status: 'FAILED',
      backupTypeLabel: getBackupTypeLabel(backupFailure.backupType),
      source: 'Sistem Monitoring',
    })
  }
  if (monLocalHasData && parseTimestampMs(monLocalPoint.sourceCreatedAtUtc) !== null) {
    allAttemptCandidates.push({
      ms: parseTimestampMs(monLocalPoint.sourceCreatedAtUtc),
      raw: monLocalPoint.sourceCreatedAtUtc,
      status: 'VERIFIED',
      backupTypeLabel: getBackupTypeLabel(monLocalPoint.backupType),
      source: 'Sistem Monitoring',
    })
  }
  allAttemptCandidates.sort((a, b) => b.ms - a.ms)
  const bestAllAttempt = allAttemptCandidates[0] ?? null

  const failureTypeKey = typeof backupFailure?.backupType === 'string'
    ? backupFailure.backupType.trim().toUpperCase()
    : ''
  const isManualFailureVisible = Boolean(
    backupFailure?.failureVisible === true
      && backupFailure?.latestAutoAttemptFailed !== true
      && MANUAL_BACKUP_TYPES.has(failureTypeKey),
  )
  const activeAutoFailure = Boolean(
    backupFailure?.failureVisible === true && backupFailure?.latestAutoAttemptFailed === true,
  )
    ? {
        visible: true,
        timestamp: formatBackupTimestampWib(backupFailure.failedAtUtc ?? null),
        reason: 'Percobaan backup otomatis terbaru gagal.',
      }
    : {
        visible: false,
        timestamp: null,
        reason: null,
      }
  const activeFailure = activeAutoFailure.visible
    ? {
        visible: true,
        kind: 'AUTO',
        backupTypeLabel: getBackupTypeLabel('AUTOMATIC_6HR'),
        timestamp: activeAutoFailure.timestamp,
        reason: activeAutoFailure.reason,
      }
    : isManualFailureVisible
      ? {
          visible: true,
          kind: 'MANUAL',
          backupTypeLabel: getBackupTypeLabel(failureTypeKey),
          timestamp: formatBackupTimestampWib(backupFailure.failedAtUtc ?? null),
          reason: 'Percobaan backup manual terbaru gagal.',
        }
      : backupFailure?.failureVisible === true
        ? {
            visible: true,
            kind: 'UNKNOWN',
            backupTypeLabel: getBackupTypeLabel(failureTypeKey || null),
            timestamp: formatBackupTimestampWib(backupFailure.failedAtUtc ?? null),
            reason: 'Tercatat kegagalan backup aktif yang memerlukan pemeriksaan.',
          }
        : {
            visible: false,
            kind: null,
            backupTypeLabel: null,
            timestamp: null,
            reason: null,
          }

  const storageKnown = hasLegacy && legacyStatus.storageStatus === 'KNOWN'
  const integrityStatus = sanitizeDisplayStatus(integrity?.status ?? 'UNKNOWN')
  const independentStatus = effectiveIndependentStatus

  return {
    overallMeta: getStatusMeta(overallCode),
    overallCode,
    overallReason,
    sourceConflictNote,
    sourceLabel,
    monitoringState,
    monitoringOverallCode: monitoringOverallStatus
      ? sanitizeDisplayStatus(monitoringOverallStatus)
      : null,
    dataQuality: {
      ...dataQuality,
      meta: getStatusMeta(dataQuality.overall),
    },
    targetRpoHours: OFFICIAL_RPO_HOURS,
    // Strictly NEVER derive automatic backup age from legacy lastBackupAgeHours.
    automaticBackup: {
      available: Boolean(autoSchedule),
      age: autoSchedule ? formatBackupAgeFromMs(autoSchedule.ageMs ?? null) : formatBackupAgeHours(null),
      timestamp: formatBackupTimestampWib(autoSchedule?.latestValidAtUtc ?? null),
      isOverdue: autoSchedule?.isOverdue === true,
      overdueText: autoSchedule?.isOverdue === true
        ? formatDurationMinutes(autoSchedule.overdueMs)
        : null,
      status: autoSchedule ? sanitizeDisplayStatus(autoSchedule.status) : 'UNKNOWN',
      latestAttemptAt: formatBackupTimestampWib(bestAutoAttempt?.raw ?? null),
      latestAttemptStatus: bestAutoAttempt?.status ?? 'UNKNOWN',
    },
    latestManualAttempt: {
      timestamp: formatBackupTimestampWib(bestManualAttempt?.raw ?? null),
      backupTypeLabel: bestManualAttempt?.backupTypeLabel ?? 'Belum diketahui',
      status: bestManualAttempt?.status ?? 'UNKNOWN',
    },
    latestAttemptAny: {
      timestamp: formatBackupTimestampWib(bestAllAttempt?.raw ?? null),
      backupTypeLabel: bestAllAttempt?.backupTypeLabel ?? 'Belum diketahui',
      status: bestAllAttempt?.status ?? 'UNKNOWN',
      source: bestAllAttempt?.source ?? 'Belum tersedia',
    },
    isHistoricalHostEvidence,
    activeAutoFailure: isHistoricalHostEvidence
      ? { visible: false, timestamp: null, reason: null }
      : activeAutoFailure,
    activeFailure: isHistoricalHostEvidence
      ? { visible: false, kind: null, backupTypeLabel: null, timestamp: null, reason: null }
      : activeFailure,
    localRecoveryPoint,
    localStatusMeta: getStatusMeta(hasLegacy ? legacyStatus.localBackupStatus : 'UNKNOWN'),
    nasStatusMeta: getStatusMeta(hasLegacy ? legacyStatus.offsiteBackupStatus : 'UNKNOWN'),
    integrityMeta: getStatusMeta(integrityStatus),
    integrityNote: integrityStatus === 'VERIFIED'
      ? 'Checksum & HMAC terverifikasi oleh sistem monitoring.'
      : integrityStatus === 'FAILED'
        ? 'Verifikasi integritas checksum atau HMAC gagal.'
        : 'Bukti verifikasi checksum/HMAC belum tersedia.',
    hmacScopeNote: integrity?.hmacScopeNote ?? null,
    independentCopyMeta: getStatusMeta(independentStatus),
    independentCopyNote: independentIncompleteConflict
      ? 'Bukti salinan independen tidak lengkap atau ada pemeriksaan yang belum cocok; tidak dapat diklaim terbukti.'
      : independentStatus === 'PROVEN'
        ? 'Lokasi fisik terpisah, ID backup, waktu sumber, dan integritas tujuan cocok.'
        : independentStatus === 'FAILED'
          ? (isHistoricalHostEvidence
            ? 'Catatan historis: pemeriksaan integritas salinan di tujuan pernah dilaporkan gagal. Verifikasi bukti host terbaru sebelum menyimpulkan kegagalan aktif.'
            : 'Pemeriksaan integritas salinan di tujuan gagal.')
          : 'Salinan NAS tidak otomatis dianggap salinan fisik independen.',
    restoreDrillMeta: restoreDrill.meta,
    restoreDrillDate: restoreDrill.dateText,
    restoreDrillDurationText: restoreDrill.durationText,
    restoreDrillSource: restoreDrill.source,
    restoreDrillConflictNote: restoreDrill.conflictNote,
    rtoProposedNote: 'Usulan RTO 30 menit belum disetujui sebagai kebijakan resmi (menunggu persetujuan IT).',
    storage: {
      known: storageKnown,
      percent: storageKnown && isFiniteNonNegative(legacyStatus.storagePercent)
        ? legacyStatus.storagePercent
        : null,
      freeText: storageKnown ? formatBackupBytes(legacyStatus.storageFreeBytes) : 'Belum diketahui',
    },
  }
}
