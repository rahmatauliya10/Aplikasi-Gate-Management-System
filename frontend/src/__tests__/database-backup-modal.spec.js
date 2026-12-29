import { describe, expect, it, vi, beforeEach, afterEach } from 'vitest'
import { nextTick } from 'vue'
import { mount, flushPromises } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import DatabaseBackupModal from '../components/DatabaseBackupModal.vue'
import settingsService from '../services/settingsService'
import { useAuthStore } from '../stores/authStore'
import {
  buildManualBackupFeedback,
  createEmptyBackupStatus,
  formatBackupAgeFromMs,
  formatBackupAgeHours,
  formatBackupBytes,
  formatBackupRecordCount,
  formatBackupTimestampWib,
  getBackupTypeLabel,
  getHistoryFailureNote,
  getHistoryIntegrityLabel,
  getStatusMeta,
  resolveBackupDashboardView,
} from '../utils/backupStatus'

vi.mock('../services/settingsService', () => ({
  default: {
    getBackupStatus: vi.fn(),
    getBackupHistory: vi.fn(),
    getSystemHealthSummary: vi.fn(),
    triggerBackup: vi.fn(),
    downloadBackup: vi.fn(),
    restoreDatabase: vi.fn(),
  },
}))

const SIX_HOURS_MS = 6 * 60 * 60 * 1000

