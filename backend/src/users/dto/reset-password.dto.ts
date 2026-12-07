import { ApiProperty } from '@nestjs/swagger';
import { IsNotEmpty, IsString, MaxLength } from 'class-validator';
import { IsStrongNistPassword } from '../../common/validators/password-policy.validator';

export class ResetPasswordDto {
  @ApiProperty({
    example: 'SjaGate2026',
    description: 'New password (8-72 chars, lowercase, uppercase, and digit)',
  })
  @IsString()
  @IsNotEmpty({ message: 'Password wajib diisi' })
  @MaxLength(72, { message: 'Password maksimal 72 karakter' })
  @IsStrongNistPassword()
  password: string;
}
