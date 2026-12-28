import {
  parsePgMajorVersion,
  evaluatePgBackupCompatibility,
} from './database-backup.service';

describe('PostgreSQL Client/Server Backup Compatibility Preflight (v6.0.2)', () => {
  it('parses major versions from pg_dump --version and SHOW server_version outputs', () => {
    expect(parsePgMajorVersion('pg_dump (PostgreSQL) 15.20')).toBe(15);
    expect(parsePgMajorVersion('pg_dump (PostgreSQL) 19.0')).toBe(19);
    expect(parsePgMajorVersion('15.18')).toBe(15);
    expect(parsePgMajorVersion('15.18 (Alpine 15.18-r0)')).toBe(15);
    expect(parsePgMajorVersion('17.4')).toBe(17);
    expect(parsePgMajorVersion('')).toBeNull();
    expect(parsePgMajorVersion('unknown version')).toBeNull();
  });

  it('allows exact major version match (PG15 client -> PG15 server)', () => {
    expect(evaluatePgBackupCompatibility(15, 15)).toEqual({
      compatible: true,
      status: 'MATCHED',
    });
  });

  it('rejects newer client against older server fail-closed (PG19 -> PG15)', () => {
    const res = evaluatePgBackupCompatibility(19, 15);
    expect(res.compatible).toBe(false);
    expect(res.status).toBe('CLIENT_NEWER');
    expect(res.reason).toContain('19');
    expect(res.reason).toContain('15');
  });

  it('rejects older client against newer server fail-closed (PG15 -> PG16)', () => {
    const res = evaluatePgBackupCompatibility(15, 16);
    expect(res.compatible).toBe(false);
    expect(res.status).toBe('CLIENT_OLDER');
  });

  it('rejects unknown client or server versions fail-closed', () => {
    expect(evaluatePgBackupCompatibility(null, 15)).toMatchObject({
      compatible: false,
      status: 'UNKNOWN',
    });
    expect(evaluatePgBackupCompatibility(15, null)).toMatchObject({
      compatible: false,
      status: 'UNKNOWN',
    });
  });
});
