import { describe, it, expect, vi, afterEach } from 'vitest'
import { mount, flushPromises } from '@vue/test-utils'
import { createRouter, createMemoryHistory } from 'vue-router'
import { createPinia, setActivePinia } from 'pinia'
import PendingReminderBell from '../components/PendingReminderBell.vue'
import LoginPendingReminderModal from '../components/LoginPendingReminderModal.vue'
import { useAuthStore } from '../stores/authStore'
import { useReminderStore } from '../stores/reminderStore'
import { formatPendingTask, formatReminderDuration } from '../utils/reminderDisplay'

vi.mock('../services/api', () => ({ default: { get: vi.fn(), post: vi.fn() } }))
const wrappers = []
afterEach(() => { wrappers.splice(0).forEach(w => w.unmount()); vi.restoreAllMocks() })

async function setup(Component) {
  const pinia = createPinia()
  setActivePinia(pinia)
  const auth = useAuthStore()
  auth.user = { role: 'WAREHOUSE', warehouseAccess: ['GBJ'] }
  auth.token = 'test-token'
  const store = useReminderStore()
  store.isLoginModalDismissed = false
  vi.spyOn(store, 'fetchReminders').mockResolvedValue()
  vi.spyOn(store, 'markAsRead').mockResolvedValue()
  vi.spyOn(store, 'dismissLoginModal')
  store.reminders = [{
    id: 'rem-1', transactionId: 'tx-click', routePath: '/gbj-process',
    plateNumber: 'B 1234', category: 'NEED_ACTION', isMyAction: true,
  }]
  store.summary = { needAction: 1, total: 1 }
  const router = createRouter({ history: createMemoryHistory(), routes: [
    { path: '/', name: 'dashboard', component: { template: '<div />' } },
    { path: '/gbj', name: 'gbj', component: { template: '<div />' }, meta: { roles: ['ADMIN', 'WAREHOUSE'], warehouseCode: 'GBJ' } },
  ] })
  await router.push('/')
  const wrapper = mount(Component, { global: { plugins: [pinia, router] } })
  wrappers.push(wrapper)
  return { wrapper, store, router, auth }
}

describe.each([PendingReminderBell, LoginPendingReminderModal])('reminder component navigation', Component => {
  it('uses the shared route resolver and carries transactionId', async () => {
    const { wrapper, store, router } = await setup(Component)
    if (Component === PendingReminderBell) {
      await wrapper.get('#pending-reminder-bell-btn').trigger('click')
      await wrapper.findAll('button').find(button => button.text().includes('Open Transaction')).trigger('click')
    } else await wrapper.get('#login-reminder-view-all-btn').trigger('click')
    await flushPromises()
    expect(router.currentRoute.value.fullPath).toBe('/gbj?transactionId=tx-click')
    expect(store.markAsRead).toHaveBeenCalledWith('rem-1')
  })

  it('retains unread state when access is denied', async () => {
    const { wrapper, store, router, auth } = await setup(Component)
    auth.user = { role: 'WAREHOUSE', warehouseAccess: ['GSP'] }
    if (Component === PendingReminderBell) {
      await wrapper.get('#pending-reminder-bell-btn').trigger('click')
      await wrapper.findAll('button').find(button => button.text().includes('Open Transaction')).trigger('click')
    } else await wrapper.get('#login-reminder-view-all-btn').trigger('click')
    await flushPromises()
    expect(router.currentRoute.value.path).toBe('/')
    expect(store.markAsRead).not.toHaveBeenCalled()
    expect(store.dismissLoginModal).not.toHaveBeenCalled()
  })
})

describe('reminder display formatting', () => {
  it('translates backend pending tasks and formats long durations cleanly', () => {
    expect(formatPendingTask('Pemeriksaan Akhir & Gate Out')).toBe('Final Inspection & Gate Out')
    expect(formatPendingTask('Tindak Lanjut Transaksi (CUSTOM)')).toBe('Transaction Follow-Up (CUSTOM)')
    expect(formatPendingTask('')).toBe('Pending Operational Action')
    expect(formatReminderDuration(45)).toBe('45m')
    expect(formatReminderDuration(195)).toBe('3h 15m')
    expect(formatReminderDuration(7121)).toBe('4d 22h')
  })

  it('renders singular/plural count and translated task in login reminder modal', async () => {
    const { wrapper, store } = await setup(LoginPendingReminderModal)
    store.reminders = [{
      id: 'rem-1',
      transactionId: 'tx-1',
      routePath: '/gate-out',
      plateNumber: 'B 123 CA',
      dailySequence: 2,
      pendingTask: 'Pemeriksaan Akhir & Gate Out',
      durationMinutes: 7121,
      category: 'NEED_ACTION',
      isMyAction: true,
    }]
    await flushPromises()
    expect(wrapper.text()).toContain('1 transaction')
    expect(wrapper.text()).not.toContain('1 transactions')
    expect(wrapper.text()).toContain('Final Inspection & Gate Out')
    expect(wrapper.text()).toContain('4d 22h')

    store.reminders = [
      ...store.reminders,
      {
        id: 'rem-2',
        transactionId: 'tx-2',
        routePath: '/gbj-process',
        plateNumber: 'B 456 DE',
        category: 'NEED_ACTION',
        isMyAction: true,
      },
    ]
    store.summary = { needAction: 2, total: 2 }
    await flushPromises()
    expect(wrapper.text()).toContain('2 transactions')
  })
})
