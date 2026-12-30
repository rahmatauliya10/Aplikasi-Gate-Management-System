import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { createPinia, setActivePinia } from 'pinia'
import api from '../services/api'
import settingsService from '../services/settingsService'
import { useAuthStore } from '../stores/authStore'

describe('PR-4 Final Correction #1: prevent unsafe 401 refresh+replay for backup/restore POSTs', () => {
  let authStore
  let origAdapter

  beforeEach(() => {
    origAdapter = api.defaults.adapter
    const pinia = createPinia()
    setActivePinia(pinia)
    authStore = useAuthStore()
    authStore.token = 'initial-token'
    authStore.user = { id: 'admin-1', role: 'ADMIN', name: 'Admin' }
    vi.restoreAllMocks()
  })

  afterEach(() => {
    api.defaults.adapter = origAdapter
  })

  it('never refreshes or replays POST /settings/database/trigger, /restore, or /backup on HTTP 401', async () => {
    const calls = []
    api.defaults.adapter = async (config) => {
      calls.push({ method: (config.method || '').toUpperCase(), url: config.url, skipAuthRetry: config.skipAuthRetry })
      const err = new Error('Unauthorized')
      err.config = config
      err.response = { status: 401, data: { message: 'Unauthorized' }, headers: {}, config }
      throw err
    }

    await expect(settingsService.triggerBackup('MANUAL_EXPLICIT')).rejects.toMatchObject({ response: { status: 401 } })
    await expect(settingsService.downloadBackup()).rejects.toMatchObject({ response: { status: 401 } })
    await expect(settingsService.restoreDatabase({ metadata: {}, data: {} }, 'pass')).rejects.toMatchObject({ response: { status: 401 } })

    expect(calls).toEqual([
      { method: 'POST', url: '/settings/database/trigger', skipAuthRetry: true },
      { method: 'POST', url: '/settings/database/backup', skipAuthRetry: true },
      { method: 'POST', url: '/settings/database/restore', skipAuthRetry: true },
    ])
    expect(calls.some((c) => c.url === '/auth/refresh')).toBe(false)
  })

  it('does NOT queue unsafe backup/restore POST behind an active refresh started by another request', async () => {
    const calls = []
    let resolveRefresh
    api.defaults.adapter = (config) => {
      calls.push({ method: (config.method || '').toUpperCase(), url: config.url })
      if (config.url === '/auth/refresh') {
        return new Promise((resolve) => {
          resolveRefresh = () => resolve({
            status: 200,
            statusText: 'OK',
            data: { data: { accessToken: 'refreshed-token' } },
            headers: {},
            config,
          })
        })
      }
      if (config.url === '/admin/system-health/summary' && config.headers?.Authorization === 'Bearer initial-token') {
        const err = new Error('Expired')
        err.config = config
        err.response = { status: 401, data: {}, headers: {}, config }
        return Promise.reject(err)
      }
      if (config.url === '/settings/database/restore') {
        const err = new Error('Expired')
        err.config = config
        err.response = { status: 401, data: {}, headers: {}, config }
        return Promise.reject(err)
      }
      return Promise.resolve({
        status: 200,
        statusText: 'OK',
        data: { success: true },
        headers: {},
        config,
      })
    }

    const summaryPromise = api.get('/admin/system-health/summary')
    await new Promise((r) => setTimeout(r, 15))
    const restorePromise = settingsService.restoreDatabase({ metadata: {}, data: {} }, 'secret')

    await expect(restorePromise).rejects.toMatchObject({ response: { status: 401 } })

    resolveRefresh()
    const summaryRes = await summaryPromise
    expect(summaryRes.status).toBe(200)

    expect(calls.filter((c) => c.url === '/settings/database/restore')).toHaveLength(1)
    expect(calls.filter((c) => c.url === '/auth/refresh')).toHaveLength(1)
    expect(calls.filter((c) => c.url === '/admin/system-health/summary')).toHaveLength(2)
  })
})
