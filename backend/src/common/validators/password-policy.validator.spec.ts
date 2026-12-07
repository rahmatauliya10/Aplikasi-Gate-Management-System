import { validate } from 'class-validator';
import { ChangePasswordDto } from '../../auth/dto/change-password.dto';
import { ResetPasswordDto } from '../../users/dto/reset-password.dto';

describe('Password Policy Validator (8-72 chars, a-z, A-Z, 0-9)', () => {
  it('should accept valid 8-72 character passwords containing lowercase, uppercase, and digit', async () => {
    for (const validPwd of [
      'SjaGate1',
      'PassWord2026!',
      'Abcdef12'.repeat(9),
    ]) {
      const dto = new ChangePasswordDto();
      dto.currentPassword = 'OldPassword1';
      dto.newPassword = validPwd;
      dto.confirmPassword = validPwd;

      const errors = await validate(dto);
      expect(errors).toHaveLength(0);
    }
  });

  it('should reject passwords shorter than 8 characters', async () => {
    const dto = new ResetPasswordDto();
    dto.password = 'Abcd123';

    const errors = await validate(dto);
    expect(errors.length).toBeGreaterThan(0);
    expect(errors[0].constraints?.isStrongNistPassword).toContain(
      'Minimal 8 karakter',
    );
  });

  it('should reject passwords longer than 72 characters', async () => {
    const dto = new ResetPasswordDto();
    dto.password = 'Ab1' + 'a'.repeat(70);

    const errors = await validate(dto);
    expect(errors.length).toBeGreaterThan(0);
    const messages = Object.values(errors[0].constraints || {});
    expect(
      messages.some(
        (m) =>
          m.includes('Maksimal 72 karakter') ||
          m.includes('maksimal 72 karakter'),
      ),
    ).toBe(true);
  });

  it('should reject passwords missing lowercase, uppercase, or digits', async () => {
    const cases = [
      { password: 'PASSWORD123', expected: 'Huruf kecil (a-z)' },
      { password: 'password123', expected: 'Huruf besar (A-Z)' },
      { password: 'PasswordOnly', expected: 'Angka (0-9)' },
    ];

    for (const { password, expected } of cases) {
      const dto = new ResetPasswordDto();
      dto.password = password;
      const errors = await validate(dto);
      expect(errors.length).toBeGreaterThan(0);
      expect(errors[0].constraints?.isStrongNistPassword).toContain(expected);
    }
  });

  it('should reject non-string or null values', async () => {
    for (const invalid of [12345678, null]) {
      const dto = new ResetPasswordDto();
      (dto as any).password = invalid;
      const errors = await validate(dto);
      expect(errors.length).toBeGreaterThan(0);
    }
  });

  it('should reject compromised or dictionary passwords in blocklist', async () => {
    const dto = new ResetPasswordDto();
    dto.password = '09876543210987Access';

    const errors = await validate(dto);
    expect(errors.length).toBeGreaterThan(0);
    expect(errors[0].constraints?.isStrongNistPassword).toContain(
      'Tidak boleh menggunakan kata sandi umum atau terkompromi',
    );
  });
});
