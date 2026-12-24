import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';
import {
  assertSafePathSegment,
  openContainedFileReadOnly,
  PathSecurityError,
  readContainedFileBuffer,
  resolveContainedPath,
  safeUnlinkContainedFile,
  writeContainedFileExclusive,
} from './secure-path.util';
import { validateMagicBytes } from './magic-byte.util';

describe('secure-path.util', () => {
  let tempRoot: string;
  let outsideDir: string;

  beforeEach(() => {
    tempRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'gms-secure-path-'));
    outsideDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gms-outside-'));
  });

  afterEach(() => {
    fs.rmSync(tempRoot, { recursive: true, force: true });
    fs.rmSync(outsideDir, { recursive: true, force: true });
  });

  describe('assertSafePathSegment', () => {
    it('accepts valid UUIDs, alphanumeric IDs, and checklist codes unchanged', () => {
      expect(
        assertSafePathSegment(
          '550e8400-e29b-41d4-a716-446655440000',
          'transactionId',
        ),
      ).toBe('550e8400-e29b-41d4-a716-446655440000');
      expect(assertSafePathSegment('tx-123_abc', 'transactionId')).toBe(
        'tx-123_abc',
      );
      expect(assertSafePathSegment('DOOR_SEAL_GOOD', 'item.code')).toBe(
        'DOOR_SEAL_GOOD',
      );
    });

    it('rejects traversal, separators, null bytes, and empty segments', () => {
      for (const bad of [
        '',
        '../etc/passwd',
        'tx/../other',
        'a/b',
        'a\\b',
        'tx\0evil',
        '.hidden',
        'space bad',
        'colon:drive',
      ]) {
        expect(() => assertSafePathSegment(bad, 'transactionId')).toThrow(
          PathSecurityError,
        );
      }
    });
  });

  describe('resolveContainedPath', () => {
    it('resolves valid relative and absolute contained paths', () => {
      const rel = resolveContainedPath(tempRoot, 'warehouse/test.png');
      expect(rel).toBe(path.join(tempRoot, 'warehouse', 'test.png'));

      const abs = resolveContainedPath(
        tempRoot,
        path.join(tempRoot, 'quarantine', 'a.jpg'),
        { allowAbsoluteCandidate: true },
      );
      expect(abs).toBe(path.join(tempRoot, 'quarantine', 'a.jpg'));
    });

    it('rejects traversal, null bytes, and absolute paths when disallowed', () => {
      expect(() =>
        resolveContainedPath(tempRoot, '../outside/secret.txt'),
      ).toThrow(PathSecurityError);
      expect(() =>
        resolveContainedPath(tempRoot, 'sub/../../outside.txt'),
      ).toThrow(PathSecurityError);
      expect(() => resolveContainedPath(tempRoot, 'a\0b.png')).toThrow(
        PathSecurityError,
      );
      expect(() =>
        resolveContainedPath(tempRoot, path.join(outsideDir, 'x.png')),
      ).toThrow(PathSecurityError);
      expect(() =>
        resolveContainedPath(tempRoot, path.join(outsideDir, 'x.png'), {
          allowAbsoluteCandidate: true,
        }),
      ).toThrow(PathSecurityError);
    });

    it('rejects base dir itself unless allowBaseDir is true', () => {
      expect(() =>
        resolveContainedPath(tempRoot, '.', { allowAbsoluteCandidate: false }),
      ).toThrow(PathSecurityError);
      expect(
        resolveContainedPath(tempRoot, tempRoot, {
          allowAbsoluteCandidate: true,
          allowBaseDir: true,
        }),
      ).toBe(path.resolve(tempRoot));
    });

    it('rejects symlinks pointing outside trusted base dir (when OS allows symlinks)', () => {
      const secretFile = path.join(outsideDir, 'secret.txt');
      fs.writeFileSync(secretFile, 'top-secret');
      const linkPath = path.join(tempRoot, 'escape-link.txt');
      let symlinkCreated = false;
      try {
        fs.symlinkSync(secretFile, linkPath);
        symlinkCreated = true;
      } catch {
        // Windows non-elevated environment may disallow file symlinks
      }
      if (symlinkCreated) {
        expect(() => resolveContainedPath(tempRoot, 'escape-link.txt')).toThrow(
          PathSecurityError,
        );
        expect(validateMagicBytes(linkPath, 'image/jpeg', tempRoot)).toBe(
          false,
        );
        expect(
          safeUnlinkContainedFile(tempRoot, linkPath, {
            allowAbsoluteCandidate: true,
          }),
        ).toBe(false);
        expect(fs.existsSync(secretFile)).toBe(true);
      }
    });
  });

  describe('exclusive write, O_NOFOLLOW read, and safe unlink', () => {
    it('writes exclusively, reads via descriptor, validates magic bytes, and unlinks safely', () => {
      const pngBytes = Buffer.from([
        0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00,
      ]);
      const fullPath = writeContainedFileExclusive(
        tempRoot,
        'evidence-1.png',
        pngBytes,
      );
      expect(fs.existsSync(fullPath)).toBe(true);

      // Exclusive write must refuse silently overwriting existing file
      expect(() =>
        writeContainedFileExclusive(tempRoot, 'evidence-1.png', pngBytes),
      ).toThrow();

      // Read via O_NOFOLLOW descriptor
      const readBack = readContainedFileBuffer(tempRoot, 'evidence-1.png');
      expect(readBack.equals(pngBytes)).toBe(true);

      const opened = openContainedFileReadOnly(tempRoot, fullPath, {
        allowAbsoluteCandidate: true,
      });
      fs.closeSync(opened.fd);

      // Magic byte validation with trusted allowedBaseDir
      expect(validateMagicBytes(fullPath, 'image/png', tempRoot)).toBe(true);
      expect(validateMagicBytes(fullPath, 'image/png', outsideDir)).toBe(false);

      // Safe unlink refuses outside paths
      const outsideFile = path.join(outsideDir, 'keep.png');
      fs.writeFileSync(outsideFile, pngBytes);
      expect(
        safeUnlinkContainedFile(tempRoot, outsideFile, {
          allowAbsoluteCandidate: true,
        }),
      ).toBe(false);
      expect(fs.existsSync(outsideFile)).toBe(true);

      // Safe unlink succeeds on valid contained file
      expect(safeUnlinkContainedFile(tempRoot, 'evidence-1.png')).toBe(true);
      expect(fs.existsSync(fullPath)).toBe(false);
    });
  });
});