function makeMonitoringSummary(dpOverrides = {}, overallStatus = 'HEALTHY') {
  return {
    success: true,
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
            latestValidBackupId: 'gms-backup-auto-1',
            latestValidAtUtc: '2026-12-29T12:00:00.000Z',
            ageMs: 20 * 60 * 1000,
            isOverdue: false,
            overdueMs: 0,
          },
          latestValidLocalPoint: {
            backupId: 'gms-backup-auto-1',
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
    backupId: 'bkp-2026-12-29-1',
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

function mountModal(props = { isOpen: true }, setupAuth = true) {
  const pinia = createPinia()
  setActivePinia(pinia)
  const authStore = useAuthStore()
  if (setupAuth) {
    authStore.token = 'synthetic-admin-token'
    authStore.user = { id: 'admin-1', role: 'ADMIN', name: 'Admin Uji' }
  }
  const wrapper = mount(DatabaseBackupModal, {
    props,
    global: {
      plugins: [pinia],
      stubs: {
        Teleport: true,
      },
    },
  })
  return { wrapper, authStore }
}

describe('backupStatus pure helpers (PR-3)', () => {
  it('1 & 2. handles backup age values strictly (0, null, undefined, NaN, Infinity, negative)', () => {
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
    expect(formatBackupAgeFromMs(null).text).toBe('Belum diketahui')
    expect(formatBackupAgeFromMs(-1).text).toBe('Data tidak valid')
  })

  it('3. initial empty status uses UNKNOWN/null instead of PROTECTED/VERIFIED/0', () => {
    const empty = createEmptyBackupStatus()
    expect(empty.status).toBe('UNKNOWN')
    expect(empty.lastBackupAgeHours).toBeNull()
    expect(empty.lastBackupTimestamp).toBeNull()
    expect(empty.localBackupStatus).toBe('UNKNOWN')
    expect(empty.offsiteBackupStatus).toBe('UNKNOWN')
  })

  it('4-7. enforces canonical visual badge colors without false green', () => {
    for (const nonGreen of ['FAILED', 'PENDING', 'NONE', 'UNKNOWN', 'STALE', 'WEIRD_STATE']) {
      const meta = getStatusMeta(nonGreen)
      expect(meta.tone).not.toBe('emerald')
      expect(meta.badgeClass).not.toContain('emerald')
      expect(meta.solidBadgeClass).not.toContain('emerald')
    }
    expect(getStatusMeta('FAILED')).toMatchObject({ tone: 'rose', label: 'Gagal' })
    expect(getStatusMeta('PENDING')).toMatchObject({ tone: 'amber', label: 'Menunggu verifikasi' })
    expect(getStatusMeta('NONE')).toMatchObject({ tone: 'slate', label: 'Belum tersedia' })
    expect(getStatusMeta('UNKNOWN')).toMatchObject({ tone: 'slate', label: 'Belum diketahui' })
    expect(getStatusMeta('STALE')).toMatchObject({ tone: 'orange', label: 'Data kedaluwarsa' })
    expect(getStatusMeta('VERIFIED')).toMatchObject({ tone: 'emerald', label: 'Terverifikasi' })
    expect(getStatusMeta('HEALTHY')).toMatchObject({ tone: 'emerald', label: 'Sehat' })
    expect(getStatusMeta('WARNING')).toMatchObject({ tone: 'amber', label: 'Perlu perhatian' })
    expect(getStatusMeta('ACTION_REQUIRED')).toMatchObject({ tone: 'amber', label: 'Perlu tindakan' })
    expect(getStatusMeta('CRITICAL')).toMatchObject({ tone: 'rose', label: 'Kritis' })
  })

  it('18. formats timestamps in Asia/Jakarta (WIB) 24-hour format and handles unknown record count/size', () => {
    expect(formatBackupTimestampWib('2026-12-29T12:20:00.000Z')).toBe('29 Des 2026 19.20 WIB')
    expect(formatBackupTimestampWib('2026-09-23T17:30:00.000Z')).toBe('24 Sep 2026 00.30 WIB')
    expect(formatBackupTimestampWib(null)).toBe('Belum diketahui')
    expect(formatBackupRecordCount(null)).toBe('Belum diketahui')
    expect(formatBackupRecordCount({})).toBe('Belum diketahui')
    expect(formatBackupRecordCount({ a: 10, b: -1 })).toBe('Belum diketahui')
    expect(formatBackupRecordCount({ a: 10, b: 15 })).toBe('25 entri')
    expect(formatBackupBytes(null)).toBe('Belum diketahui')
    expect(formatBackupBytes(2048)).toBe('2.0 KB')
    expect(getBackupTypeLabel('AUTOMATIC_6HR')).toContain('Otomatis')
    expect(getBackupTypeLabel('MANUAL_EXPLICIT')).toBe('Manual')
    expect(getBackupTypeLabel('MANUAL_PRE_UPDATE')).toBe('Manual Pra-Update')
    expect(getBackupTypeLabel('AUTO_PRE_RESTORE')).toBe('Otomatis Pra-Restore')
  })

  it('produces accurate manual backup feedback based on actual local & NAS statuses', () => {
    expect(
      buildManualBackupFeedback({ backupId: 'B1', localStatus: 'VERIFIED', offsiteStatus: 'VERIFIED' }).type,
    ).toBe('success')
    expect(
      buildManualBackupFeedback({ backupId: 'B2', localStatus: 'VERIFIED', offsiteStatus: 'PENDING' }),
    ).toEqual({
      type: 'warning',
      text: expect.stringContaining('menunggu verifikasi'),
    })
    expect(
      buildManualBackupFeedback({ backupId: 'B3', localStatus: 'VERIFIED', offsiteStatus: 'FAILED' }),
    ).toEqual({
      type: 'warning',
      text: expect.stringContaining('NAS gagal'),
    })
    expect(
      buildManualBackupFeedback({ backupId: 'B4', localStatus: 'FAILED', offsiteStatus: 'FAILED' }).type,
    ).toBe('error')
    expect(
      buildManualBackupFeedback({ backupId: 'B5', localStatus: 'UNKNOWN', offsiteStatus: 'UNKNOWN' }).type,
    ).toBe('warning')
  })

  it('does not claim HMAC verified solely from field presence and sanitizes history failure notes', () => {
    expect(getHistoryIntegrityLabel({ checksums: { dump: 'abc' }, signature: 'sig' })).toEqual({
      status: 'PENDING',
      label: expect.stringContaining('perlu verifikasi'),
    })
    expect(getHistoryIntegrityLabel({ checksums: { dump: 'abc' } }).status).toBe('PENDING')
    expect(getHistoryIntegrityLabel({}).status).toBe('UNKNOWN')
    expect(getHistoryFailureNote({ localStatus: 'FAILED', offsiteStatus: 'FAILED' })).toContain('lokal gagal')
    expect(getHistoryFailureNote({ localStatus: 'VERIFIED', offsiteStatus: 'FAILED' })).toContain('NAS gagal')
    expect(getHistoryFailureNote({ localStatus: 'VERIFIED', offsiteStatus: 'PENDING' })).toContain('menunggu verifikasi')
  })

  it('12-15. respects PR-2 6h boundary, manual anti-masking, SAME_HOST, and unknown integrity', () => {
    // Exactly 6h -> not overdue
    const exact6h = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: makeMonitoringSummary({
        status: 'HEALTHY',
        automaticSchedule: {
          status: 'HEALTHY',
          ageMs: SIX_HOURS_MS,
          isOverdue: false,
          overdueMs: 0,
          latestValidAtUtc: '2026-12-29T06:20:00.000Z',
        },
      }).data.dimensions.dataProtection,
    })
    expect(exact6h.automaticBackup.isOverdue).toBe(false)
    expect(exact6h.overallCode).toBe('HEALTHY')

    // 6h + 1 ms -> overdue
    const overdue1ms = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: makeMonitoringSummary({
        status: 'WARNING',
        automaticSchedule: {
          status: 'WARNING',
          ageMs: SIX_HOURS_MS + 1,
          isOverdue: true,
          overdueMs: 1,
          latestValidAtUtc: '2026-12-29T06:19:59.999Z',
        },
        latestValidLocalPoint: {
          backupType: 'MANUAL_EXPLICIT',
          ageMs: 17 * 60 * 1000,
          sourceCreatedAtUtc: '2026-12-29T12:03:00.000Z',
          withinRpoWindow: true,
        },
      }).data.dimensions.dataProtection,
    })
    expect(overdue1ms.automaticBackup.isOverdue).toBe(true)
    expect(overdue1ms.overallCode).toBe('WARNING')

    // SAME_HOST copy never shown as proven independent
    const sameHost = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: makeMonitoringSummary({
        status: 'WARNING',
        independentCopy: {
          status: 'NOT_PROVEN',
          reason: 'Tujuan salinan berada pada host fisik yang sama.',
        },
      }).data.dimensions.dataProtection,
    })
    expect(sameHost.independentCopyMeta.tone).not.toBe('emerald')
    expect(sameHost.independentCopyMeta.label).toBe('Belum terbukti')

    // Unknown checksum/HMAC never shown as verified
    const unverifiedIntegrity = resolveBackupDashboardView({
      legacyStatus: makeLegacyStatus(),
      monitoringDataProtection: makeMonitoringSummary({
        status: 'UNKNOWN',
        integrity: { status: 'UNKNOWN' },
      }).data.dimensions.dataProtection,
    })
    expect(unverifiedIntegrity.integrityMeta.tone).not.toBe('emerald')
    expect(unverifiedIntegrity.overallMeta.tone).not.toBe('emerald')
  })
})

