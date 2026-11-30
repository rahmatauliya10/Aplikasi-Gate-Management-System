import { isNavigationFailure, NavigationFailureType } from 'vue-router'

const routeNames = new Set(['dashboard', 'weighbridge', 'gbb', 'gbj', 'gsp', 'qc', 'gate-out'])
const legacyPaths = {
  '/': 'dashboard',
  '/dashboard': 'dashboard',
  '/weighbridge': 'weighbridge',
  '/gbb': 'gbb',
  '/gbb-process': 'gbb',
  '/gbj': 'gbj',
  '/gbj-process': 'gbj',
  '/gsp': 'gsp',
  '/gsp-process': 'gsp',
  '/qc': 'qc',
  '/qc-verification': 'qc',
  '/gate-out': 'gate-out',
}

export function resolveReminderLocation(item) {
  const id = item?.transactionId
  if (typeof id !== 'string' || !id.trim() || id !== id.trim()) return null
  const path = item.targetRoute || item.routePath
  const legacyName = Object.prototype.hasOwnProperty.call(legacyPaths, path) ? legacyPaths[path] : null
  const name = item.targetRouteName || legacyName
  if (!routeNames.has(name)) return null
  return { name, query: { transactionId: id } }
}

export function canAccessReminderRoute(user, meta) {
  if (!user) return false
  if (user.role === 'ADMIN') return true
  if (meta.roles?.length && !meta.roles.includes(user.role)) return false
  if (!meta.warehouseCode) return true
  if (user.role === 'SECURITY') return true
  return ['WAREHOUSE', 'QC'].includes(user.role) &&
    Array.isArray(user.warehouseAccess) && user.warehouseAccess.includes(meta.warehouseCode)
}

export async function navigateToReminder({ item, router, user, markAsRead, onSuccess, warn }) {
  const location = resolveReminderLocation(item)
  if (!location) {
    warn('Invalid notification target. Please reload your task list.')
    return false
  }
  try {
    const resolved = router.resolve(location)
    if (resolved.name !== location.name || !canAccessReminderRoute(user, resolved.meta)) {
      warn('This follow-up belongs to another department or you do not have access.')
      return false
    }
    const failure = await router.push(location)
    if (failure && !isNavigationFailure(failure, NavigationFailureType.duplicated)) return false
    const current = router.currentRoute.value
    if (current.name !== location.name || current.query.transactionId !== location.query.transactionId) {
      warn('Transaction could not be opened. Check your access or session.')
      return false
    }
    // Reading a notification is separate from the operational transaction workflow.
    await markAsRead(item.id)
    onSuccess()
    return true
  } catch {
    warn('Transaction could not be opened yet. Please try again.')
    return false
  }
}
