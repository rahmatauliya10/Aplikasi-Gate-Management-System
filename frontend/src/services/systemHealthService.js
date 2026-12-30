import api from './api'

const systemHealthService = {
  async getSummary({ signal } = {}) {
    const response = await api.get('/admin/system-health/summary', {
      signal,
      timeout: 10000,
    })
    return response.data
  },

  async getTrends(range = '24h', { signal } = {}) {
    const response = await api.get('/admin/system-health/trends', {
      params: { range },
      signal,
      timeout: 10000,
    })
    return response.data
  },

  async getEvents({ page = 1, limit = 20, status = 'ALL', priority } = {}, { signal } = {}) {
    const params = { page, limit, status }
    if (priority && priority !== 'ALL') {
      params.priority = priority
    }
    const response = await api.get('/admin/system-health/events', {
      params,
      signal,
      timeout: 10000,
    })
    return response.data
  },
}

export default systemHealthService
