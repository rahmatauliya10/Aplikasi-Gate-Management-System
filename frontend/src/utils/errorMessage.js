/**
 * ============================================
 * GMS - Error Message Utility
 * ============================================
 * Centralized error handler to convert technical
 * errors into human-readable messages.
 * ============================================
 */

const formatMessageList = (items) => {
  if (!Array.isArray(items) || items.length === 0) return null;
  const cleaned = items
    .filter((item) => typeof item === 'string' && item.trim())
    .map((item) => item.trim());
  return cleaned.length > 0 ? [...new Set(cleaned)].join('; ') : null;
};

export const getErrorMessage = (error) => {
  const data = error?.response?.data;

  // Prefer structured validation details array when multiple fields failed validation
  const detailsMessage = formatMessageList(data?.details) || formatMessageList(data?.message);
  if (detailsMessage) {
    return detailsMessage;
  }

  // If it's from our global exception filter, backend already gives formatted message
  if (typeof data?.message === 'string' && data.message.trim()) {
    return data.message;
  }

  // If backend couldn't format it, map based on status
  const status = error?.response?.status;

  if (error?.message === 'Network Error' || error?.code === 'ERR_NETWORK') {
    return 'Unable to connect to the server.';
  }

  switch (status) {
    case 400:
      return 'Submitted data is invalid. Please review the form.';
    case 401:
      return 'Your login session has expired. Please log in again.';
    case 403:
      return 'You do not have permission to access this page.';
    case 404:
      return 'Requested data or page was not found.';
    case 409:
      return 'Data already exists or a conflict occurred.';
    case 422:
      return 'Data validation failed. Please check all required fields.';
    case 500:
      return 'A server error occurred. Please contact the administrator.';
    case 502:
    case 503:
    case 504:
      return 'Backend server is not responding. Ensure the backend service and API port are active.';
    default:
      // Fallback
      return error?.message || 'An unexpected error occurred.';
  }
};
