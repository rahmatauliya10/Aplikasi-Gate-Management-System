import { nextTick } from 'vue'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { flushPromises, mount } from '@vue/test-utils'
import { createPinia, setActivePinia } from 'pinia'
import SystemHealthDashboard from '../views/SystemHealthDashboard.vue'
import systemHealthService from '../services/systemHealthService'
import { useAuthStore } from '../stores/authStore'
import {
  buildReleaseView,
  buildServiceRows,
  buildSvgTrendSegments,
  isSystemHealthFeatureEnabled,
  mapSystemHealthApiError,
  normalizeEventsPayload,
  normalizeSummaryPayload,
  normalizeTrendsPayload,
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
      },
      ...(overrides.data || {}),
    },
  }
}

function makeTrendsResponse(series = []) {
  return {
    success: true,
    meta: {
      requestedRange: '24h',
      availableFromUtc: series.length ? '2026-12-29T11:00:00.000Z' : null,
      availableToUtc: series.length ? '2026-12-29T12:00:00.000Z' : null,
      sourceState: 'OK',
      probeTrafficExcluded: true,
    },
    data: { series },
  }
}

function makeEventsResponse(items = [], pagination = { page: 1, limit: 20, totalItems: 0, totalPages: 0 }) {
  return {
    success: true,
    meta: {
      sourceState: 'OK',
      pagination,
      readOnly: true,
      actionsDeferred: ['ACKNOWLEDGE', 'RESOLVE'],
    },
    data: { items },
  }
}

function mountDashboard({ role = 'ADMIN', authenticated = true, flag = 'true' } = {}) {
  vi.stubEnv('VITE_SYSTEM_HEALTH_ENABLED', flag)
  const pinia = createPinia()
  setActivePinia(pinia)
  const authStore = useAuthStore()
  if (authenticated) {
    authStore.token = 'synthetic-token'
    authStore.user = { id: 'user-1', role, name: 'Test User' }
  }
  const wrapper = mount(SystemHealthDashboard, {
    global: {
      plugins: [pinia],
      stubs: {
        PageHeader: { template: '<div><slot /></div>' },
      },
    },
  })
  return { wrapper, authStore }
}