describe('DatabaseBackupModal.vue (PR-3 integration)', () => {
  beforeEach(() => {
    vi.resetAllMocks()
  })

  afterEach(() => {
    vi.useRealTimers()
  })

  it('3, 8, 18. shows loading state without fake PROTECTED, handles empty history honestly, and renders WIB times', async () => {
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
        status: 'PROTECTED',
        lastBackupAgeHours: null,
        lastBackupTimestamp: null,
        localBackupStatus: 'NONE',
        offsiteBackupStatus: 'NONE',
      }),
    })
    await flushPromises()

    expect(wrapper.find('[data-testid="backup-loading-state"]').exists()).toBe(false)
    expect(wrapper.find('[data-testid="overall-status-badge"]').text()).toContain('UNKNOWN')
    expect(wrapper.find('[data-testid="card-local-recovery-point"]').text()).toContain('Belum diketahui')
    expect(wrapper.find('[data-testid="card-local-recovery-point"]').text()).not.toContain('Baru saja')
    expect(wrapper.text()).not.toContain('Automatic 4x Daily')
    expect(wrapper.text()).toContain('Target interval 6 jam')
  })

  it('1 & 11. displays 0.0 jam for valid zero and never uses legacy lastBackupAgeHours as automatic backup age', async () => {
    settingsService.getBackupStatus.mockResolvedValueOnce({
      data: makeLegacyStatus({ lastBackupAgeHours: 0 }),
    })
    settingsService.getBackupHistory.mockResolvedValueOnce({
      data: [makeHistoryItem({ createdAt: '2026-12-29T12:20:00.000Z' })],
    })
    settingsService.getSystemHealthSummary.mockRejectedValueOnce({ response: { status: 404 } })

    const { wrapper } = mountModal()
    await flushPromises()

    expect(wrapper.find('[data-testid="card-local-recovery-point"]').text()).toContain('0.0 jam / Baru saja')
    // Automatic backup card must stay UNKNOWN when PR-2 is disabled (never inferred from legacy field!)
    expect(wrapper.find('[data-testid="card-auto-backup"]').text()).toContain('Belum diketahui')
    expect(wrapper.text()).toContain('29 Des 2026 19.20 WIB')
    // Feature flag disabled (404) must NOT break the backup modal
    expect(wrapper.find('[data-testid="backup-load-error"]').exists()).toBe(false)
    expect(wrapper.find('[data-testid="monitoring-notice"]').text()).toContain('nonaktif')
  })

  it('11 & 13. shows manual backup does not mask overdue automatic backup from PR-2', async () => {
    settingsService.getBackupStatus.mockResolvedValueOnce({
      data: makeLegacyStatus({ lastBackupAgeHours: 0.3 }),
    })
    settingsService.getBackupHistory.mockResolvedValueOnce({
      data: [
        makeHistoryItem({
          backupId: 'bkp-manual-1903',
          backupType: 'MANUAL_EXPLICIT',
          createdAt: '2026-12-29T12:03:00.000Z',
        }),
        makeHistoryItem({
          backupId: 'bkp-auto-1308',
          backupType: 'AUTOMATIC_6HR',
          createdAt: '2026-12-29T06:08:00.000Z',
        }),
      ],
    })
    settingsService.getSystemHealthSummary.mockResolvedValueOnce(
      makeMonitoringSummary(
        {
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
          independentCopy: {
            status: 'NOT_PROVEN',
            reason: 'Salinan independen belum terbukti.',
          },
        },
        'ACTION_REQUIRED',
      ),
    )

    const { wrapper } = mountModal()
    await flushPromises()

    expect(wrapper.find('[data-testid="overall-status-badge"]').text()).toContain('WARNING')
    expect(wrapper.find('[data-testid="overall-status-badge"]').classes().join(' ')).not.toContain('emerald')
    expect(wrapper.find('[data-testid="auto-overdue-badge"]').exists()).toBe(true)
    expect(wrapper.find('[data-testid="card-auto-backup"]').text()).toContain('12 menit')
    expect(wrapper.find('[data-testid="card-auto-backup"]').text()).toContain('29 Des 2026 13.08 WIB')
    expect(wrapper.find('[data-testid="card-local-recovery-point"]').text()).toContain('0.3 jam')
    expect(wrapper.find('[data-testid="card-independent-copy"]').text()).toContain('Belum terbukti')
    expect(wrapper.text()).toContain('Usulan RTO 30 menit belum disetujui')
  })

  it('4, 5, 6. renders FAILED, PENDING, and UNKNOWN history badges without green classes', async () => {
    settingsService.getBackupStatus.mockResolvedValueOnce({
      data: makeLegacyStatus({
        status: 'DEGRADED',
        localBackupStatus: 'FAILED',
        offsiteBackupStatus: 'PENDING',
      }),
    })
    settingsService.getBackupHistory.mockResolvedValueOnce({
      data: [
        makeHistoryItem({
          backupId: 'bkp-bad',
          localStatus: 'FAILED',
          offsiteStatus: 'PENDING',
          recordCounts: null,
          checksums: null,
        }),
        makeHistoryItem({
          backupId: 'bkp-unk',
          localStatus: 'UNKNOWN',
          offsiteStatus: 'FAILED',
        }),
      ],
    })
    settingsService.getSystemHealthSummary.mockRejectedValueOnce({ response: { status: 404 } })

    const { wrapper } = mountModal()
    await flushPromises()

    const rows = wrapper.findAll('tbody tr')
    expect(rows.length).toBe(2)
    expect(rows[0].text()).toContain('Gagal')
    expect(rows[0].text()).toContain('Menunggu verifikasi')
    expect(rows[0].text()).toContain('Belum diketahui')
    // No emerald class on FAILED/PENDING/UNKNOWN cells
    expect(rows[0].html()).not.toContain('bg-emerald-100')
    expect(rows[1].html()).not.toContain('bg-emerald-100')
  })

  it('9, 10, 17. shows error & retry on API failure, and handles 401/403 monitoring errors safely', async () => {
    settingsService.getBackupStatus
      .mockRejectedValueOnce({ response: { status: 500 } })
      .mockResolvedValueOnce({ data: makeLegacyStatus() })
    settingsService.getBackupHistory
      .mockRejectedValueOnce({ response: { status: 500 } })
      .mockResolvedValueOnce({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary
      .mockRejectedValueOnce({ response: { status: 403 } })
      .mockResolvedValueOnce({ response: { status: 401 } })
      .mockResolvedValueOnce(makeMonitoringSummary())

    const { wrapper } = mountModal()
    await flushPromises()

    expect(wrapper.find('[data-testid="backup-load-error"]').exists()).toBe(true)
    expect(wrapper.find('[data-testid="monitoring-notice"]').text()).toContain('otorisasi ADMIN')

    await wrapper.find('[data-testid="retry-load-btn"]').trigger('click')
    await flushPromises()

    expect(wrapper.find('[data-testid="backup-load-error"]').exists()).toBe(false)
    expect(wrapper.find('[data-testid="card-local-status"]').text()).toContain('Terverifikasi')
  })

  it('17b. handles 401 on monitoring summary cleanly', async () => {
    settingsService.getBackupStatus.mockResolvedValueOnce({ data: makeLegacyStatus() })
    settingsService.getBackupHistory.mockResolvedValueOnce({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary.mockRejectedValueOnce({ response: { status: 401 } })

    const { wrapper } = mountModal()
    await flushPromises()

    expect(wrapper.find('[data-testid="monitoring-notice"]').text()).toContain('Sesi login')
  })

  it('ignores stale out-of-order responses when a newer request resolves first', async () => {
    let resolveOld
    let resolveNew
    settingsService.getBackupStatus
      .mockImplementationOnce(() => new Promise((r) => { resolveOld = r }))
      .mockImplementationOnce(() => new Promise((r) => { resolveNew = r }))
    settingsService.getBackupHistory
      .mockResolvedValueOnce({ data: [] })
      .mockResolvedValueOnce({ data: [makeHistoryItem({ backupId: 'bkp-fresh' })] })
    settingsService.getSystemHealthSummary
      .mockRejectedValueOnce({ response: { status: 404 } })
      .mockResolvedValueOnce(makeMonitoringSummary())

    const { wrapper } = mountModal()
    // Trigger a newer refresh before the first finishes
    wrapper.vm.loadData()
    resolveNew({ data: makeLegacyStatus({ storagePercent: 19 }) })
    await flushPromises()

    resolveOld({ data: makeLegacyStatus({ storagePercent: 99, status: 'CRITICAL' }) })
    await flushPromises()

    expect(wrapper.find('[data-testid="card-storage"]').text()).toContain('19% terpakai')
    expect(wrapper.find('[data-testid="overall-status-badge"]').text()).toContain('HEALTHY')
  })

  it('19 & 20. clears sensitive state on close/logout and preserves manual backup, download, and restore protections', async () => {
    settingsService.getBackupStatus.mockResolvedValue({ data: makeLegacyStatus() })
    settingsService.getBackupHistory.mockResolvedValue({ data: [makeHistoryItem()] })
    settingsService.getSystemHealthSummary.mockResolvedValue(makeMonitoringSummary())
    settingsService.triggerBackup.mockResolvedValueOnce({
      data: { backupId: 'BKP-MANUAL-1', localStatus: 'VERIFIED', offsiteStatus: 'PENDING' },
    })
    settingsService.downloadBackup.mockResolvedValueOnce({
      data: '{"ok":true}',
      headers: { 'content-disposition': 'attachment; filename="test.json"' },
    })

    const origCreateObjectURL = window.URL.createObjectURL
    const origRevokeObjectURL = window.URL.revokeObjectURL
    window.URL.createObjectURL = vi.fn(() => 'blob:mock')
    window.URL.revokeObjectURL = vi.fn()

    const { wrapper, authStore } = mountModal()
    await flushPromises()

    // Trigger backup -> pending NAS warning (NOT false local+NAS success)
    const buttons = wrapper.findAll('button')
    await buttons.find((b) => b.text().includes('Backup Now')).trigger('click')
    await flushPromises()
    expect(settingsService.triggerBackup).toHaveBeenCalledWith('MANUAL_EXPLICIT')
    expect(wrapper.find('[data-testid="action-feedback-banner"]').text()).toContain('menunggu verifikasi')

    // Download backup
    await wrapper.findAll('button').find((b) => b.text().includes('Export JSON')).trigger('click')
    await flushPromises()
    expect(settingsService.downloadBackup).toHaveBeenCalled()

    // Restore tab keeps checklist + password + RESTORE text protection
    await wrapper.findAll('button').find((b) => b.text().includes('Pemulihan Data')).trigger('click')
    wrapper.vm.selectedFile = { name: 'official.json', size: 2048 }
    wrapper.vm.parsedMetadata = {
      system: 'GMS_GATE_MANAGEMENT_SYSTEM',
      createdAt: '2026-12-29T12:00:00.000Z',
      createdBy: { name: 'Admin Uji' },
      totalRecords: 50,
      checksum: 'abcdef1234567890',
    }
    wrapper.vm.parsedFullBackup = { metadata: wrapper.vm.parsedMetadata, data: {} }
    wrapper.vm.checklist1 = true
    wrapper.vm.checklist2 = true
    wrapper.vm.adminPasswordConfirm = 'secret-pass'
    wrapper.vm.safetyTextConfirm = 'RESTORE'
    await flushPromises()

    const restoreBtn = wrapper.findAll('button').find((b) => b.text().includes('Jalankan Restore Database'))
    expect(restoreBtn.exists()).toBe(true)
    expect(restoreBtn.attributes('disabled')).toBeUndefined()

    // Logout clears sensitive password, file, and backup data immediately
    authStore.token = null
    authStore.user = null
    await flushPromises()
    expect(wrapper.vm.adminPasswordConfirm).toBe('')
    expect(wrapper.vm.safetyTextConfirm).toBe('')
    expect(wrapper.vm.selectedFile).toBeNull()
    expect(wrapper.vm.backupHistory).toEqual([])

    // Close modal emits close and stays clean
    await wrapper.setProps({ isOpen: false })
    await flushPromises()
    expect(wrapper.vm.systemStatus.status).toBe('UNKNOWN')

    window.URL.createObjectURL = origCreateObjectURL
    window.URL.revokeObjectURL = origRevokeObjectURL
  })
})
