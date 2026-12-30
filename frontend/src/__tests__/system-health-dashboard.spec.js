import { nextTick } from 'vue'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { flushPromises, mount } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import SystemHealthDashboard from '../views/SystemHealthDashboard.vue'
import systemHealthService from '../services/systemHealthService'
import { useAuthStore } from '../stores/authStore'
import { resolveBackupDashboardView } from '../utils/backupStatus'
import {
  buildReleaseView,
  buildServiceRows,
  buildSvgTrendSegments,
  classifySourceState,
  isSystemHealthFeatureEnabled,
  mapSystemHealthApiError,
  normalizeEventsPayload,
  normalizeSummaryPayload,
  normalizeTrendsPayload,
  parseRetryAfterSeconds,
} from '../utils/systemHealth'

vi.mock('../services/systemHealthService', () => ({
  default: {
    getSummary: vi.fn(),
    getTrends: vi.fn(),
    getEvents: vi.fn(),
  },
}))

const VALID_SHA = 'a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2'

function makeHealthySummaryResponse(overrides = {}) {
  const overrideData = overrides.data || {}
  const overrideDims = overrideData.dimensions || {}
  return {
    success: true,
    meta: {
      schemaVersion: '1.0.0',
      generatedAtUtc: '2026-12-29T12:20:00.000Z',
      cached: false,
      snapshotFetchedAtUtc: '2026-12-29T12:20:00.000Z',
      readOnly: true,
      sourceState: 'OK',
      historyState: 'OK',
      dataQuality: {
        overall: 'HEALTHY',
        snapshotProvider: 'OK',
        historyStore: 'OK',
        corruptRecordCount: 0,
        rejectedBackupRecordCount: 0,
        missingCriticalSourceIds: [],
      },
      ...(overrides.meta || {}),
    },
    data: {
      overallStatus: 'HEALTHY',
      overallReason: 'Layanan, backup otomatis, integritas, dan sumber kritis sehat.',
      priority: 'NONE',
      topImpact: null,
      ...overrideData,
      dimensions: {
        services: {
          status: 'HEALTHY',
          coreServicesRunning: { value: 4, total: 4, unit: 'service' },
          oneShotJobs: [
            { logicalId: 'db-migrator', status: 'COMPLETED', exitCode: 0, expectedOneShot: true },
          ],
          apiLatencyP95: {
            value: 112,
            unit: 'ms',
            trafficState: 'ACTIVE',
            label: '112 ms',
            businessRequestCount: 240,
            probeRequestCount: 15,
          },
          uploadReadinessEvidence: {
            status: 'HEALTHY',
            writable: true,
            measuredAtUtc: '2026-12-29T12:19:00.000Z',
            validUntilUtc: '2026-12-29T12:25:00.000Z',
          },
          maintenanceActive: false,
        },
        dataProtection: {
          status: 'HEALTHY',
          priority: 'NONE',
          noAutoRestore: true,
          automaticSchedule: {
            status: 'HEALTHY',
            latestAttemptAtUtc: '2026-12-29T12:00:00.000Z',
            latestAttemptResult: 'VERIFIED',
            latestAttemptFailed: false,
            latestValidAtUtc: '2026-12-29T12:00:00.000Z',
            ageMs: 20 * 60 * 1000,
            isOverdue: false,
            overdueMs: 0,
          },
          latestValidLocalPoint: {
            backupType: 'AUTOMATIC_6HR',
            sourceCreatedAtUtc: '2026-12-29T12:00:00.000Z',
            ageMs: 20 * 60 * 1000,
            withinRpoWindow: true,
          },
          backupFailure: { failureVisible: false, latestAutoAttemptFailed: false, failedAtUtc: null },
          integrity: { status: 'VERIFIED' },
          independentCopy: {
            status: 'PROVEN',
            matchedChecks: {
              itLocationSeparate: true,
              backupIdMatch: true,
              sourceTimestampMatch: true,
              destinationIntegrityVerified: true,
              verificationTimeValid: true,
            },
          },
          rtoGovernance: {
            actualRestoreDuration: { status: 'PASSED', testedAtUtc: '2026-12-28T05:00:00.000Z', value: 145 },
          },
        },
        releaseIdentity: {
          activePointerSha: VALID_SHA,
          releaseManifestSha: VALID_SHA,
          runningDigestMatch: 'MATCH',
          status: 'HEALTHY',
          backupManifestVersionIgnored: true,
        },
        ...overrideDims,
      },
    },
  }
}

function makeTrendsResponse(series = [], metaOverrides = {}) {
  return {
    success: true,
    meta: {
      requestedRange: '24h',
      availableFromUtc: series.length ? '2026-12-29T11:00:00.000Z' : null,
      availableToUtc: series.length ? '2026-12-29T12:00:00.000Z' : null,
      sourceState: 'OK',
      probeTrafficExcluded: true,
      ...metaOverrides,
    },
    data: { series },
  }
}

function makeEventsResponse(items = [], pagination = { page: 1, limit: 20, totalItems: 0, totalPages: 0 }, metaOverrides = {}) {
  return {
    success: true,
    meta: {
      sourceState: 'OK',
      pagination,
      readOnly: true,
      actionsDeferred: ['ACKNOWLEDGE', 'RESOLVE'],
      ...metaOverrides,
    },
    data: { items },
  }
}

const mountedWrappers = []

function mountDashboard({ role = 'ADMIN', authenticated = true, flag = 'true', userId = 'user-1' } = {}) {
  vi.stubEnv('VITE_SYSTEM_HEALTH_ENABLED', flag)
  const pinia = createPinia()
  setActivePinia(pinia)
  const authStore = useAuthStore()
  if (authenticated) {
    authStore.token = 'synthetic-token'
    authStore.user = { id: userId, role, name: 'Test User' }
  }
  const wrapper = mount(SystemHealthDashboard, {
    global: {
      plugins: [pinia],
      stubs: {
        PageHeader: { template: '<div><slot /></div>' },
      },
    },
  })
  mountedWrappers.push(wrapper)
  return { wrapper, authStore }
}

