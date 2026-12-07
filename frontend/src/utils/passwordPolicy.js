export const PASSWORD_MIN_LENGTH = 8;
export const PASSWORD_MAX_LENGTH = 72;

export const getPasswordChecks = (password = '') => {
  const value = typeof password === 'string' ? password : '';
  return [
    {
      key: 'minLength',
      label: `Minimum ${PASSWORD_MIN_LENGTH} characters`,
      met: value.length >= PASSWORD_MIN_LENGTH,
    },
    {
      key: 'lowercase',
      label: 'Lowercase letter (a-z)',
      met: /[a-z]/.test(value),
    },
    {
      key: 'uppercase',
      label: 'Uppercase letter (A-Z)',
      met: /[A-Z]/.test(value),
    },
    {
      key: 'number',
      label: 'Number (0-9)',
      met: /[0-9]/.test(value),
    },
    {
      key: 'maxLength',
      label: `Maximum ${PASSWORD_MAX_LENGTH} characters`,
      met: value.length > 0 && value.length <= PASSWORD_MAX_LENGTH,
    },
  ];
};

export const getPasswordValidationError = (password = '') => {
  const value = typeof password === 'string' ? password : '';
  if (!value) {
    return 'New password is required.';
  }
  const unmet = getPasswordChecks(value)
    .filter((check) => !check.met)
    .map((check) => check.label);
  return unmet.length > 0
    ? `Password requirements not met: ${unmet.join(', ')}.`
    : null;
};
