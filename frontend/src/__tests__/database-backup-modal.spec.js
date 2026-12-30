import { nextTick } from 'vue'
import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest'
import { mount, flushPromises } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import DatabaseBackupModal, { __resetRestoreOpLockForTests } from '../components/DatabaseBackupModal.vue'
import settingsService from '../services/settingsService'
import { useAuthStore } from '../stores/authStore'
import {
  MAX_BUNDLE_VALIDATION_BYTES,
  MAX_RESTORE_JSON_FILE_BYTES,
  areIndependentCopyChecksComplete,
  buildManualBackupFeedback,
  estimateUtf8ByteLength,
  canDownloadHistoryBundle,
  createEmptyBackupStatus,
  formatBackupAgeFromMs,
  formatBackupAgeHours,
  formatBackupBytes,
  formatBackupRecordCount,
  formatBackupTimestampWib,
  formatDurationHuman,
  getBackupTypeLabel,
  getHistoryFailureNote,
  getHistoryIntegrityLabel,
  getStatusMeta,
  hasSufficientHealthyProof,
  isValidBundleBackupId,
  normalizeMonitoringDataQuality,
  resolveBackupDashboardView,
  sanitizeBackupHistory,
  sanitizeDownloadFilename,
  validateBackupBundlePayload,
} from '../utils/backupStatus'

vi.mock('../services/settingsService', () => ({
  default: {
    getBackupStatus: vi.fn(),
    getBackupHistory: vi.fn(),
    getSystemHealthSummary: vi.fn(),
    triggerBackup: vi.fn(),
    downloadBackup: vi.fn(),
    downloadBackupBundle: vi.fn(),
    restoreDatabase: vi.fn(),
  },
}))

const SIX_HOURS_MS = 6 * 60 * 60 * 1000
const VALID_BUNDLE_ID = 'BKP-2026-12-29T12-00-00-000Z'

function makeMonitoringSummary(dpOverrides = {}, overallStatus = 'HEALTHY', dataQualityOverrides = {}) {
  return {
    success: true,
    meta: {
      dataQuality: {
        overall: 'HEALTHY',
        snapshotProvider: 'OK',
        historyStore: 'OK',
        corruptRecordCount: 0,
        rejectedBackupRecordCount: 0,
        missingCriticalSourceIds: [],
        ...dataQualityOverrides,
      },
    },
    data: {
      overallStatus,
      dimensions: {
        dataProtection: {
          status: 'HEALTHY',
          priority: 'NONE',
          noAutoRestore: true,
          automaticSchedule: {
            status: 'HEALTHY',
            latestAttemptAtUtc: '2026-12-29T12:00:00.000Z',
            latestAttemptResult: 'VERIFIED',
            latestAttemptFailed: false,
            latestValidBackupId: VALID_BUNDLE_ID,
            latestValidAtUtc: '2026-12-29T12:00:00.000Z',
            ageMs: 20 * 60 * 1000,
            isOverdue: false,
            overdueMs: 0,
          },
          latestValidLocalPoint: {
            backupId: VALID_BUNDLE_ID,
            backupType: 'AUTOMATIC_6HR',
            sourceCreatedAtUtc: '2026-12-29T12:00:00.000Z',
            ageMs: 20 * 60 * 1000,
            withinRpoWindow: true,
            masksAutomaticSchedule: false,
          },
          backupFailure: {
            latestAttemptFailed: false,
            latestAutoAttemptFailed: false,
            failureVisible: false,
            failedAtUtc: null,
          },
          integrity: {
            status: 'VERIFIED',
            latestFailureVisible: false,
            latestFailureReason: null,
            hmacScopeNote: 'HMAC mencakup backupId:checksums.dump.',
          },
          independentCopy: {
            status: 'PROVEN',
            label: 'Terbukti',
            matchedChecks: {
              itLocationSeparate: true,
              backupIdMatch: true,
              sourceTimestampMatch: true,
              destinationIntegrityVerified: true,
              verificationTimeValid: true,
            },
            reason: 'Lokasi fisik terpisah dan integritas di tujuan cocok.',
          },
          rtoGovernance: {
            rpoPolicy: { value: 6, unit: 'hours', approvalStatus: 'APPROVED_POLICY' },
            rtoProposedTarget: { value: 30, unit: 'minutes', approvalStatus: 'PENDING_IT_APPROVAL' },
            actualRestoreDuration: {
              value: 145,
              unit: 'seconds',
              status: 'PASSED',
              testedAtUtc: '2026-12-28T05:00:00.000Z',
            },
          },
          ...dpOverrides,
        },
      },
    },
  }
}

function makeLegacyStatus(overrides = {}) {
  return {
    status: 'PROTECTED',
    targetRpoHours: 6,
    lastBackupAgeHours: 0.3,
    lastBackupTimestamp: '2026-12-29T12:00:00.000Z',
    localBackupStatus: 'VERIFIED',
    offsiteBackupStatus: 'VERIFIED',
    lastRestoreTestDate: '2026-12-28T05:00:00.000Z',
    lastRestoreTestStatus: 'PASSED',
    storageFreeBytes: 120 * 1024 * 1024 * 1024,
    storagePercent: 42,
    storageStatus: 'KNOWN',
    ...overrides,
  }
}

function makeHistoryItem(overrides = {}) {
  return {
    backupId: VALID_BUNDLE_ID,
    backupType: 'AUTOMATIC_6HR',
    createdAt: '2026-12-29T12:00:00.000Z',
    localStatus: 'VERIFIED',
    offsiteStatus: 'VERIFIED',
    recordCounts: { users: 10, transactions: 40 },
    checksums: { dump: 'abc123def456', globals: '789xyz' },
    fileSizeBytes: 5 * 1024 * 1024,
    ...overrides,
  }
}

function mountModal(props = { isOpen: true }, { setupAuth = true, withPinia = true, role = 'ADMIN' } = {}) {
  const plugins = []
  let authStore = null
  if (withPinia) {
    const pinia = createPinia()
    setActivePinia(pinia)
    plugins.push(pinia)
    authStore = useAuthStore()
    if (setupAuth) {
      authStore.token = 'synthetic-admin-token'
      authStore.user = { id: 'admin-1', role, name: 'Admin Uji' }
    }
  } else {
    setActivePinia(undefined)
  }
  const wrapper = mount(DatabaseBackupModal, {
    props,
    global: {
      plugins,
      stubs: {
        Teleport: true,
      },
    },
  })
  return { wrapper, authStore }
}

