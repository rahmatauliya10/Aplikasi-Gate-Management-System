import {
  registerDecorator,
  ValidationOptions,
  ValidationArguments,
} from 'class-validator';
import { BLOCKED_PASSWORDS_SET } from './blocked-passwords.data';

export const PASSWORD_MIN_LENGTH = 8;
export const PASSWORD_MAX_LENGTH = 72;

export function getPasswordPolicyViolations(value: unknown): string[] {
  if (typeof value !== 'string') {
    return ['Password harus berupa teks'];
  }

  const violations: string[] = [];
  if (value.length < PASSWORD_MIN_LENGTH) {
    violations.push(`Minimal ${PASSWORD_MIN_LENGTH} karakter`);
  }
  if (value.length > PASSWORD_MAX_LENGTH) {
    violations.push(`Maksimal ${PASSWORD_MAX_LENGTH} karakter`);
  }
  if (!/[a-z]/.test(value)) {
    violations.push('Huruf kecil (a-z)');
  }
  if (!/[A-Z]/.test(value)) {
    violations.push('Huruf besar (A-Z)');
  }
  if (!/[0-9]/.test(value)) {
    violations.push('Angka (0-9)');
  }
  if (BLOCKED_PASSWORDS_SET.has(value.trim().toLowerCase())) {
    violations.push('Tidak boleh menggunakan kata sandi umum atau terkompromi');
  }
  return violations;
}

export function IsStrongNistPassword(validationOptions?: ValidationOptions) {
  return function (object: object, propertyName: string) {
    registerDecorator({
      name: 'isStrongNistPassword',
      target: object.constructor,
      propertyName: propertyName,
      options: validationOptions,
      validator: {
        validate(value: unknown) {
          return getPasswordPolicyViolations(value).length === 0;
        },
        defaultMessage(args: ValidationArguments) {
          const violations = getPasswordPolicyViolations(args.value);
          return violations.length > 0
            ? `Syarat password belum terpenuhi: ${violations.join(', ')}.`
            : 'Password harus 8-72 karakter serta mengandung huruf kecil (a-z), huruf besar (A-Z), dan angka (0-9).';
        },
      },
    });
  };
}
