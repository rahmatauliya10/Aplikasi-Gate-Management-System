import { describe, it, expect } from 'vitest';
import {
  getPasswordChecks,
  getPasswordValidationError,
} from '../utils/passwordPolicy';

describe('passwordPolicy (8-72 chars, a-z, A-Z, 0-9)', () => {
  it('marks all 5 checks as met for a valid password', () => {
    const checks = getPasswordChecks('SjaGate2026');
    expect(checks.map((c) => c.label)).toEqual([
      'Minimum 8 characters',
      'Lowercase letter (a-z)',
      'Uppercase letter (A-Z)',
      'Number (0-9)',
      'Maximum 72 characters',
    ]);
    expect(checks.every((c) => c.met)).toBe(true);
    expect(getPasswordValidationError('SjaGate2026')).toBeNull();
  });

  it('reports specific unmet requirements when password fails rules', () => {
    expect(getPasswordValidationError('abc1234')).toContain('Minimum 8 characters');
    expect(getPasswordValidationError('abc1234')).toContain('Uppercase letter (A-Z)');
    expect(getPasswordValidationError('ABCDEFGH')).toContain('Lowercase letter (a-z)');
    expect(getPasswordValidationError('Abcdefgh')).toContain('Number (0-9)');
    expect(getPasswordValidationError('Ab1' + 'a'.repeat(70))).toContain(
      'Maximum 72 characters',
    );
  });
});