describe('systemHealth pure helpers (PR-4 + Final Hardening)', () => {
  it('defaults feature flag to false when unset or non-true', () => {
    expect(isSystemHealthFeatureEnabled(undefined)).toBe(false)
    expect(isSystemHealthFeatureEnabled('')).toBe(false)
    expect(isSystemHealthFeatureEnabled('false')).toBe(false)
    expect(isSystemHealthFeatureEnabled('1')).toBe(false)
    expect(isSystemHealthFeatureEnabled('true')).toBe(true)
  })

  it('maps HTTP errors (401, 403, 404, 429 with Retry-After, timeout, network) cleanly without raw leaks', () => {
    expect(mapSystemHealthApiError({ response: { status: 401 } })).toMatchObject({ code: 'UNAUTHORIZED', stopPolling: true, revokeAccess: true })
    expect(mapSystemHealthApiError({ response: { status: 403 } })).toMatchObject({ code: 'FORBIDDEN', stopPolling: true, revokeAccess: true })
    expect(mapSystemHealthApiError({ response: { status: 404 } })).toMatchObject({ code: 'DISABLED', stopPolling: true, revokeAccess: true })

    const rl = mapSystemHealthApiError({ response: { status: 429, headers: { 'retry-after': '45' } } })
    expect(rl).toMatchObject({ code: 'RATE_LIMITED', stopPolling: false, revokeAccess: false, retryAfterSec: 45 })
    expect(rl.message).toContain('45 detik')

    expect(parseRetryAfterSeconds({ 'Retry-After': '120' })).toBe(120)
    expect(parseRetryAfterSeconds({ 'retry-after': 'invalid' })).toBeNull()
    expect(mapSystemHealthApiError({ code: 'ECONNABORTED' })).toMatchObject({ code: 'TIMEOUT', stopPolling: false, revokeAccess: false })
    expect(mapSystemHealthApiError(new Error('secret-stack')).message).not.toContain('secret-stack')
  })

  it('Finding #1: enforces overall status consistency across conflicting or incomplete dimensions', () => {
    expect(normalizeSummaryPayload(null).ok).toBe(false)
    expect(normalizeSummaryPayload({ success: false }).ok).toBe(false)

    const healthy = normalizeSummaryPayload(makeHealthySummaryResponse())
    expect(healthy.ok).toBe(true)
    expect(healthy.value.overallStatus).toBe('HEALTHY')

    // dataQuality STALE prevents HEALTHY
    const staleDq = makeHealthySummaryResponse({
      meta: { dataQuality: { overall: 'STALE', corruptRecordCount: 0, rejectedBackupRecordCount: 0 } },
    })
    expect(normalizeSummaryPayload(staleDq).value.overallStatus).toBe('STALE')

    // dataQuality HEALTHY but dataProtection CRITICAL -> MUST preserve CRITICAL
    const critConflict = makeHealthySummaryResponse({
      data: {
        overallStatus: 'HEALTHY',
        dimensions: {
          dataProtection: { status: 'CRITICAL' },
        },
      },
    })
    expect(normalizeSummaryPayload(critConflict).value.overallStatus).toBe('CRITICAL')

    // Missing required dimensions -> MUST NOT claim HEALTHY
    const missingDims = makeHealthySummaryResponse()
    delete missingDims.data.dimensions.services
    expect(normalizeSummaryPayload(missingDims).value.overallStatus).toBe('UNKNOWN')

    // Incomplete dataProtection HEALTHY claim -> MUST NOT claim HEALTHY
    const partialBackup = makeHealthySummaryResponse({
      data: {
        overallStatus: 'HEALTHY',
        dimensions: {
          dataProtection: { status: 'HEALTHY' },
        },
      },
    })
    expect(normalizeSummaryPayload(partialBackup).value.overallStatus).not.toBe('HEALTHY')

    // sourceState ERROR while overallStatus HEALTHY -> MUST NOT claim HEALTHY
    const badSource = makeHealthySummaryResponse({
      meta: { sourceState: 'ERROR' },
    })
    expect(normalizeSummaryPayload(badSource).value.overallStatus).toBe('UNKNOWN')

    // P1 priority or migrator FAILED overrides non-critical overallStatus to CRITICAL
    const p1Conflict = makeHealthySummaryResponse({
      data: {
        overallStatus: 'WARNING',
        priority: 'P1',
      },
    })
    expect(normalizeSummaryPayload(p1Conflict).value.overallStatus).toBe('CRITICAL')
  })

  it('Finding #7: evaluates migrator status strictly (FAILED / non-zero exitCode -> CRITICAL before RUNNING -> WARNING)', () => {
    const ok = buildServiceRows(makeHealthySummaryResponse().data.dimensions.services)
    expect(ok.coreSummaryText).toBe('4 dari 4 layanan inti aktif')
    expect(ok.migratorRows[0].label).toContain('Normal')
    expect(ok.coreRows).toHaveLength(4)
    expect(ok.coreRows[0].statusMeta.code).toBe('UNKNOWN')

    const matrix = buildServiceRows({
      status: 'HEALTHY',
      coreServicesRunning: { value: 4, total: 4 },
      oneShotJobs: [
        { logicalId: 'running-exit-1', status: 'RUNNING', exitCode: 1 },
        { logicalId: 'running-active', status: 'RUNNING', exitCode: null },
        { logicalId: 'failed-null', status: 'FAILED', exitCode: null },
        { logicalId: 'completed-ok', status: 'COMPLETED', exitCode: 0 },
        { logicalId: 'incomplete', status: 'COMPLETED', exitCode: null },
      ],
      apiLatencyP95: { value: null, trafficState: 'NO_TRAFFIC', businessRequestCount: 0, probeRequestCount: 5 },
    })
    expect(matrix.migratorRows[0].statusMeta.code).toBe('CRITICAL')
    expect(matrix.migratorRows[0].label).toContain('exit code 1')
    expect(matrix.migratorRows[1].statusMeta.code).toBe('WARNING')
    expect(matrix.migratorRows[2].statusMeta.code).toBe('CRITICAL')
    expect(matrix.migratorRows[3].statusMeta.code).toBe('HEALTHY')
    expect(matrix.migratorRows[4].statusMeta.code).toBe('UNKNOWN')
    expect(matrix.latency.valueText).toBe('Tidak ada trafik bisnis')
  })

  it('Finding #2: classifies source states explicitly for trends and events', () => {
    expect(classifySourceState('OK').isHealthy).toBe(true)
    for (const s of ['ERROR', 'TIMEOUT', 'INVALID_DATA', 'CORRUPT_STATE', 'SOMETHING_ELSE']) {
      expect(classifySourceState(s).isDegraded).toBe(true)
    }

    const errTrends = normalizeTrendsPayload(makeTrendsResponse([], { sourceState: 'ERROR' }))
    expect(errTrends.ok).toBe(true)
    expect(errTrends.value.sourceMeta.code).toBe('ERROR')
    expect(errTrends.value.sourceMeta.isDegraded).toBe(true)

    const partialEvents = normalizeEventsPayload(makeEventsResponse(
      [null, { eventId: '' }, { eventId: 'E1', priority: 'P1', state: 'OPEN', reason: 'Kritis', detectionDelaySec: { known: true, value: 5 } }],
      { page: 1, limit: 20, totalItems: 1, totalPages: 1 },
      { sourceState: 'CORRUPT_STATE' },
    ))
    expect(partialEvents.ok).toBe(true)
    expect(partialEvents.value.sourceMeta.code).toBe('CORRUPT_STATE')
    expect(partialEvents.value.rejectedCount).toBe(2)
    expect(partialEvents.value.isPartial).toBe(true)
    expect(partialEvents.value.items[0].detectionDelayText).toBe('5 detik')
  })

  it('builds release view without static fake version and handles SVG NO_TRAFFIC gaps', () => {
    const rel = buildReleaseView({ activePointerSha: 'bad-sha', releaseManifestSha: VALID_SHA, runningDigestMatch: 'MISMATCH', status: 'WARNING', backupManifestVersionIgnored: true }, null)
    expect(rel.activePointerSha).toBeNull()
    expect(rel.releaseManifestSha).toBe(VALID_SHA)
    expect(rel.runningDigestLabel).toBe('Tidak cocok')
    expect(rel.appVersionText).toContain('Belum tersedia')

    const noDataChart = buildSvgTrendSegments([
      { ms: 1000, value: null, labelWib: 't1' },
      { ms: 2000, value: null, labelWib: 't2' },
    ])
    expect(noDataChart.hasNumericData).toBe(false)
    expect(noDataChart.segments).toHaveLength(0)

    const gapChart = buildSvgTrendSegments([
      { ms: 1000, value: 10, labelWib: 't1' },
      { ms: 2000, value: 20, labelWib: 't2' },
      { ms: 3000, value: null, labelWib: 't3' },
      { ms: 4000, value: 30, labelWib: 't4' },
      { ms: 5000, value: 40, labelWib: 't5' },
    ])
    expect(gapChart.hasNumericData).toBe(true)
    expect(gapChart.segments).toHaveLength(2)
  })
})