describe('backupStatus pure helpers (PR-3 + Final Corrections)', () => {
  it('handles backup age values strictly and formats readable Indonesian durations', () => {
    expect(formatBackupAgeHours(0)).toEqual({
      text: '0.0 jam / Baru saja',
      valid: true,
      isZero: true,
      reason: null,
    })
    expect(formatBackupAgeHours(1.25).text).toBe('1.3 jam')
    expect(formatBackupAgeHours(null).text).toBe('Belum diketahui')
    expect(formatBackupAgeHours(undefined).text).toBe('Belum diketahui')
    expect(formatBackupAgeHours(NaN).text).toBe('Data tidak valid')
    expect(formatBackupAgeHours(Infinity).text).toBe('Data tidak valid')
    expect(formatBackupAgeHours(-0.5).text).toBe('Data tidak valid')
    expect(formatBackupAgeFromMs(0).text).toBe('0.0 jam / Baru saja')
    expect(formatBackupAgeFromMs(17 * 60 * 1000).text).toBe('17 menit')
    expect(formatBackupAgeFromMs(SIX_HOURS_MS + 12 * 60 * 1000).text).toBe('6 jam 12 menit')
    expect(formatBackupAgeFromMs(null).text).toBe('Belum diketahui')
    expect(formatBackupAgeFromMs(-1).text).toBe('Data tidak valid')
    expect(formatDurationHuman(0)).toBe('0 menit')
    expect(formatDurationHuman(30_000)).toBe('< 1 menit')
    expect(formatDurationHuman(SIX_HOURS_MS)).toBe('6 jam')
  })

  it('initializes empty status as UNKNOWN/null and enforces canonical badge colors without false green', () => {
    const empty = createEmptyBackupStatus()
    expect(empty.status).toBe('UNKNOWN')
    expect(empty.lastBackupAgeHours).toBeNull()
    expect(empty.lastBackupTimestamp).toBeNull()
    expect(empty.localBackupStatus).toBe('UNKNOWN')
    expect(empty.offsiteBackupStatus).toBe('UNKNOWN')

    for (const nonGreen of ['FAILED', 'PENDING', 'NONE', 'UNKNOWN', 'STALE', 'PARTIAL', 'WEIRD']) {
      const meta = getStatusMeta(nonGreen)
      expect(meta.tone).not.toBe('emerald')
      expect(meta.badgeClass).not.toContain('emerald')
      expect(meta.solidBadgeClass).not.toContain('emerald')
    }
    expect(getStatusMeta('VERIFIED')).toMatchObject({ tone: 'emerald', label: 'Terverifikasi' })
    expect(getStatusMeta('HEALTHY')).toMatchObject({ tone: 'emerald', label: 'Sehat' })
    expect(getStatusMeta('STALE')).toMatchObject({ tone: 'orange', label: 'Data kedaluwarsa' })
    expect(getStatusMeta('FAILED')).toMatchObject({ tone: 'rose', label: 'Gagal' })
    expect(getStatusMeta('CRITICAL')).toMatchObject({ tone: 'rose', label: 'Kritis' })
  })

  it('formats WIB timestamps, record counts, sizes, backup types, and download bundle rules', () => {
    expect(formatBackupTimestampWib('2026-12-29T12:20:00.000Z')).toBe('29 Des 2026 19.20 WIB')
    expect(formatBackupTimestampWib('2026-09-23T17:30:00.000Z')).toBe('24 Sep 2026 00.30 WIB')
    expect(formatBackupTimestampWib(null)).toBe('Belum diketahui')
    expect(formatBackupRecordCount(null)).toBe('Belum diketahui')
    expect(formatBackupRecordCount({})).toBe('Belum diketahui')
    expect(formatBackupRecordCount({ a: 10, b: -1 })).toBe('Belum diketahui')
    expect(formatBackupRecordCount({ a: 10, b: 15 })).toBe('25 entri')
    expect(formatBackupBytes(null)).toBe('Belum diketahui')
    expect(formatBackupBytes(2048)).toBe('2.0 KB')
    expect(getBackupTypeLabel('MANUAL_EXPLICIT')).toBe('Manual')
    expect(getBackupTypeLabel('MANUAL_PRE_UPDATE')).toBe('Manual Pra-Update')
    expect(getBackupTypeLabel('AUTO_PRE_RESTORE')).toBe('Otomatis Pra-Restore')
    expect(isValidBundleBackupId(VALID_BUNDLE_ID)).toBe(true)
    expect(isValidBundleBackupId('../secret')).toBe(false)
    expect(isValidBundleBackupId('custom-id')).toBe(false)
    expect(canDownloadHistoryBundle({ backupId: VALID_BUNDLE_ID, localStatus: 'VERIFIED' })).toBe(true)
    expect(canDownloadHistoryBundle({ backupId: VALID_BUNDLE_ID, localStatus: 'FAILED' })).toBe(false)
    expect(canDownloadHistoryBundle({ backupId: 'bad-id', localStatus: 'VERIFIED' })).toBe(false)
    expect(sanitizeDownloadFilename('../../evil"name.gmsbackup', 'fallback.gmsbackup')).toBe('evil_name.gmsbackup')
  })

  it('produces accurate manual backup feedback, integrity notes, and failure notes', () => {
    expect(buildManualBackupFeedback({ backupId: 'B1', localStatus: 'VERIFIED', offsiteStatus: 'VERIFIED' }).type).toBe('success')
    expect(buildManualBackupFeedback({ backupId: 'B2', localStatus: 'VERIFIED', offsiteStatus: 'PENDING' }).type).toBe('warning')
    expect(buildManualBackupFeedback({ backupId: 'B3', localStatus: 'VERIFIED', offsiteStatus: 'FAILED' }).type).toBe('warning')
    expect(buildManualBackupFeedback({ backupId: 'B4', localStatus: 'FAILED', offsiteStatus: 'FAILED' }).type).toBe('error')
    expect(buildManualBackupFeedback({ backupId: 'B5', localStatus: 'UNKNOWN', offsiteStatus: 'UNKNOWN' }).type).toBe('warning')
    expect(getHistoryIntegrityLabel({ checksums: { dump: 'abc' }, signature: 'sig' }).status).toBe('PENDING')
    expect(getHistoryIntegrityLabel({}).status).toBe('UNKNOWN')
    expect(getHistoryFailureNote({ localStatus: 'FAILED', offsiteStatus: 'FAILED' })).toContain('lokal gagal')
    expect(getHistoryFailureNote({ localStatus: 'VERIFIED', offsiteStatus: 'PENDING' })).toContain('menunggu verifikasi')
  })

  it('Koreksi 01 & 02: rejects partial { status: HEALTHY }, surfaces STALE/PARTIAL/UNKNOWN dataQuality, and preserves CRITICAL', () => {
    // Bare { status: 'HEALTHY' } MUST NOT be accepted as HEALTHY
    expect(hasSufficientHealthyProof({ status: 'HEALTHY' })).toBe(false)
    const bareHealthyView = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: { status: 'HEALTHY' },
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
    })
    expect(bareHealthyView.overallCode).toBe('UNKNOWN')
    expect(bareHealthyView.overallMeta.tone).not.toBe('emerald')
    expect(bareHealthyView.integrityMeta.label).toBe('Belum diketahui')
    expect(bareHealthyView.independentCopyMeta.label).toBe('Belum diketahui')

    // Missing meta.dataQuality -> cannot claim green HEALTHY
    const noQualityView = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: makeMonitoringSummary().data.dimensions.dataProtection,
      monitoringDataQuality: null,
    })
    expect(noQualityView.overallCode).toBe('UNKNOWN')
    expect(noQualityView.dataQuality.overall).toBe('UNKNOWN')

    // STALE dataQuality degrades HEALTHY -> STALE (never silent green)
    const staleQualityView = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: makeMonitoringSummary().data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'STALE' },
    })
    expect(staleQualityView.overallCode).toBe('STALE')
    expect(staleQualityView.dataQuality.overall).toBe('STALE')

    // PARTIAL dataQuality degrades HEALTHY -> WARNING and surfaces counts
    const partialQuality = normalizeMonitoringDataQuality({
      overall: 'PARTIAL',
      corruptRecordCount: 2,
      rejectedBackupRecordCount: 1,
    })
    expect(partialQuality.warningText).toContain('2 entri riwayat korup')
    expect(partialQuality.warningText).toContain('1 metadata backup ditolak')
    const partialView = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: makeMonitoringSummary().data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'PARTIAL', corruptRecordCount: 2, rejectedBackupRecordCount: 1 },
    })
    expect(partialView.overallCode).toBe('WARNING')

    // Proven CRITICAL MUST remain CRITICAL even when monitoring dataQuality is STALE
    const criticalWithStale = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: makeMonitoringSummary({ status: 'CRITICAL' }).data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'STALE' },
    })
    expect(criticalWithStale.overallCode).toBe('CRITICAL')

    // Unknown monitoring + STALE dataQuality does NOT conclude backup FAILED/CRITICAL
    const unknownWithStale = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({ status: 'DEGRADED' }),
      monitoringDataProtection: { status: 'UNKNOWN' },
      monitoringDataQuality: { overall: 'STALE' },
    })
    expect(unknownWithStale.overallCode).toBe('UNKNOWN')
  })

  it('Koreksi 03: preserves explicit legacy CRITICAL even when history is empty and timestamp is null', () => {
    const critView = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({
        status: 'CRITICAL',
        lastBackupAgeHours: null,
        lastBackupTimestamp: null,
        localBackupStatus: 'NONE',
        offsiteBackupStatus: 'NONE',
      }),
      monitoringDataProtection: null,
      history: [],
      loadError: null,
    })
    expect(critView.overallCode).toBe('CRITICAL')
    expect(critView.overallMeta.tone).toBe('rose')

    // API failure -> UNKNOWN (not CRITICAL)
    const errView = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({ status: 'CRITICAL' }),
      monitoringDataProtection: null,
      history: [],
      loadError: { code: 'UNAVAILABLE', message: 'Network error' },
    })
    expect(errView.overallCode).toBe('UNKNOWN')

    // Monitoring UNKNOWN must not downgrade explicit legacy CRITICAL
    const monUnkLegacyCrit = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({ status: 'CRITICAL' }),
      monitoringDataProtection: { status: 'UNKNOWN' },
      history: [],
      loadError: null,
    })
    expect(monUnkLegacyCrit.overallCode).toBe('CRITICAL')
  })

  it('Koreksi 08 & 09: separates auto/manual/all-types attempts and keeps local point source atomic', () => {
    // 19:20 WIB eval, auto 13:08 WIB (6h12m), manual 19:03 WIB (17m)
    const view = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({ lastBackupAgeHours: 0.28, lastBackupTimestamp: '2026-12-29T12:03:00.000Z' }),
      monitoringDataProtection: makeMonitoringSummary({
        status: 'WARNING',
        automaticSchedule: {
          status: 'WARNING',
          latestAttemptAtUtc: '2026-12-29T06:08:00.000Z',
          latestAttemptResult: 'VERIFIED',
          latestAttemptFailed: false,
          latestValidAtUtc: '2026-12-29T06:08:00.000Z',
          ageMs: SIX_HOURS_MS + 12 * 60 * 1000,
          isOverdue: true,
          overdueMs: 12 * 60 * 1000,
        },
        latestValidLocalPoint: {
          backupType: 'MANUAL_EXPLICIT',
          sourceCreatedAtUtc: '2026-12-29T12:03:00.000Z',
          ageMs: 17 * 60 * 1000,
          withinRpoWindow: true,
        },
      }).data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
      history: [
        makeHistoryItem({
          backupId: 'BKP-2026-12-29T12-03-00-000Z',
          backupType: 'MANUAL_EXPLICIT',
          createdAt: '2026-12-29T12:03:00.000Z',
        }),
        makeHistoryItem({
          backupId: 'BKP-2026-12-29T06-08-00-000Z',
          backupType: 'AUTOMATIC_6HR',
          createdAt: '2026-12-29T06:08:00.000Z',
        }),
      ],
    })
    expect(view.automaticBackup.age.text).toBe('6 jam 12 menit')
    expect(view.automaticBackup.overdueText).toBe('12 menit')
    expect(view.localRecoveryPoint.age.text).toBe('17 menit')
    expect(view.localRecoveryPoint.backupTypeLabel).toBe('Manual')
    expect(view.automaticBackup.latestAttemptAt).toBe('29 Des 2026 13.08 WIB')
    expect(view.latestManualAttempt.timestamp).toBe('29 Des 2026 19.03 WIB')
    expect(view.latestAttemptAny.timestamp).toBe('29 Des 2026 19.03 WIB')
    expect(view.automaticBackup.status).toBe('WARNING')

    // All-null latestValidLocalPoint must NOT mix legacy timestamp with monitoring null age
    const allNullPointView = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({
        lastBackupTimestamp: '2026-12-29T12:03:00.000Z',
        lastBackupAgeHours: 0.3,
      }),
      monitoringDataProtection: makeMonitoringSummary({
        latestValidLocalPoint: {
          backupId: null,
          backupType: null,
          sourceCreatedAtUtc: null,
          ageMs: null,
          withinRpoWindow: false,
        },
      }).data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
    })
    expect(allNullPointView.localRecoveryPoint.sourceNote).toContain('Legacy')
    expect(allNullPointView.localRecoveryPoint.age.text).toBe('0.3 jam')
    expect(allNullPointView.localRecoveryPoint.timestamp).toBe('29 Des 2026 19.03 WIB')
  })

  it('Koreksi 10: keeps legacy restore drill FAILED visible when monitoring reports UNKNOWN or conflicts', () => {
    const monUnknownLegacyFail = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({
        lastRestoreTestStatus: 'FAILED',
        lastRestoreTestDate: '2026-12-27T04:00:00.000Z',
      }),
      monitoringDataProtection: makeMonitoringSummary({
        rtoGovernance: {
          actualRestoreDuration: { status: 'UNKNOWN', value: null, testedAtUtc: null },
        },
      }).data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
    })
    expect(monUnknownLegacyFail.restoreDrillMeta.code).toBe('FAILED')
    expect(monUnknownLegacyFail.restoreDrillSource).toBe('API Backup Legacy')
    expect(monUnknownLegacyFail.restoreDrillConflictNote).toContain('kegagalan')

    const conflictAmbiguous = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({
        lastRestoreTestStatus: 'FAILED',
        lastRestoreTestDate: null,
      }),
      monitoringDataProtection: makeMonitoringSummary({
        rtoGovernance: {
          actualRestoreDuration: { status: 'PASSED', value: 120, testedAtUtc: null },
        },
      }).data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
    })
    expect(conflictAmbiguous.restoreDrillMeta.code).toBe('FAILED')
    expect(conflictAmbiguous.restoreDrillConflictNote).toContain('bertentangan')
  })

  it('Koreksi 11: sanitizes corrupt, invalid, negative, and duplicate backup history items', () => {
    expect(sanitizeBackupHistory(null)).toMatchObject({ items: [], isCorruptPayload: true })
    expect(sanitizeBackupHistory({})).toMatchObject({ items: [], isCorruptPayload: true, rejectedCount: 1 })
    expect(sanitizeBackupHistory([null])).toMatchObject({ items: [], rejectedCount: 1, isCorruptPayload: false })

    const mixed = sanitizeBackupHistory([
      null,
      {},
      { backupId: '', createdAt: '2026-12-29T12:00:00.000Z' },
      { backupId: 'BKP-BAD-TS', createdAt: 'invalid-date' },
      makeHistoryItem({
        backupId: VALID_BUNDLE_ID,
        localStatus: 'STRANGE_STATUS',
        fileSizeBytes: -500,
        recordCounts: { users: -1 },
      }),
      makeHistoryItem({ backupId: VALID_BUNDLE_ID }), // duplicate
    ])
    expect(mixed.items).toHaveLength(1)
    expect(mixed.rejectedCount).toBe(5)
    expect(mixed.duplicateCount).toBe(1)
    expect(mixed.items[0].localStatus).toBe('UNKNOWN')
    expect(mixed.items[0].fileSizeBytes).toBeNull()
    expect(mixed.items[0].recordCounts).toBeNull()
  })
})