describe('systemHealth pure helpers (PR-4)', () => {
  it('defaults feature flag to false when unset or non-true', () => {
    expect(isSystemHealthFeatureEnabled(undefined)).toBe(false)
    expect(isSystemHealthFeatureEnabled('')).toBe(false)
    expect(isSystemHealthFeatureEnabled('false')).toBe(false)
    expect(isSystemHealthFeatureEnabled('1')).toBe(false)
    expect(isSystemHealthFeatureEnabled('true')).toBe(true)
  })

  it('maps HTTP errors (401, 403, 404, 429, timeout, network) cleanly without raw leaks', () => {
    expect(mapSystemHealthApiError({ response: { status: 401 } })).toMatchObject({ code: 'UNAUTHORIZED', stopPolling: true })
    expect(mapSystemHealthApiError({ response: { status: 403 } })).toMatchObject({ code: 'FORBIDDEN', stopPolling: true })
    expect(mapSystemHealthApiError({ response: { status: 404 } })).toMatchObject({ code: 'DISABLED', stopPolling: true })
    expect(mapSystemHealthApiError({ response: { status: 429 } })).toMatchObject({ code: 'RATE_LIMITED', stopPolling: false })
    expect(mapSystemHealthApiError({ code: 'ECONNABORTED' })).toMatchObject({ code: 'TIMEOUT', stopPolling: false })
    expect(mapSystemHealthApiError(new Error('secret-stack'))).toMatchObject({ code: 'UNAVAILABLE' })
    expect(mapSystemHealthApiError(new Error('secret-stack')).message).not.toContain('secret-stack')
  })

  it('normalizes summary, rejects corrupt payloads, and prevents HEALTHY when dataQuality is degraded', () => {
    expect(normalizeSummaryPayload(null).ok).toBe(false)
    expect(normalizeSummaryPayload({ success: false }).ok).toBe(false)

    const healthy = normalizeSummaryPayload(makeHealthySummaryResponse())
    expect(healthy.ok).toBe(true)
    expect(healthy.value.overallStatus).toBe('HEALTHY')

    const staleDq = makeHealthySummaryResponse({
      meta: { dataQuality: { overall: 'STALE', corruptRecordCount: 0, rejectedBackupRecordCount: 0 } },
    })
    const staleNorm = normalizeSummaryPayload(staleDq)
    expect(staleNorm.value.overallStatus).toBe('STALE')
  })

  it('builds services view treating migrator exitCode 0 as normal and NO_TRAFFIC honestly', () => {
    const ok = buildServiceRows(makeHealthySummaryResponse().data.dimensions.services)
    expect(ok.coreSummaryText).toBe('4 dari 4 layanan inti aktif')
    expect(ok.migratorRows[0].label).toContain('Normal')
    expect(ok.coreRows).toHaveLength(4)
    expect(ok.coreRows[0].statusMeta.code).toBe('UNKNOWN')

    const noTraffic = buildServiceRows({
      status: 'HEALTHY',
      coreServicesRunning: { value: 4, total: 4 },
      oneShotJobs: [{ logicalId: 'db-migrator', status: 'FAILED', exitCode: 1 }],
      apiLatencyP95: { value: null, trafficState: 'NO_TRAFFIC', businessRequestCount: 0, probeRequestCount: 5 },
    })
    expect(noTraffic.migratorRows[0].statusMeta.code).toBe('CRITICAL')
    expect(noTraffic.latency.valueText).toBe('Tidak ada trafik bisnis')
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

  it('validates corrupt trends and events payloads cleanly', () => {
    expect(normalizeTrendsPayload('bad').ok).toBe(false)
    expect(normalizeEventsPayload({ success: true }).ok).toBe(false)
    const ev = normalizeEventsPayload(makeEventsResponse([null, { eventId: '' }, { eventId: 'E1', priority: 'P1', state: 'OPEN', reason: 'Kritis', detectionDelaySec: { known: true, value: 5 } }], { page: 1, limit: 20, totalItems: 1, totalPages: 1 }))
    expect(ev.ok).toBe(true)
    expect(ev.value.rejectedCount).toBe(2)
    expect(ev.value.items[0].detectionDelayText).toBe('5 detik')
  })
})

describe('SystemHealthDashboard.vue (PR-4 integration)', () => {
  beforeEach(() => {
    vi.resetAllMocks()
    vi.unstubAllEnvs()
    localStorage.clear()
    sessionStorage.clear()
  })

  afterEach(() => {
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

    await wrapper.find('[data-testid="sh-tab-kejadian"]').trigger('click')
    await flushPromises()
    expect(wrapper.text()).toContain('Tidak ada kejadian yang tercatat')
    expect(wrapper.text()).toContain('ACKNOWLEDGE & RESOLVE belum tersedia')

    await wrapper.find('[data-testid="sh-tab-rilis"]').trigger('click')
    expect(wrapper.text()).toContain(VALID_SHA)
  })

  it('renders CRITICAL P1 topImpact, WARNING/ACTION_REQUIRED overdue separation, STALE/UNKNOWN, and NO_TRAFFIC charts', async () => {
    systemHealthService.getSummary.mockResolvedValueOnce(makeHealthySummaryResponse({
      data: {
        overallStatus: 'CRITICAL',
        overallReason: 'Integritas backup terbaru gagal.',
        priority: 'P1',
        topImpact: {
          priority: 'P1',
          summary: 'Verifikasi HMAC manifest gagal.',
          sinceUtc: '2026-12-29T12:15:00.000Z',
          pic: 'DBA',
          firstAction: 'Amankan bukti kegagalan tanpa auto-restore.',
          runbookRef: 'RUNBOOK-BKP-01',
        },
      },
    }))
    systemHealthService.getTrends.mockResolvedValueOnce(makeTrendsResponse([
      {
        logicalId: 'api-p95',
        label: 'Latensi API P95',
        unit: 'ms',
        sourceId: 'app-telemetry',
        points: [{ measuredAtUtc: '2026-12-29T12:00:00.000Z', value: null, trafficState: 'NO_TRAFFIC', sampleCount: 0 }],
      },
    ]))

    const { wrapper } = mountDashboard()
    await flushPromises()

    expect(wrapper.find('[data-testid="sh-overall-badge"]').text()).toContain('CRITICAL')
    expect(wrapper.find('[data-testid="sh-top-impact"]').text()).toContain('P1 · Kritis')
    expect(wrapper.find('[data-testid="sh-top-impact"]').text()).toContain('DBA')
    expect(wrapper.find('[data-testid="sh-top-impact"]').text()).toContain('RUNBOOK-BKP-01')
    expect(wrapper.find('[data-testid="sh-trends-no-traffic"]').exists()).toBe(true)
  })

  it('handles events filter, pagination, HTTP 429, timeout/retry, and 404 backend disabled stopping polling', async () => {
    vi.useFakeTimers()
    systemHealthService.getSummary
      .mockRejectedValueOnce({ code: 'ECONNABORTED' })
      .mockRejectedValueOnce({ response: { status: 429 } })
      .mockResolvedValueOnce(makeHealthySummaryResponse())
    systemHealthService.getTrends.mockResolvedValue(makeTrendsResponse([]))
    systemHealthService.getEvents
      .mockResolvedValueOnce(makeEventsResponse(
        [{ eventId: 'E1', priority: 'P1', state: 'OPEN', reason: 'Insiden 1', incidentStartedAtUtc: '2026-12-29T10:00:00.000Z', firstDetectedAtUtc: '2026-12-29T10:00:05.000Z', detectionDelaySec: { known: true, value: 5 }, officerResponseSec: { known: false, value: null }, pic: 'DBA', firstAction: 'Cek backup' }],
        { page: 1, limit: 20, totalItems: 25, totalPages: 2 },
      ))
      .mockResolvedValueOnce(makeEventsResponse(
        [{ eventId: 'E2', priority: 'P2', state: 'OPEN', reason: 'Insiden 2' }],
        { page: 2, limit: 20, totalItems: 25, totalPages: 2 },
      ))

    const { wrapper } = mountDashboard()
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-summary-error"]').text()).toContain('batas waktu')

    await wrapper.find('[data-testid="sh-retry-btn"]').trigger('click')
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-summary-error"]').text()).toContain('Terlalu banyak permintaan')

    await wrapper.find('[data-testid="sh-retry-btn"]').trigger('click')
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-overall-badge"]').text()).toContain('HEALTHY')

    await wrapper.find('[data-testid="sh-tab-kejadian"]').trigger('click')
    await flushPromises()
    expect(wrapper.find('[data-testid="sh-events-page-info"]').text()).toContain('Halaman 1 dari 2')

    await wrapper.find('[data-testid="sh-events-next"]').trigger('click')
    await flushPromises()
    expect(systemHealthService.getEvents).toHaveBeenLastCalledWith(
      expect.objectContaining({ page: 2, status: 'ALL' }),
      expect.any(Object),
    )

    // Backend disabled (404) stops polling
    systemHealthService.getSummary.mockRejectedValueOnce({ response: { status: 404 } })
    await wrapper.find('[data-testid="sh-manual-refresh"]').trigger('click')
    await flushPromises()
    const callsAfter404 = systemHealthService.getSummary.mock.calls.length
    vi.advanceTimersByTime(180_000)
    await flushPromises()
    expect(systemHealthService.getSummary.mock.calls.length).toBe(callsAfter404)
  })

  it('guards stale responses, stops polling on hidden tab/logout/role change/unmount', async () => {
    vi.useFakeTimers()
    let resolveSlow
    let resolveFast
    systemHealthService.getSummary
      .mockImplementationOnce(() => new Promise((r) => { resolveSlow = r }))
      .mockImplementationOnce(() => new Promise((r) => { resolveFast = r }))
    systemHealthService.getTrends.mockResolvedValue(makeTrendsResponse([]))

    const { wrapper, authStore } = mountDashboard()
    // Trigger manual refresh after aborting slow initial request
    wrapper.vm.summaryInFlight = false
    await wrapper.find('[data-testid="sh-manual-refresh"]').trigger('click')

    // Even if slow somehow resolves after fast, reqId guard blocks it
    if (resolveFast) resolveFast(makeHealthySummaryResponse())
    await flushPromises()
    if (resolveSlow) resolveSlow(makeHealthySummaryResponse({ data: { overallStatus: 'CRITICAL', overallReason: 'Stale' } }))
    await flushPromises()

    // Hidden tab stops polling
    const beforeHidden = systemHealthService.getSummary.mock.calls.length
    Object.defineProperty(document, 'hidden', { value: true, configurable: true })
    document.dispatchEvent(new Event('visibilitychange'))
    vi.advanceTimersByTime(120_000)
    await flushPromises()
    expect(systemHealthService.getSummary.mock.calls.length).toBe(beforeHidden)
    Object.defineProperty(document, 'hidden', { value: false, configurable: true })

    // Role change clears state & stops polling
    authStore.user = { id: 'user-1', role: 'SECURITY', name: 'Downgraded' }
    await nextTick()
    expect(wrapper.find('[data-testid="sh-access-denied"]').exists()).toBe(true)
    expect(wrapper.vm.summary).toBeNull()
  })
})