describe('SystemHealthDashboard.vue (PR-4 integration + Final Hardening)', () => {
  beforeEach(() => {
    vi.resetAllMocks()
    vi.unstubAllEnvs()
    localStorage.clear()
    sessionStorage.clear()
    Object.defineProperty(document, 'hidden', { value: false, configurable: true })
  })

  afterEach(() => {
    while (mountedWrappers.length > 0) {
      const w = mountedWrappers.pop()
      try { w.unmount() } catch {}
    }
    vi.useRealTimers()
    vi.unstubAllEnvs()
  })

  it('blocks access when feature flag is default false or user is non-ADMIN (zero API calls)', async () => {
    const { wrapper: disabledWrap } = mountDashboard({ flag: 'false', role: 'ADMIN' })
    await flushPromises()
    expect(disabledWrap.find('[data-testid="sh-feature-disabled"]').exists()).toBe(true)
    expect(systemHealthService.getSummary).not.toHaveBeenCalled()

    const { wrapper: secWrap } = mountDashboard({ flag: 'true', role: 'SECURITY' })
    await flushPromises()
    expect(secWrap.find('[data-testid="sh-access-denied"]').exists()).toBe(true)
    expect(systemHealthService.getSummary).not.toHaveBeenCalled()
  })

  it('renders HEALTHY complete dashboard, all 5 tabs, and writes nothing to Web Storage', async () => {
    systemHealthService.getSummary.mockResolvedValueOnce(makeHealthySummaryResponse())
    systemHealthService.getTrends.mockResolvedValueOnce(makeTrendsResponse([
      {
        logicalId: 'api-p95',
        label: 'Latensi API P95',
        unit: 'ms',
        sourceId: 'app-telemetry',
        points: [
          { measuredAtUtc: '2026-12-29T11:50:00.000Z', value: 95, trafficState: 'ACTIVE', sampleCount: 10 },
          { measuredAtUtc: '2026-12-29T12:00:00.000Z', value: 112, trafficState: 'ACTIVE', sampleCount: 12 },
        ],
      },
    ]))
    systemHealthService.getEvents.mockResolvedValueOnce(makeEventsResponse([]))

    const { wrapper } = mountDashboard()
    await flushPromises()

    expect(wrapper.find('[data-testid="sh-overall-badge"]').text()).toContain('HEALTHY')
    expect(wrapper.find('[data-testid="sh-dq-badge"]').text()).toContain('HEALTHY')
    expect(localStorage.length).toBe(0)
    expect(sessionStorage.length).toBe(0)

    await wrapper.find('[data-testid="sh-tab-layanan"]').trigger('click')
    expect(wrapper.text()).toContain('4 dari 4 layanan inti aktif')
    expect(wrapper.text()).toContain('Normal (Selesai, exit code 0)')

    await wrapper.find('[data-testid="sh-tab-backup"]').trigger('click')
    expect(wrapper.text()).toContain('Target RPO Resmi')
    expect(wrapper.text()).toContain('Usulan RTO 30 menit belum disetujui')
    expect(wrapper.text()).not.toContain('Jalankan Restore')
    expect(wrapper.find('[data-testid="sh-backup-local-nas-card"]').text()).toContain('tidak mengklaim NAS terverifikasi')

    await wrapper.find('[data-testid="sh-tab-kejadian"]').trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('Tidak ada kejadian yang tercatat')
    expect(wrapper.text()).toContain('ACKNOWLEDGE & RESOLVE belum tersedia')

    await wrapper.find('[data-testid="sh-tab-rilis"]').trigger('click')
    expect(wrapper.text()).toContain(VALID_SHA)
  })

  it('Finding #2: distinguishes HTTP 200 sourceState ERROR/TIMEOUT/CORRUPT_STATE from empty history', async () => {
    systemHealthService.getSummary.mockResolvedValueOnce(makeHealthySummaryResponse())
    systemHealthService.getTrends.mockResolvedValueOnce(makeTrendsResponse([], { sourceState: 'ERROR' }))
    systemHealthService.getEvents
      .mockResolvedValueOnce(makeEventsResponse([], { page: 1, limit: 20, totalItems: 0, totalPages: 0 }, { sourceState: 'ERROR' }))
      .mockResolvedValueOnce(makeEventsResponse(
        [{ eventId: 'E1', priority: 'P2', state: 'OPEN', reason: 'Parsial valid' }],
        { page: 1, limit: 20, totalItems: 1, totalPages: 1 },
        { sourceState: 'CORRUPT_STATE' },
      ))

    const { wrapper } = mountDashboard()
    await flushPromises()

    expect(wrapper.find('[data-testid="sh-trends-source-warning"]').text()).toContain('ERROR')
    expect(wrapper.find('[data-testid="sh-trends-empty"]').text()).not.toContain('belum tersedia')

    await wrapper.find('[data-testid="sh-tab-kejadian"]').trigger('click')
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-events-source-warning"]').text()).toContain('ERROR')
    expect(wrapper.find('[data-testid="sh-events-empty-cell"]').text()).not.toContain('Tidak ada kejadian yang tercatat')

    await wrapper.find('[data-testid="sh-events-source-retry"]').trigger('click')
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-events-source-warning"]').text()).toContain('CORRUPT_STATE')
    expect(wrapper.text()).toContain('Parsial valid')
  })

  it('Finding #3: clears all data on 401/403/404 and disables toggle/tab re-polling; keeps stale data visibly marked on timeout/429', async () => {
    vi.useFakeTimers()
    // 1. Load healthy first, then hit timeout -> preserves previous data, banner MUST NOT remain green HEALTHY
    systemHealthService.getSummary
      .mockResolvedValueOnce(makeHealthySummaryResponse())
      .mockRejectedValueOnce({ code: 'ECONNABORTED' })
      .mockRejectedValueOnce({ response: { status: 429, headers: { 'retry-after': '120' } } })
      .mockRejectedValueOnce({ response: { status: 403 } })
    systemHealthService.getTrends.mockResolvedValue(makeTrendsResponse([]))

    const { wrapper } = mountDashboard()
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-overall-badge"]').text()).toContain('HEALTHY')

    // Timeout keeps last data with STALE warning & non-green banner
    await wrapper.find('[data-testid="sh-manual-refresh"]').trigger('click')
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-stale-warning"]').exists()).toBe(true)
    expect(wrapper.find('[data-testid="sh-overall-badge"]').text()).toContain('STALE')

    // 429 respects Retry-After (120s backoff skips the 60s poll tick)
    await wrapper.find('[data-testid="sh-manual-refresh"]').trigger('click')
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-summary-error"]').text()).toContain('120 detik')
    const callsBeforeBackoffTick = systemHealthService.getSummary.mock.calls.length
    vi.advanceTimersByTime(60_000)
    await flushPromises()
    expect(systemHealthService.getSummary.mock.calls.length).toBe(callsBeforeBackoffTick)

    // Advance past 120s Retry-After window (60s already elapsed above), then 403 clears ALL data & stops polling
    vi.advanceTimersByTime(61_000)
    await nextTick()
    await wrapper.find('[data-testid="sh-manual-refresh"]').trigger('click')
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-overall-banner"]').exists()).toBe(false)
    expect(wrapper.find('[data-testid="sh-summary-error"]').text()).toContain('ADMIN')
    expect(wrapper.find('[data-testid="sh-toggle-polling"]').attributes('disabled')).toBeDefined()

    const callsAfter403 = systemHealthService.getSummary.mock.calls.length
    await wrapper.find('[data-testid="sh-tab-kejadian"]').trigger('click')
    await flushPromises()
    expect(systemHealthService.getEvents).not.toHaveBeenCalled()
    vi.advanceTimersByTime(180_000)
    await flushPromises()
    expect(systemHealthService.getSummary.mock.calls.length).toBe(callsAfter403)
  })

  it('Finding #5: separates valid automatic backup (18:20 / 1 jam) from failed auto attempt (19:15) and manual failure', async () => {
    const evalResp = makeHealthySummaryResponse({
      meta: { generatedAtUtc: '2026-12-29T12:20:00.000Z' },
      data: {
        overallStatus: 'WARNING',
        priority: 'P2',
        dimensions: {
          dataProtection: {
            status: 'WARNING',
            priority: 'P2',
            automaticSchedule: {
              status: 'WARNING',
              latestValidAtUtc: '2026-12-29T11:20:00.000Z', // 18:20 WIB
              ageMs: 60 * 60 * 1000, // 1 jam
              latestAttemptAtUtc: '2026-12-29T12:15:00.000Z', // 19:15 WIB
              latestAttemptResult: 'FAILED',
              latestAttemptFailed: true,
              isOverdue: false,
              overdueMs: 0,
            },
            latestValidLocalPoint: {
              backupType: 'AUTOMATIC_6HR',
              sourceCreatedAtUtc: '2026-12-29T11:20:00.000Z',
              ageMs: 60 * 60 * 1000,
              withinRpoWindow: true,
            },
            backupFailure: {
              failureVisible: true,
              latestAutoAttemptFailed: true,
              backupType: 'AUTOMATIC_6HR',
              failedAtUtc: '2026-12-29T12:15:00.000Z',
            },
            integrity: { status: 'UNKNOWN' },
            independentCopy: { status: 'NOT_PROVEN' },
          },
        },
      },
    })

    systemHealthService.getSummary.mockResolvedValueOnce(evalResp)
    systemHealthService.getTrends.mockResolvedValueOnce(makeTrendsResponse([]))

    const { wrapper } = mountDashboard()
    await flushPromises()
    await wrapper.find('[data-testid="sh-tab-backup"]').trigger('click')

    const validCard = wrapper.find('[data-testid="sh-backup-auto-valid-card"]').text()
    expect(validCard).toContain('1 jam')
    expect(validCard).toContain('18.20 WIB')
    expect(validCard).not.toContain('19.15 WIB')

    const attemptCard = wrapper.find('[data-testid="sh-backup-auto-attempt-card"]').text()
    expect(attemptCard).toContain('19.15 WIB')
    expect(attemptCard).toContain('Gagal')

    // Manual failure in backupFailure surfaces as latest manual attempt FAILED
    const manualFailView = resolveBackupDashboardView({
      monitoringDataProtection: {
        status: 'WARNING',
        backupFailure: {
          failureVisible: true,
          latestAutoAttemptFailed: false,
          backupType: 'MANUAL_EXPLICIT',
          failedAtUtc: '2026-12-29T12:18:00.000Z',
        },
      },
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
    })
    expect(manualFailView.latestManualAttempt.status).toBe('FAILED')
    expect(manualFailView.activeFailure.kind).toBe('MANUAL')

    // Existing overdue separation scenario: auto 13:08 WIB, manual 19:03 WIB, eval 19:20 WIB
    const overdueView = resolveBackupDashboardView({
      monitoringDataProtection: {
        status: 'WARNING',
        automaticSchedule: {
          status: 'WARNING',
          latestValidAtUtc: '2026-12-29T06:08:00.000Z',
          ageMs: (6 * 60 + 12) * 60 * 1000,
          isOverdue: true,
          overdueMs: 12 * 60 * 1000,
          latestAttemptAtUtc: '2026-12-29T06:08:00.000Z',
          latestAttemptResult: 'VERIFIED',
          latestAttemptFailed: false,
        },
        latestValidLocalPoint: {
          backupType: 'MANUAL_EXPLICIT',
          sourceCreatedAtUtc: '2026-12-29T12:03:00.000Z',
          ageMs: 17 * 60 * 1000,
          withinRpoWindow: true,
        },
        integrity: { status: 'VERIFIED' },
        independentCopy: { status: 'NOT_PROVEN' },
      },
      monitoringDataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0 },
    })
    expect(overdueView.automaticBackup.age.text).toBe('6 jam 12 menit')
    expect(overdueView.automaticBackup.overdueText).toBe('12 menit')
    expect(overdueView.localRecoveryPoint.age.text).toBe('17 menit')
    expect(overdueView.overallCode).toBe('WARNING')
  })

  it('Finding #6: auto-refresh updates summary + active tab only, preserving filters/pagination, and refreshes on tab visible', async () => {
    vi.useFakeTimers()
    systemHealthService.getSummary.mockResolvedValue(makeHealthySummaryResponse())
    systemHealthService.getTrends.mockResolvedValue(makeTrendsResponse([]))
    systemHealthService.getEvents.mockResolvedValue(makeEventsResponse(
      [{ eventId: 'E1', priority: 'P1', state: 'OPEN', reason: 'Insiden 1' }],
      { page: 2, limit: 20, totalItems: 25, totalPages: 2 },
    ))

    const { wrapper } = mountDashboard()
    await flushPromises()
    // On ringkasan: initial summary + trends (no events)
    expect(systemHealthService.getSummary).toHaveBeenCalledTimes(1)
    expect(systemHealthService.getTrends).toHaveBeenCalledTimes(1)
    expect(systemHealthService.getEvents).toHaveBeenCalledTimes(0)

    // 60s tick refreshes summary + trends (active range 24h)
    vi.advanceTimersByTime(60_000)
    await flushPromises()
    expect(systemHealthService.getSummary).toHaveBeenCalledTimes(2)
    expect(systemHealthService.getTrends).toHaveBeenCalledTimes(2)
    expect(systemHealthService.getEvents).toHaveBeenCalledTimes(0)

    // Switch to kejadian, set filter + page 2, next tick refreshes summary + events (preserving filter & page), NOT trends
    await wrapper.find('[data-testid="sh-tab-kejadian"]').trigger('click')
    await flushPromises()
    await wrapper.find('[data-testid="sh-events-priority-filter"]').setValue('P1')
    await flushPromises()
    await wrapper.find('[data-testid="sh-events-next"]').trigger('click')
    await flushPromises()
    const trendsCountBeforeTick = systemHealthService.getTrends.mock.calls.length
    const eventsCountBeforeTick = systemHealthService.getEvents.mock.calls.length

    vi.advanceTimersByTime(60_000)
    await flushPromises()
    expect(systemHealthService.getTrends).toHaveBeenCalledTimes(trendsCountBeforeTick)
    expect(systemHealthService.getEvents).toHaveBeenCalledTimes(eventsCountBeforeTick + 1)
    expect(systemHealthService.getEvents).toHaveBeenLastCalledWith(
      expect.objectContaining({ priority: 'P1' }),
      expect.any(Object),
    )

    // Hidden stops polling; returning visible triggers controlled refresh
    const summaryBeforeHidden = systemHealthService.getSummary.mock.calls.length
    Object.defineProperty(document, 'hidden', { value: true, configurable: true })
    document.dispatchEvent(new Event('visibilitychange'))
    vi.advanceTimersByTime(120_000)
    await flushPromises()
    expect(systemHealthService.getSummary.mock.calls.length).toBe(summaryBeforeHidden)

    Object.defineProperty(document, 'hidden', { value: false, configurable: true })
    document.dispatchEvent(new Event('visibilitychange'))
    await flushPromises()
    expect(systemHealthService.getSummary.mock.calls.length).toBe(summaryBeforeHidden + 1)
  })

  it('Finding #4: aborts requests on unmount/logout/account-switch/role-change and proves out-of-order range responses', async () => {
    vi.useFakeTimers()

    // Case A: unmount while summary is pending -> 0 follow-up trends/events, 0 timers
    let resolvePendingSummary
    let capturedSummarySignal
    systemHealthService.getSummary.mockImplementationOnce(({ signal }) => {
      capturedSummarySignal = signal
      return new Promise((r) => { resolvePendingSummary = r })
    })
    const { wrapper: w1 } = mountDashboard()
    w1.unmount()
    expect(capturedSummarySignal.aborted).toBe(true)
    resolvePendingSummary(makeHealthySummaryResponse())
    await flushPromises()
    vi.advanceTimersByTime(180_000)
    await flushPromises()
    expect(systemHealthService.getTrends).not.toHaveBeenCalled()
    expect(systemHealthService.getEvents).not.toHaveBeenCalled()
    expect(systemHealthService.getSummary).toHaveBeenCalledTimes(1)

    // Case B: unmount while trends is pending
    vi.resetAllMocks()
    let resolvePendingTrends
    let capturedTrendsSignal
    systemHealthService.getSummary.mockResolvedValueOnce(makeHealthySummaryResponse())
    systemHealthService.getTrends.mockImplementationOnce((_range, { signal }) => {
      capturedTrendsSignal = signal
      return new Promise((r) => { resolvePendingTrends = r })
    })
    const { wrapper: w2 } = mountDashboard()
    await flushPromises()
    w2.unmount()
    expect(capturedTrendsSignal.aborted).toBe(true)
    resolvePendingTrends(makeTrendsResponse([]))
    await flushPromises()
    vi.advanceTimersByTime(120_000)
    expect(systemHealthService.getSummary).toHaveBeenCalledTimes(1)

    // Case C: unmount while events is pending
    vi.resetAllMocks()
    let resolvePendingEvents
    let capturedEventsSignal
    systemHealthService.getSummary.mockResolvedValueOnce(makeHealthySummaryResponse())
    systemHealthService.getTrends.mockResolvedValueOnce(makeTrendsResponse([]))
    systemHealthService.getEvents.mockImplementationOnce((_opts, { signal }) => {
      capturedEventsSignal = signal
      return new Promise((r) => { resolvePendingEvents = r })
    })
    const { wrapper: w3 } = mountDashboard()
    await flushPromises()
    await w3.find('[data-testid="sh-tab-kejadian"]').trigger('click')
    w3.unmount()
    expect(capturedEventsSignal.aborted).toBe(true)
    resolvePendingEvents(makeEventsResponse([]))
    await flushPromises()
    vi.advanceTimersByTime(120_000)
    expect(systemHealthService.getSummary).toHaveBeenCalledTimes(1)

    // Case D: out-of-order trend range switching (without touching wrapper.vm internals!)
    vi.resetAllMocks()
    let resolveSlow1h
    let resolveFast7d
    systemHealthService.getSummary.mockResolvedValue(makeHealthySummaryResponse())
    systemHealthService.getTrends
      .mockResolvedValueOnce(makeTrendsResponse([])) // initial 24h
      .mockImplementationOnce(() => new Promise((r) => { resolveSlow1h = r })) // 1h
      .mockImplementationOnce(() => new Promise((r) => { resolveFast7d = r })) // 7d

    const { wrapper: w4, authStore } = mountDashboard()
    await flushPromises()

    await w4.find('[data-testid="sh-range-1h"]').trigger('click')
    await w4.find('[data-testid="sh-range-7d"]').trigger('click')

    resolveFast7d(makeTrendsResponse([{
      logicalId: 'fast-7d',
      label: 'Seri 7 Hari Terbaru',
      unit: 'ms',
      points: [{ measuredAtUtc: '2026-12-29T12:00:00.000Z', value: 55, trafficState: 'ACTIVE', sampleCount: 5 }],
    }]))
    await flushPromises()
    expect(w4.text()).toContain('Seri 7 Hari Terbaru')

    resolveSlow1h(makeTrendsResponse([{
      logicalId: 'slow-1h',
      label: 'Seri 1 Jam Usang',
      unit: 'ms',
      points: [{ measuredAtUtc: '2026-12-29T12:00:00.000Z', value: 999, trafficState: 'ACTIVE', sampleCount: 5 }],
    }]))
    await flushPromises()
    expect(w4.text()).toContain('Seri 7 Hari Terbaru')
    expect(w4.text()).not.toContain('Seri 1 Jam Usang')

    // Case E: logout & role change clear state & stop polling
    authStore.token = null
    authStore.user = null
    await nextTick()
    expect(w4.find('[data-testid="sh-access-denied"]').exists()).toBe(true)
    const callsAfterLogout = systemHealthService.getSummary.mock.calls.length
    vi.advanceTimersByTime(180_000)
    await flushPromises()
    expect(systemHealthService.getSummary.mock.calls.length).toBe(callsAfterLogout)
    w4.unmount()
  })

  it('PR-4 Final #2: downgrades overall HEALTHY when data.priority or topImpact.priority is P2', () => {
    const p2Data = makeHealthySummaryResponse({
      data: { overallStatus: 'HEALTHY', priority: 'P2' },
    })
    const n1 = normalizeSummaryPayload(p2Data)
    expect(n1.ok).toBe(true)
    expect(n1.value.overallStatus).toBe('ACTION_REQUIRED')
    expect(n1.value.consistencyNote).toContain('P2')

    const p2Top = makeHealthySummaryResponse({
      data: {
        overallStatus: 'HEALTHY',
        priority: 'NONE',
        topImpact: {
          priority: 'P2',
          summary: 'Terlambat otomatis',
          sinceUtc: '2026-12-29T12:08:00.000Z',
          pic: 'IT',
          firstAction: 'Periksa log',
        },
      },
    })
    const n2 = normalizeSummaryPayload(p2Top)
    expect(n2.value.overallStatus).toBe('ACTION_REQUIRED')
  })

  it('PR-4 Final #3: clears stale data on query change failure (OPEN->RESOLVED, P1->P2, page 1->2, 1h->7d)', async () => {
    systemHealthService.getSummary.mockResolvedValue(makeHealthySummaryResponse())
    systemHealthService.getTrends
      .mockResolvedValueOnce(makeTrendsResponse([{
        logicalId: 't-1h',
        label: 'Tren 1 Jam',
        unit: 'ms',
        points: [{ measuredAtUtc: '2026-12-29T12:00:00.000Z', value: 100, trafficState: 'ACTIVE', sampleCount: 3 }],
      }]))
      .mockRejectedValueOnce(new Error('network'))
    systemHealthService.getEvents
      .mockResolvedValueOnce(makeEventsResponse(
        [{ eventId: 'E-OPEN', priority: 'P1', state: 'OPEN', reason: 'Insiden OPEN P1 Halaman 1' }],
        { page: 1, limit: 20, totalItems: 25, totalPages: 2 },
      ))
      .mockRejectedValueOnce(new Error('network')) // OPEN -> RESOLVED
      .mockResolvedValueOnce(makeEventsResponse(
        [{ eventId: 'E-P1', priority: 'P1', state: 'OPEN', reason: 'Insiden P1 Aktif' }],
        { page: 1, limit: 20, totalItems: 25, totalPages: 2 },
      ))
      .mockRejectedValueOnce({ code: 'ECONNABORTED' }) // P1 -> P2
      .mockResolvedValueOnce(makeEventsResponse(
        [{ eventId: 'E-PG1', priority: 'P1', state: 'OPEN', reason: 'Data Halaman 1' }],
        { page: 1, limit: 20, totalItems: 25, totalPages: 2 },
      ))
      .mockRejectedValueOnce(new Error('network')) // page 1 -> 2

    const { wrapper } = mountDashboard()
    await flushPromises()
    expect(wrapper.text()).toContain('Tren 1 Jam')

    // 1h -> 7d failure clears old 1h series immediately
    await wrapper.find('[data-testid="sh-range-7d"]').trigger('click')
    await flushPromises()
    expect(wrapper.text()).not.toContain('Tren 1 Jam')
    expect(wrapper.find('[data-testid="sh-trends-error"]').exists()).toBe(true)

    // Events: OPEN -> RESOLVED failure clears OPEN row
    await wrapper.find('[data-testid="sh-tab-kejadian"]').trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('Insiden OPEN P1 Halaman 1')
    await wrapper.find('[data-testid="sh-events-status-filter"]').setValue('RESOLVED')
    await flushPromises()
    expect(wrapper.text()).not.toContain('Insiden OPEN P1 Halaman 1')
    expect(wrapper.find('[data-testid="sh-events-error"]').exists()).toBe(true)

    // P1 -> P2 timeout clears P1 row
    await wrapper.find('[data-testid="sh-events-priority-filter"]').setValue('P1')
    await flushPromises()
    expect(wrapper.text()).toContain('Insiden P1 Aktif')
    await wrapper.find('[data-testid="sh-events-priority-filter"]').setValue('P2')
    await flushPromises()
    expect(wrapper.text()).not.toContain('Insiden P1 Aktif')
    expect(wrapper.find('[data-testid="sh-events-error"]').exists()).toBe(true)

    // Page 1 -> 2 failure clears page 1 row
    await wrapper.find('[data-testid="sh-events-priority-filter"]').setValue('P1')
    await flushPromises()
    expect(wrapper.text()).toContain('Data Halaman 1')
    await wrapper.find('[data-testid="sh-events-next"]').trigger('click')
    await flushPromises()
    expect(wrapper.text()).not.toContain('Data Halaman 1')
    expect(wrapper.find('[data-testid="sh-events-error"]').exists()).toBe(true)
  })

  it('PR-4 Final #4: enforces Retry-After across polling, manual refresh, retry, tab switch, filter, and pagination', async () => {
    vi.useFakeTimers()
    systemHealthService.getSummary
      .mockResolvedValueOnce(makeHealthySummaryResponse())
      .mockRejectedValueOnce({ response: { status: 429, headers: { 'retry-after': '90' } } })
      .mockResolvedValueOnce(makeHealthySummaryResponse())
    systemHealthService.getTrends.mockResolvedValue(makeTrendsResponse([]))
    systemHealthService.getEvents.mockResolvedValue(makeEventsResponse([]))

    const { wrapper } = mountDashboard()
    await flushPromises()

    // Trigger 429 via 60s poll tick
    vi.advanceTimersByTime(60_000)
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-retry-after-banner"]').exists()).toBe(true)
    expect(wrapper.find('[data-testid="sh-retry-after-banner"]').text()).toContain('90 detik')

    const sCalls = systemHealthService.getSummary.mock.calls.length
    const tCalls = systemHealthService.getTrends.mock.calls.length
    const eCalls = systemHealthService.getEvents.mock.calls.length

    // Manual refresh, retry button, range change, tab switch, filter, and polling MUST all respect backoff
    await wrapper.find('[data-testid="sh-manual-refresh"]').trigger('click')
    await wrapper.find('[data-testid="sh-retry-btn"]').trigger('click')
    await wrapper.find('[data-testid="sh-range-7d"]').trigger('click')
    await wrapper.find('[data-testid="sh-tab-kejadian"]').trigger('click')
    await wrapper.find('[data-testid="sh-events-status-filter"]').setValue('OPEN')
    vi.advanceTimersByTime(60_000)
    await flushPromises()

    expect(systemHealthService.getSummary).toHaveBeenCalledTimes(sCalls)
    expect(systemHealthService.getTrends).toHaveBeenCalledTimes(tCalls)
    expect(systemHealthService.getEvents).toHaveBeenCalledTimes(eCalls)

    // After full Retry-After window expires (30s more = 90s total), banner clears and manual refresh works
    vi.advanceTimersByTime(31_000)
    await nextTick()
    expect(wrapper.find('[data-testid="sh-retry-after-banner"]').exists()).toBe(false)
    await wrapper.find('[data-testid="sh-manual-refresh"]').trigger('click')
    await flushPromises()
    expect(systemHealthService.getSummary).toHaveBeenCalledTimes(sCalls + 1)
  })

  it('PR-5 Koreksi 01, 07, 08: surfaces externalProbe CRITICAL, per-service RUNNING vs HEALTHY, and sampled P95 note', () => {
    const extCrit = makeHealthySummaryResponse({
      data: {
        overallStatus: 'HEALTHY',
        dimensions: {
          externalProbe: {
            status: 'CRITICAL',
            observerPerspective: 'EXTERNAL_INDEPENDENT',
            httpStatus: 503,
            latencyMs: 25,
            measuredAtUtc: '2026-12-29T12:19:00.000Z',
            reason: 'Endpoint publik mengembalikan HTTP 503.',
          },
        },
      },
    })
    expect(normalizeSummaryPayload(extCrit).value.overallStatus).toBe('CRITICAL')

    const rows = buildServiceRows({
      status: 'UNKNOWN',
      coreServicesRunning: { value: 4, total: 4 },
      coreServicesHealthy: { value: 3, total: 4 },
      serviceDetails: [
        { logicalId: 'gate-system-backend', name: 'Backend', state: 'RUNNING', health: 'HEALTHY', status: 'HEALTHY', exitCode: 0 },
        { logicalId: 'gate-system-frontend', name: 'Frontend', state: 'RUNNING', health: 'NONE', status: 'UNKNOWN', exitCode: 0 },
      ],
      apiLatencyP95: { value: 120, trafficState: 'ACTIVE', businessRequestCount: 600, probeRequestCount: 10, latencySampleCount: 500, p95Sampled: true },
    })
    expect(rows.coreSummaryText).toContain('4 dari 4 berjalan')
    expect(rows.coreSummaryText).toContain('3 terverifikasi sehat')
    expect(rows.coreRows[0].statusMeta.code).toBe('HEALTHY')
    expect(rows.coreRows[1].statusMeta.code).toBe('UNKNOWN')
    expect(rows.coreRows[1].detail).toContain('tanpa health check')
    expect(rows.latency.sampleNote).toContain('500 sampel')
  })

  it('promotes destination integrity FAILED to CRITICAL even when monitoring status conflicts', () => {
    const res = normalizeSummaryPayload({
      success: true,
      meta: {
        generatedAtUtc: '2026-12-29T12:20:00.000Z',
        sourceState: 'OK',
        historyState: 'OK',
        dataQuality: { overall: 'HEALTHY', corruptRecordCount: 0, rejectedBackupRecordCount: 0, missingCriticalSourceIds: [] },
      },
      data: {
        overallStatus: 'HEALTHY',
        overallReason: 'Sehat',
        priority: 'NONE',
        dimensions: {
          services: { status: 'HEALTHY', coreServicesRunning: { value: 4, total: 4 } },
          dataProtection: {
            status: 'WARNING',
            independentCopy: {
              status: 'FAILED',
              matchedChecks: {
                itLocationSeparate: true,
                backupIdMatch: true,
                sourceTimestampMatch: true,
                destinationIntegrityVerified: false,
                verificationTimeValid: true,
              },
            },
          },
          releaseIdentity: { status: 'HEALTHY' },
        },
      },
    })
    expect(res.ok).toBe(true)
    expect(res.value.overallStatus).toBe('CRITICAL')
    expect(res.value.backupView.overallCode).toBe('CRITICAL')
  })

  it('does not re-promote stale historical host evidence to CRITICAL while keeping active external probe CRITICAL', () => {
    const staleHostRes = normalizeSummaryPayload({
      success: true,
      meta: {
        generatedAtUtc: '2026-12-29T12:20:00.000Z',
        sourceState: 'OK',
        historyState: 'OK',
        dataQuality: {
          overall: 'PARTIAL',
          corruptRecordCount: 0,
          rejectedBackupRecordCount: 0,
          collectorErrors: ['HOST_SNAPSHOT_CORRUPT_JSON'],
          missingCriticalSourceIds: [],
          sources: [{ sourceId: 'windows-host-collector', status: 'STALE' }],
        },
      },
      data: {
        overallStatus: 'STALE',
        overallReason: 'Bukti host kedaluwarsa.',
        priority: 'NONE',
        dimensions: {
          services: { status: 'STALE', coreServicesRunning: { value: 4, total: 4 } },
          dataProtection: {
            status: 'STALE',
            independentCopy: { status: 'FAILED' },
          },
          releaseIdentity: { status: 'HEALTHY' },
        },
      },
    })
    expect(staleHostRes.ok).toBe(true)
    expect(staleHostRes.value.overallStatus).toBe('STALE')

    const staleWithProbeRes = normalizeSummaryPayload({
      success: true,
      meta: {
        generatedAtUtc: '2026-12-29T12:20:00.000Z',
        sourceState: 'OK',
        historyState: 'OK',
        dataQuality: {
          overall: 'PARTIAL',
          corruptRecordCount: 0,
          rejectedBackupRecordCount: 0,
          collectorErrors: [],
          missingCriticalSourceIds: [],
          sources: [{ sourceId: 'windows-host-collector', status: 'STALE' }],
        },
      },
      data: {
        overallStatus: 'CRITICAL',
        overallReason: 'HTTP 503',
        priority: 'P1',
        topImpact: { priority: 'P1', summary: 'HTTP 503', runbookRef: 'RUNBOOK-EXT-PROBE-01' },
        dimensions: {
          services: { status: 'STALE' },
          dataProtection: { status: 'STALE' },
          externalProbe: { status: 'CRITICAL', httpStatus: 503, observerPerspective: 'EXTERNAL_INDEPENDENT' },
          releaseIdentity: { status: 'HEALTHY' },
        },
      },
    })
    expect(staleWithProbeRes.ok).toBe(true)
    expect(staleWithProbeRes.value.overallStatus).toBe('CRITICAL')
    expect(staleWithProbeRes.value.topImpact.runbookRef).toBe('RUNBOOK-EXT-PROBE-01')
  })

  it('keeps Backup & DR card, backupView.overallCode, and summary banner STALE when host snapshot is STALE with historical independentCopy FAILED', () => {
    const res = normalizeSummaryPayload({
      success: true,
      meta: {
        generatedAtUtc: '2026-12-29T12:20:00.000Z',
        sourceState: 'OK',
        historyState: 'OK',
        dataQuality: {
          overall: 'PARTIAL',
          corruptRecordCount: 0,
          rejectedBackupRecordCount: 0,
          collectorErrors: [],
          missingCriticalSourceIds: [],
          sources: [{ sourceId: 'windows-host-collector', status: 'STALE' }],
        },
      },
      data: {
        overallStatus: 'STALE',
        overallReason: 'Bukti snapshot host kedaluwarsa.',
        priority: 'NONE',
        dimensions: {
          services: { status: 'STALE' },
          dataProtection: {
            status: 'STALE',
            independentCopy: { status: 'FAILED' },
            automaticSchedule: { status: 'STALE', latestValidAtUtc: '2026-12-29T06:00:00.000Z', ageMs: 22800000, isOverdue: false },
            latestValidLocalPoint: { backupType: 'AUTOMATIC_6HR', sourceCreatedAtUtc: '2026-12-29T06:00:00.000Z', ageMs: 22800000 },
          },
          releaseIdentity: { status: 'HEALTHY' },
        },
      },
    })
    expect(res.ok).toBe(true)
    expect(res.value.overallStatus).toBe('STALE')
    expect(res.value.backupView.overallCode).toBe('STALE')
    expect(res.value.backupView.isHistoricalHostEvidence).toBe(true)
    expect(res.value.backupView.activeFailure.visible).toBe(false)
    expect(res.value.backupView.independentCopyNote).toContain('Catatan historis')

    // With active external probe HTTP 503: summary banner is CRITICAL/P1 while backupView remains STALE
    const resProbe = normalizeSummaryPayload({
      success: true,
      meta: {
        generatedAtUtc: '2026-12-29T12:20:00.000Z',
        sourceState: 'OK',
        historyState: 'OK',
        dataQuality: {
          overall: 'PARTIAL',
          corruptRecordCount: 0,
          rejectedBackupRecordCount: 0,
          collectorErrors: [],
          missingCriticalSourceIds: [],
          sources: [{ sourceId: 'windows-host-collector', status: 'STALE' }],
        },
      },
      data: {
        overallStatus: 'CRITICAL',
        overallReason: 'HTTP 503',
        priority: 'P1',
        topImpact: { priority: 'P1', summary: 'HTTP 503', runbookRef: 'RUNBOOK-EXT-PROBE-01' },
        dimensions: {
          services: { status: 'STALE' },
          dataProtection: {
            status: 'STALE',
            independentCopy: { status: 'FAILED' },
          },
          externalProbe: { status: 'CRITICAL', httpStatus: 503, observerPerspective: 'EXTERNAL_INDEPENDENT' },
          releaseIdentity: { status: 'HEALTHY' },
        },
      },
    })
    expect(resProbe.ok).toBe(true)
    expect(resProbe.value.overallStatus).toBe('CRITICAL')
    expect(resProbe.value.backupView.overallCode).toBe('STALE')
  })
})