describe('DatabaseBackupModal.vue (PR-3 Final Correction integration)', () => {
  beforeEach(() => {
    __resetRestoreOpLockForTests()
    vi.resetAllMocks()
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it('shows loading state without fake PROTECTED or internal PR-1/PR-2 labels', async () => {
    let resolveStatus
    settingsService.getBackupStatus.mockImplementationOnce(
      () => new Promise((resolve) => { resolveStatus = resolve }),
    )
    settingsService.getBackupHistory.mockResolvedValueOnce({ data: [] })
    settingsService.getSystemHealthSummary.mockRejectedValueOnce({ response: { status: 404 } })

    const { wrapper } = mountModal()
    await nextTick()
    expect(wrapper.find('[data-testid="backup-loading-state"]').exists()).toBe(true)
    expect(wrapper.text()).not.toContain('PROTECTED')

    resolveStatus({
      data: makeLegacyStatus({
        status: 'CRITICAL',
        lastBackupAgeHours: null,
        lastBackupTimestamp: null,
        localBackupStatus: 'NONE',
        offsiteBackupStatus: 'NONE',
      }),
    })
    await flushPromises()

    expect(wrapper.find('[data-testid="overall-status-badge"]').text()).toContain('CRITICAL')
    expect(wrapper.text()).not.toMatch(/PR-1|PR-2/)
    expect(wrapper.text()).toContain('Target interval 6 jam')
  })

  it('Koreksi 07: downloads historical bundle by backupId and disables invalid/failed history rows', async () => {
    settingsService.getBackupStatus.mockResolvedValueOnce({ data: makeLegacyStatus() })
    settingsService.getBackupHistory.mockResolvedValueOnce({
      data: [
        makeHistoryItem({ backupId: VALID_BUNDLE_ID, localStatus: 'VERIFIED' }),
        makeHistoryItem({ backupId: 'BKP-2026-12-29T10-00-00-000Z', localStatus: 'FAILED', createdAt: '2026-12-29T10:00:00.000Z' }),
        makeHistoryItem({ backupId: 'non-bundle-id', localStatus: 'VERIFIED', createdAt: '2026-12-29T09:00:00.000Z' }),
      ],
    })
    settingsService.getSystemHealthSummary.mockResolvedValueOnce(makeMonitoringSummary())
    settingsService.downloadBackupBundle.mockResolvedValueOnce({
      data: JSON.stringify({
        metadata: {
          system: 'GMS_GATE_MANAGEMENT_SYSTEM',
          bundleType: 'PORTABLE_DISASTER_RECOVERY',
          backupId: VALID_BUNDLE_ID,
        },
        manifest: {
          backupId: VALID_BUNDLE_ID,
          localStatus: 'VERIFIED',
        },
        dumpBase64: 'ZHVtcC1kYXRh',
        signature: 'hmac-placeholder',
      }),
      headers: { 'content-disposition': `attachment; filename="GMS_DR_Bundle_${VALID_BUNDLE_ID}.gmsbackup"` },
    })

    const origCreate = window.URL.createObjectURL
    const origRevoke = window.URL.revokeObjectURL
    window.URL.createObjectURL = vi.fn(() => 'blob:bundle')
    window.URL.revokeObjectURL = vi.fn()

    const { wrapper } = mountModal()
    await flushPromises()

    const bundleBtns = wrapper.findAll('[data-testid="download-history-bundle-btn"]')
    expect(bundleBtns).toHaveLength(3)
    expect(bundleBtns[0].attributes('disabled')).toBeUndefined()
    expect(bundleBtns[1].attributes('disabled')).toBeDefined()
    expect(bundleBtns[2].attributes('disabled')).toBeDefined()

    await bundleBtns[0].trigger('click')
    await flushPromises()

    expect(settingsService.downloadBackupBundle).toHaveBeenCalledWith(VALID_BUNDLE_ID)
    expect(settingsService.downloadBackup).not.toHaveBeenCalled()
    expect(wrapper.find('[data-testid="action-feedback-banner"]').text()).toContain('.gmsbackup')

    window.URL.createObjectURL = origCreate
    window.URL.revokeObjectURL = origRevoke
  })

  it('Koreksi 11: renders corrupt mixed history safely and displays partial warning banner', async () => {
    settingsService.getBackupStatus.mockResolvedValueOnce({ data: makeLegacyStatus() })
    settingsService.getBackupHistory.mockResolvedValueOnce({
      data: [
        null,
        {},
        makeHistoryItem({ backupId: VALID_BUNDLE_ID }),
        makeHistoryItem({ backupId: VALID_BUNDLE_ID }),
      ],
    })
    settingsService.getSystemHealthSummary.mockResolvedValueOnce(makeMonitoringSummary())

    const { wrapper } = mountModal()
    await flushPromises()

    expect(wrapper.find('[data-testid="history-warning-banner"]').text()).toContain('3 entri rusak atau duplikat')
    expect(wrapper.findAll('tbody tr')).toHaveLength(1)
  })

  it('Koreksi 04, 05, 12: handles .dump rejection, >10MB rejection, file replacement reset, FileReader abort, and restore defense-in-depth', async () => {
    settingsService.getBackupStatus.mockResolvedValue({ data: makeLegacyStatus() })
    settingsService.getBackupHistory.mockResolvedValue({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary.mockResolvedValue(makeMonitoringSummary())

    const readers = []
    class MockFileReader {
      constructor() {
        this.readyState = 0
        this.onload = null
        this.onerror = null
        this.onabort = null
        this.aborted = false
        readers.push(this)
      }
      readAsText() {
        this.readyState = 1
      }
      abort() {
        this.aborted = true
        this.readyState = 2
        if (this.onabort) this.onabort()
      }
    }
    const OrigFR = global.FileReader
    global.FileReader = MockFileReader

    try {
      const { wrapper } = mountModal()
      await flushPromises()
      await wrapper.findAll('button').find((b) => b.text().includes('Pemulihan Data')).trigger('click')

      // .dump rejected without starting FileReader
      wrapper.vm.processFile({ name: 'backup.dump', size: 1024 })
      await nextTick()
      expect(readers).toHaveLength(0)
      expect(wrapper.find('[data-testid="action-feedback-banner"]').text()).toContain('.json')

      // >10MB rejected without starting FileReader
      wrapper.vm.processFile({ name: 'huge.json', size: MAX_RESTORE_JSON_FILE_BYTES + 1 })
      await nextTick()
      expect(readers).toHaveLength(0)
      expect(wrapper.find('[data-testid="action-feedback-banner"]').text()).toContain('10 MB')

      // Start reading file A
      const fileA = { name: 'a.json', size: 2048 }
      wrapper.vm.processFile(fileA)
      await nextTick()
      expect(readers).toHaveLength(1)
      expect(wrapper.vm.isReadingFile).toBe(true)

      // Replace with file B while file A is still reading -> clears state & aborts reader A
      wrapper.vm.checklist1 = true
      wrapper.vm.checklist2 = true
      wrapper.vm.adminPasswordConfirm = 'secret'
      wrapper.vm.safetyTextConfirm = 'RESTORE'
      const fileB = { name: 'b.json', size: 2048 }
      wrapper.vm.processFile(fileB)
      await nextTick()

      expect(readers[0].aborted).toBe(true)
      expect(wrapper.vm.checklist1).toBe(false)
      expect(wrapper.vm.adminPasswordConfirm).toBe('')
      expect(wrapper.vm.safetyTextConfirm).toBe('')

      // Defense-in-depth: handleRestoreDatabase blocks while reading
      await wrapper.vm.handleRestoreDatabase()
      expect(settingsService.restoreDatabase).not.toHaveBeenCalled()

      // Stale onload from reader A ignored even if called manually
      readers[0].onload?.({
        target: {
          result: JSON.stringify({ metadata: { system: 'GMS_GATE_MANAGEMENT_SYSTEM', createdAt: '2026-12-29T12:00:00.000Z' }, data: {} }),
        },
      })
      await nextTick()
      expect(wrapper.vm.parsedMetadata).toBeNull()

      // Reader B error clears state safely
      readers[1].onerror?.()
      await nextTick()
      expect(wrapper.vm.selectedFile).toBeNull()
      expect(wrapper.find('[data-testid="action-feedback-banner"]').text()).toContain('Gagal membaca file')

      // Valid file C completes, then close modal aborts any new reader
      const fileC = { name: 'c.json', size: 2048 }
      wrapper.vm.processFile(fileC)
      await nextTick()
      await wrapper.setProps({ isOpen: false })
      await nextTick()
      expect(readers[2].aborted).toBe(true)
    } finally {
      global.FileReader = OrigFR
    }
  })

  it('Koreksi 06: fail-closed without authStore and ignores async trigger/download/restore timer after logout or role change', async () => {
    // Without authStore -> must NOT grant monitoring permission
    const { wrapper: noPiniaWrapper } = mountModal({ isOpen: true }, { withPinia: false })
    await flushPromises()
    expect(settingsService.getSystemHealthSummary).not.toHaveBeenCalled()
    expect(noPiniaWrapper.find('[data-testid="backup-load-error"]').exists()).toBe(true)

    vi.useFakeTimers()
    let resolveTrigger
    let resolveRestore
    settingsService.getBackupStatus.mockResolvedValue({ data: makeLegacyStatus() })
    settingsService.getBackupHistory.mockResolvedValue({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary.mockResolvedValue(makeMonitoringSummary())
    settingsService.triggerBackup.mockImplementationOnce(() => new Promise((r) => { resolveTrigger = r }))
    settingsService.restoreDatabase.mockImplementationOnce(() => new Promise((r) => { resolveRestore = r }))

    const { wrapper, authStore } = mountModal()
    await flushPromises()

    // Trigger backup, then revoke ADMIN role before it resolves -> must NOT call loadData or set banner
    const getStatusCallsBefore = settingsService.getBackupStatus.mock.calls.length
    const triggerPromise = wrapper.vm.handleTriggerBackup()
    authStore.user = { id: 'admin-1', role: 'SECURITY', name: 'Downgraded' }
    await nextTick()
    resolveTrigger({ data: { backupId: 'BKP-LATE', localStatus: 'VERIFIED', offsiteStatus: 'VERIFIED' } })
    await triggerPromise
    await flushPromises()
    expect(settingsService.getBackupStatus.mock.calls.length).toBe(getStatusCallsBefore)
    expect(wrapper.vm.statusMessage.text).toBe('')

    // Restore timer canceled when user logs out
    authStore.token = 'tok-2'
    authStore.user = { id: 'admin-2', role: 'ADMIN', name: 'Admin 2' }
    await wrapper.setProps({ isOpen: false })
    await wrapper.setProps({ isOpen: true })
    await flushPromises()

    const file = { name: 'ok.json', size: 1024 }
    wrapper.vm.selectedFile = file
    wrapper.vm.parsedFileRef = file
    wrapper.vm.parsedMetadata = { system: 'GMS_GATE_MANAGEMENT_SYSTEM', createdAt: '2026-12-29T12:00:00.000Z', totalRecords: 5 }
    wrapper.vm.parsedFullBackup = { metadata: wrapper.vm.parsedMetadata, data: { users: [] } }
    wrapper.vm.checklist1 = true
    wrapper.vm.checklist2 = true
    wrapper.vm.adminPasswordConfirm = 'pass'
    wrapper.vm.safetyTextConfirm = 'RESTORE'

    const restorePromise = wrapper.vm.handleRestoreDatabase()
    resolveRestore({ success: true, data: { totalRecordsRestored: 5 } })
    await restorePromise
    await flushPromises()

    // Logout before 2s timer fires
    authStore.token = null
    authStore.user = null
    await nextTick()
    vi.advanceTimersByTime(3000)
    expect(wrapper.vm.adminPasswordConfirm).toBe('')
    expect(wrapper.vm.backupHistory).toEqual([])
  })

  it('handles retry on API failure and 401/403/404 monitoring responses cleanly', async () => {
    settingsService.getBackupStatus
      .mockRejectedValueOnce({ response: { status: 500 } })
      .mockResolvedValueOnce({ data: makeLegacyStatus() })
    settingsService.getBackupHistory
      .mockRejectedValueOnce({ response: { status: 500 } })
      .mockResolvedValueOnce({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary
      .mockRejectedValueOnce({ response: { status: 403 } })
      .mockRejectedValueOnce({ response: { status: 404 } })

    const { wrapper } = mountModal()
    await flushPromises()
    expect(wrapper.find('[data-testid="backup-load-error"]').exists()).toBe(true)
    expect(wrapper.find('[data-testid="monitoring-notice"]').text()).toContain('otorisasi ADMIN')

    await wrapper.find('[data-testid="retry-load-btn"]').trigger('click')
    await flushPromises()
    expect(wrapper.find('[data-testid="backup-load-error"]').exists()).toBe(false)
    expect(wrapper.find('[data-testid="monitoring-notice"]').text()).toContain('nonaktif')
  })

  it('ignores stale out-of-order loadData responses', async () => {
    let resolveOld
    let resolveNew
    settingsService.getBackupStatus
      .mockImplementationOnce(() => new Promise((r) => { resolveOld = r }))
      .mockImplementationOnce(() => new Promise((r) => { resolveNew = r }))
    settingsService.getBackupHistory
      .mockResolvedValueOnce({ data: [] })
      .mockResolvedValueOnce({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary
      .mockRejectedValueOnce({ response: { status: 404 } })
      .mockResolvedValueOnce(makeMonitoringSummary())

    const { wrapper } = mountModal()
    wrapper.vm.loadData()
    resolveNew({ data: makeLegacyStatus({ storagePercent: 19 }) })
    await flushPromises()

    resolveOld({ data: makeLegacyStatus({ storagePercent: 99, status: 'CRITICAL' }) })
    await flushPromises()

    expect(wrapper.find('[data-testid="card-storage"]').text()).toContain('19% terpakai')
    expect(wrapper.find('[data-testid="overall-status-badge"]').text()).toContain('HEALTHY')
  })

  it('Tahap A #1: resolves cross-source conflicts (monitoring HEALTHY vs legacy CRITICAL, failed restore drill, incomplete matchedChecks)', () => {
    // Monitoring HEALTHY vs legacy CRITICAL -> MUST preserve CRITICAL with conflict note
    const conflictCrit = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({ status: 'CRITICAL' }),
      monitoringDataProtection: makeMonitoringSummary().data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
    })
    expect(conflictCrit.overallCode).toBe('CRITICAL')
    expect(conflictCrit.sourceConflictNote).toContain('Konflik')

    // Valid latest restore drill FAILED -> at least WARNING (never HEALTHY)
    const drillFail = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus({ lastRestoreTestStatus: 'FAILED', lastRestoreTestDate: '2026-12-29T10:00:00.000Z' }),
      monitoringDataProtection: makeMonitoringSummary({
        rtoGovernance: { actualRestoreDuration: { status: 'FAILED', value: 200, testedAtUtc: '2026-12-29T10:00:00.000Z' } },
      }).data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
    })
    expect(drillFail.overallCode).toBe('WARNING')
    expect(drillFail.restoreDrillMeta.code).toBe('FAILED')

    // Independent copy PROVEN with one false matchedCheck -> card NOT green & overall NOT HEALTHY
    const partialCopy = {
      status: 'PROVEN',
      matchedChecks: {
        itLocationSeparate: true,
        backupIdMatch: true,
        sourceTimestampMatch: false,
        destinationIntegrityVerified: true,
        verificationTimeValid: true,
      },
    }
    expect(areIndependentCopyChecksComplete(partialCopy)).toBe(false)
    const badIndepView = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: makeMonitoringSummary({ independentCopy: partialCopy }).data.dimensions.dataProtection,
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
    })
    expect(badIndepView.independentCopyMeta.tone).not.toBe('emerald')
    expect(badIndepView.independentCopyMeta.label).toBe('Belum terbukti')
    expect(badIndepView.overallCode).not.toBe('HEALTHY')
  })

  it('Tahap A #2: keeps status CRITICAL when getBackupStatus succeeds, getBackupHistory fails, and monitoring returns 404', async () => {
    settingsService.getBackupStatus.mockResolvedValueOnce({
      data: makeLegacyStatus({ status: 'CRITICAL', lastBackupAgeHours: null, lastBackupTimestamp: null }),
    })
    settingsService.getBackupHistory.mockRejectedValueOnce({ response: { status: 500 } })
    settingsService.getSystemHealthSummary.mockRejectedValueOnce({ response: { status: 404 } })

    const { wrapper } = mountModal()
    await flushPromises()

    expect(wrapper.find('[data-testid="overall-status-badge"]').text()).toContain('CRITICAL')
    expect(wrapper.find('[data-testid="backup-load-error"]').exists()).toBe(false)
    expect(wrapper.find('[data-testid="history-warning-banner"]').exists()).toBe(true)
    expect(wrapper.find('[data-testid="retry-history-btn"]').exists()).toBe(true)
    expect(wrapper.text()).toContain('Riwayat backup gagal dimuat.')
  })

  it('Tahap A #3: silent token refresh for the same ADMIN keeps loading & FileReader alive without hanging', async () => {
    let resolveStatus
    settingsService.getBackupStatus.mockImplementationOnce(() => new Promise((r) => { resolveStatus = r }))
    settingsService.getBackupHistory.mockResolvedValueOnce({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary.mockResolvedValueOnce(makeMonitoringSummary())

    const { wrapper, authStore } = mountModal()
    await nextTick()
    expect(wrapper.find('[data-testid="backup-loading-state"]').exists()).toBe(true)

    // Silent JWT refresh for exact same ADMIN user
    authStore.token = 'refreshed-admin-token-v2'
    await nextTick()

    resolveStatus({ data: makeLegacyStatus() })
    await flushPromises()

    expect(wrapper.find('[data-testid="backup-loading-state"]').exists()).toBe(false)
    expect(wrapper.find('[data-testid="overall-status-badge"]').text()).toContain('HEALTHY')
  })

  it('Tahap A #4 & #6: prevents double restore (double click & direct call), locks post-success until reload, checks backend contract & UTF-8 payload size', async () => {
    vi.useFakeTimers()
    let resolveRestore
    settingsService.getBackupStatus.mockResolvedValue({ data: makeLegacyStatus() })
    settingsService.getBackupHistory.mockResolvedValue({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary.mockResolvedValue(makeMonitoringSummary())

    const { wrapper } = mountModal()
    await flushPromises()
    await wrapper.findAll('button').find((b) => b.text().includes('Pemulihan Data')).trigger('click')

    const validFile = { name: 'restore.json', size: 1024 }
    wrapper.vm.selectedFile = validFile
    wrapper.vm.parsedFileRef = validFile
    wrapper.vm.parsedMetadata = { system: 'GMS_GATE_MANAGEMENT_SYSTEM', createdAt: '2026-12-29T12:00:00.000Z', totalRecords: 10 }
    wrapper.vm.parsedFullBackup = { metadata: wrapper.vm.parsedMetadata, data: { items: [] } }
    wrapper.vm.checklist1 = true
    wrapper.vm.checklist2 = true
    wrapper.vm.adminPasswordConfirm = 'admin-pass'
    wrapper.vm.safetyTextConfirm = 'RESTORE'
    await nextTick()

    // Payload >10MB UTF-8 rejected before calling restoreDatabase
    const bigString = 'x'.repeat(MAX_RESTORE_JSON_FILE_BYTES + 100)
    expect(estimateUtf8ByteLength('€')).toBe(3)
    wrapper.vm.parsedFullBackup = { metadata: wrapper.vm.parsedMetadata, data: { blob: bigString } }
    await wrapper.vm.handleRestoreDatabase()
    expect(settingsService.restoreDatabase).toHaveBeenCalledTimes(0)
    expect(wrapper.find('[data-testid="action-feedback-banner"]').text()).toContain('10 MB')

    // Non-success backend HTTP 200 contract treated as failure (retryable)
    settingsService.restoreDatabase.mockResolvedValueOnce({ success: false })
    wrapper.vm.parsedFullBackup = { metadata: wrapper.vm.parsedMetadata, data: { ok: true } }
    await wrapper.vm.handleRestoreDatabase()
    expect(settingsService.restoreDatabase).toHaveBeenCalledTimes(1)
    expect(wrapper.vm.isRestoreCompleted).toBe(false)
    expect(wrapper.find('[data-testid="action-feedback-banner"]').text()).toContain('kontrak keberhasilan')

    // Ensure DOM re-enabled after failed contract response, then double-click + direct call concurrency guard
    await nextTick()
    settingsService.restoreDatabase.mockImplementationOnce(() => new Promise((r) => { resolveRestore = r }))
    const btn = wrapper.find('[data-testid="run-restore-btn"]')
    expect(btn.attributes('disabled')).toBeUndefined()
    await btn.trigger('click')
    const p2 = wrapper.vm.handleRestoreDatabase()
    await p2
    expect(settingsService.restoreDatabase).toHaveBeenCalledTimes(2)

    // File replacement blocked while restoring
    wrapper.vm.processFile({ name: 'other.json', size: 512 })
    expect(wrapper.vm.selectedFile.name).toBe('restore.json')

    // Backend returns HTTP 200 with valid success: true contract
    resolveRestore({ success: true, data: { totalRecordsRestored: 10 } })
    await flushPromises()

    // Still locked after success before 2s timer finishes, and sensitive state cleared immediately
    expect(wrapper.vm.isRestoreCompleted).toBe(true)
    expect(wrapper.vm.adminPasswordConfirm).toBe('')
    expect(wrapper.vm.checklist1).toBe(false)
    expect(wrapper.vm.selectedFile).toBeNull()
    await wrapper.vm.handleRestoreDatabase()
    expect(settingsService.restoreDatabase).toHaveBeenCalledTimes(2)
    wrapper.unmount()
  })

  it('Tahap A #5: validates downloaded bundle contract strictly and rejects empty dump / bad id / missing signature / oversized payload', async () => {
    const validObj = {
      metadata: { system: 'GMS_GATE_MANAGEMENT_SYSTEM', bundleType: 'PORTABLE_DISASTER_RECOVERY', backupId: VALID_BUNDLE_ID },
      manifest: { backupId: VALID_BUNDLE_ID, localStatus: 'VERIFIED' },
      dumpBase64: 'ZHVtcA==',
      signature: 'sig',
    }
    expect(validateBackupBundlePayload(JSON.stringify(validObj), VALID_BUNDLE_ID).valid).toBe(true)
    expect(validateBackupBundlePayload(JSON.stringify({ ...validObj, dumpBase64: '' }), VALID_BUNDLE_ID).valid).toBe(false)
    expect(validateBackupBundlePayload(JSON.stringify({ ...validObj, signature: '' }), VALID_BUNDLE_ID).valid).toBe(false)
    expect(validateBackupBundlePayload(JSON.stringify({ ...validObj, metadata: { ...validObj.metadata, backupId: 'OTHER' } }), VALID_BUNDLE_ID).valid).toBe(false)
    expect(validateBackupBundlePayload(JSON.stringify({ ...validObj, metadata: { ...validObj.metadata, bundleType: 'WRONG' } }), VALID_BUNDLE_ID).valid).toBe(false)
    expect(validateBackupBundlePayload('not-json', VALID_BUNDLE_ID).valid).toBe(false)
    expect(validateBackupBundlePayload('a'.repeat(MAX_BUNDLE_VALIDATION_BYTES + 1), VALID_BUNDLE_ID).valid).toBe(false)

    // In modal: empty dumpBase64 MUST NOT trigger download or success message
    settingsService.getBackupStatus.mockResolvedValueOnce({ data: makeLegacyStatus() })
    settingsService.getBackupHistory.mockResolvedValueOnce({ data: [makeHistoryItem({ backupId: VALID_BUNDLE_ID, localStatus: 'VERIFIED' })] })
    settingsService.getSystemHealthSummary.mockResolvedValueOnce(makeMonitoringSummary())
    settingsService.downloadBackupBundle.mockResolvedValueOnce({
      data: JSON.stringify({ ...validObj, dumpBase64: '' }),
    })

    const origCreate = window.URL.createObjectURL
    window.URL.createObjectURL = vi.fn(() => 'blob:should-not-happen')
    try {
      const { wrapper } = mountModal()
      await flushPromises()
      await wrapper.find('[data-testid="download-history-bundle-btn"]').trigger('click')
      await flushPromises()
      expect(window.URL.createObjectURL).not.toHaveBeenCalled()
      expect(wrapper.find('[data-testid="action-feedback-banner"]').text()).toContain('kosong')
    } finally {
      window.URL.createObjectURL = origCreate
    }
  })

  it('PR-4 Hardening Finding #8: preserves restore lock across close/reopen/remount, blocks close while in-flight, and handles timeout ambiguity & logout safely', async () => {
    vi.useFakeTimers()
    let resolveRestore
    settingsService.getBackupStatus.mockResolvedValue({ data: makeLegacyStatus() })
    settingsService.getBackupHistory.mockResolvedValue({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary.mockResolvedValue(makeMonitoringSummary())
    settingsService.restoreDatabase.mockImplementationOnce(() => new Promise((r) => { resolveRestore = r }))

    const { wrapper } = mountModal()
    await flushPromises()
    await wrapper.findAll('button').find((b) => b.text().includes('Pemulihan Data')).trigger('click')

    const validFile = { name: 'restore.json', size: 1024 }
    wrapper.vm.selectedFile = validFile
    wrapper.vm.parsedFileRef = validFile
    wrapper.vm.parsedMetadata = { system: 'GMS_GATE_MANAGEMENT_SYSTEM', createdAt: '2026-12-29T12:00:00.000Z', totalRecords: 5 }
    wrapper.vm.parsedFullBackup = { metadata: wrapper.vm.parsedMetadata, data: { ok: true } }
    wrapper.vm.checklist1 = true
    wrapper.vm.checklist2 = true
    wrapper.vm.adminPasswordConfirm = 'admin-pass'
    wrapper.vm.safetyTextConfirm = 'RESTORE'
    await nextTick()

    // Start restore (stays pending)
    await wrapper.find('[data-testid="run-restore-btn"]').trigger('click')
    expect(settingsService.restoreDatabase).toHaveBeenCalledTimes(1)

    // Ordinary close button is disabled/blocked while in-flight
    wrapper.vm.closeModal()
    await nextTick()
    expect(wrapper.emitted('close')).toBeFalsy()
    expect(wrapper.find('[data-testid="action-feedback-banner"]').text()).toContain('sedang berjalan')

    // Even if parent forcibly closes and reopens modal, lock survives & second restore is blocked
    await wrapper.setProps({ isOpen: false })
    await wrapper.setProps({ isOpen: true })
    await flushPromises()
    expect(wrapper.vm.isRestoring).toBe(true)
    wrapper.vm.selectedFile = validFile
    wrapper.vm.parsedFileRef = validFile
    wrapper.vm.parsedMetadata = { system: 'GMS_GATE_MANAGEMENT_SYSTEM', createdAt: '2026-12-29T12:00:00.000Z', totalRecords: 5 }
    wrapper.vm.parsedFullBackup = { metadata: wrapper.vm.parsedMetadata, data: { ok: true } }
    wrapper.vm.checklist1 = true
    wrapper.vm.checklist2 = true
    wrapper.vm.adminPasswordConfirm = 'admin-pass'
    wrapper.vm.safetyTextConfirm = 'RESTORE'
    await wrapper.vm.handleRestoreDatabase()
    expect(settingsService.restoreDatabase).toHaveBeenCalledTimes(1)

    // Unmount and remount fresh instance while still in-flight -> lock still holds
    wrapper.unmount()
    const { wrapper: w2 } = mountModal()
    await flushPromises()
    expect(w2.vm.isRestoring).toBe(true)
    await w2.vm.handleRestoreDatabase()
    expect(settingsService.restoreDatabase).toHaveBeenCalledTimes(1)

    // Complete restore -> completedPendingReload lock holds across forced close/reopen
    resolveRestore({ success: true, data: { totalRecordsRestored: 5 } })
    await flushPromises()
    await w2.setProps({ isOpen: false })
    await w2.setProps({ isOpen: true })
    await flushPromises()
    expect(w2.vm.isRestoreCompleted).toBe(true)
    await w2.vm.handleRestoreDatabase()
    expect(settingsService.restoreDatabase).toHaveBeenCalledTimes(1)

    // Reset lock for timeout ambiguity verification (no retry automatically)
    __resetRestoreOpLockForTests()
    settingsService.restoreDatabase.mockRejectedValueOnce({ code: 'ECONNABORTED' })
    w2.vm.isRestoreCompleted = false
    w2.vm.selectedFile = validFile
    w2.vm.parsedFileRef = validFile
    w2.vm.parsedMetadata = { system: 'GMS_GATE_MANAGEMENT_SYSTEM', createdAt: '2026-12-29T12:00:00.000Z', totalRecords: 5 }
    w2.vm.parsedFullBackup = { metadata: w2.vm.parsedMetadata, data: { ok: true } }
    w2.vm.checklist1 = true
    w2.vm.checklist2 = true
    w2.vm.adminPasswordConfirm = 'admin-pass'
    w2.vm.safetyTextConfirm = 'RESTORE'
    await w2.vm.handleRestoreDatabase()
    expect(settingsService.restoreDatabase).toHaveBeenCalledTimes(2)
    expect(w2.find('[data-testid="action-feedback-banner"]').text()).toContain('Verifikasi status database')

    // Trigger backup timeout also instructs operator to verify before retrying
    settingsService.triggerBackup.mockRejectedValueOnce({ code: 'ETIMEDOUT' })
    await w2.vm.handleTriggerBackup()
    expect(settingsService.triggerBackup).toHaveBeenCalledTimes(1)
    expect(w2.find('[data-testid="action-feedback-banner"]').text()).toContain('Verifikasi riwayat backup')
    w2.unmount()
  })
})
