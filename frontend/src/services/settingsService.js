import api from './api'

const BUNDLE_BACKUP_ID_RE = /^BKP-\d{4}-\d{2}-\d{2}T\d{2}-\d{2}-\d{2}-\d+Z$/

const settingsService = {
  async getBackupStatus() {
    const response = await api.get('/settings/database/status')
    return response.data
  },

  async getBackupHistory() {
    const response = await api.get('/settings/database/history')
    return response.data
  },

  async getSystemHealthSummary() {
    const response = await api.get('/admin/system-health/summary')
    return response.data
  },

  async triggerBackup(type = 'MANUAL_EXPLICIT') {
    const response = await api.post('/settings/database/trigger', { type }, {
      skipAuthRetry: true,
    })
    return response.data
  },

  async downloadBackup() {
    const response = await api.post('/settings/database/backup', {}, {
      responseType: 'blob',
      timeout: 60000,
      skipAuthRetry: true,
    })
    return response
  },

  async downloadBackupBundle(backupId) {
    if (typeof backupId !== 'string' || !BUNDLE_BACKUP_ID_RE.test(backupId.trim())) {
      throw new Error('Format backupId tidak valid untuk unduh bundle riwayat.')
    }
    const response = await api.get(
      `/settings/database/download-bundle/${encodeURIComponent(backupId.trim())}`,
      {
        responseType: 'blob',
        timeout: 60000,
      },
    )
    return response
  },

  async restoreDatabase(backupData, adminPassword) {
    const response = await api.post('/settings/database/restore', {
      backupData,
      adminPassword,
    }, {
      timeout: 90000,
      skipAuthRetry: true,
    })
    return response.data
  }
}

export default settingsService
