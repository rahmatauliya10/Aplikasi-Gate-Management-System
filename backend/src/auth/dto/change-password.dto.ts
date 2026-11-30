import { ApiProperty } from '@nestjs/swagger';
import { IsNotEmpty, IsString, MaxLength } from 'class-validator';
import { IsStrongNistPassword } from '../../common/validators/password-policy.validator';

export class ChangePasswordDto {
  @ApiProperty({ example: 'currentPassword12345' })
  @IsNotEmpty({ message: 'Current password is required' })
  @IsString()
  currentPassword: string;

  @ApiProperty({
    example: 'SjaGate2026',
    description: 'New password (8-72 chars, lowercase, uppercase, and digit)',
  })
  @IsNotEmpty({ message: 'Password baru wajib diisi' })
  @IsString()
  @MaxLength(72, { message: 'Password maksimal 72 karakter' })
  @IsStrongNistPassword()
  newPassword: string;

  @ApiProperty({ example: 'Correct-Horse-Battery-Staple-2026!' })
  @IsNotEmpty({ message: 'Confirm password is required' })
  @IsString()
  confirmPassword: string;
}
