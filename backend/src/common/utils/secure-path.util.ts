import * as fs from 'fs';
import * as path from 'path';

const SAFE_SEGMENT_PATTERN = /^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$/;
const O_NOFOLLOW_FLAG =
  typeof fs.constants.O_NOFOLLOW === 'number' ? fs.constants.O_NOFOLLOW : 0;

export class PathSecurityError extends Error {
  constructor(message: string) {
    super(message);
    this.name = 'PathSecurityError';
  }
}

/**
 * Validates an identifier segment used inside a generated filename (e.g. transactionId or checklist code).
 * Allows UUIDs, alphanumeric IDs, underscores, and hyphens without mutating valid values.
 */
export function assertSafePathSegment(value: string, label: string): string {
  if (typeof value !== 'string' || value.length === 0) {
    throw new PathSecurityError(
      `Segment ${label} wajib berupa string non-kosong.`,
    );
  }
  if (
    value.includes('\0') ||
    value.includes('/') ||
    value.includes('\\') ||
    value.includes('..') ||
    !SAFE_SEGMENT_PATTERN.test(value)
  ) {
    throw new PathSecurityError(
      `Segment ${label} mengandung karakter yang tidak diizinkan.`,
    );
  }
  return value;
}

/**
 * Checks every existing path component from trustedBaseDir down to targetPath for symlinks/junctions.
 * If anchorDir is supplied, also verifies every existing component from anchorDir down to trustedBaseDir
 * (prevents nested trusted directories like uploads/checklist-evidence from traversing a parent symlink).
 */
export function assertNoSymlinkInRelativeChain(
  trustedBaseDir: string,
  targetPath: string,
  anchorDir?: string,
): void {
  const base = path.resolve(trustedBaseDir);
  const target = path.resolve(targetPath);

  if (anchorDir) {
    const anchor = path.resolve(anchorDir);
    const anchorRel = path.relative(anchor, base);
    if (anchorRel.startsWith('..') || path.isAbsolute(anchorRel)) {
      throw new PathSecurityError(
        'Direktori dasar penyimpanan berada di luar anchor terpercaya.',
      );
    }
    assertNoSymlinkInRelativeChain(anchor, base);
  }

  if (fs.existsSync(base)) {
    let baseStat: fs.Stats | null = null;
    try {
      baseStat = fs.lstatSync(base);
    } catch (err: any) {
      if (!(err && (err.code === 'ENOENT' || err.code === 'ENOTDIR'))) {
        throw err;
      }
    }
    if (baseStat && baseStat.isSymbolicLink()) {
      throw new PathSecurityError(
        'Direktori dasar penyimpanan tidak boleh berupa symbolic link/junction.',
      );
    }
  }

  const relative = path.relative(base, target);
  if (!relative) return;

  const segments = relative.split(path.sep).filter(Boolean);
  let cursor = base;
  for (const seg of segments) {
    cursor = path.join(cursor, seg);
    let stat: fs.Stats;
    try {
      stat = fs.lstatSync(cursor);
    } catch (err: any) {
      if (err && (err.code === 'ENOENT' || err.code === 'ENOTDIR')) {
        break;
      }
      throw err;
    }
    if (stat.isSymbolicLink()) {
      throw new PathSecurityError(
        'Operasi ditolak: komponen jalur mengandung symbolic link/junction.',
      );
    }
  }
}

export interface ResolveContainedOptions {
  /** If true, candidatePath is expected to be an absolute path inside trustedBaseDir. */
  allowAbsoluteCandidate?: boolean;
  /** If true, allows target to equal trustedBaseDir itself. */
  allowBaseDir?: boolean;
  /** Optional higher-level trusted anchor (e.g. UPLOAD_DIR) to check ancestor symlinks above trustedBaseDir. */
  anchorDir?: string;
}

/**
 * Resolves candidatePath strictly inside trustedBaseDir (derived from server config, never user request).
 * Blocks null bytes, traversal (`..`), cross-root escapes, and symlinks/junctions across segments and optional anchor chain.
 */
export function resolveContainedPath(
  trustedBaseDir: string,
  candidatePath: string,
  options: ResolveContainedOptions = {},
): string {
  if (
    typeof trustedBaseDir !== 'string' ||
    trustedBaseDir.trim().length === 0
  ) {
    throw new PathSecurityError('Trusted base directory tidak boleh kosong.');
  }
  if (typeof candidatePath !== 'string' || candidatePath.trim().length === 0) {
    throw new PathSecurityError('Jalur berkas tidak boleh kosong.');
  }
  if (trustedBaseDir.includes('\0') || candidatePath.includes('\0')) {
    throw new PathSecurityError('Jalur berkas mengandung karakter null byte.');
  }

  const base = path.resolve(trustedBaseDir);
  if (!options.allowAbsoluteCandidate && path.isAbsolute(candidatePath)) {
    throw new PathSecurityError(
      'Jalur absolut tidak diizinkan untuk input relatif.',
    );
  }

  const resolved = options.allowAbsoluteCandidate
    ? path.resolve(candidatePath)
    : path.resolve(base, candidatePath);

  const relative = path.relative(base, resolved);
  if (
    (!options.allowBaseDir && relative === '') ||
    relative.startsWith('..') ||
    path.isAbsolute(relative)
  ) {
    throw new PathSecurityError(
      'Jalur berkas berada di luar direktori penyimpanan yang diizinkan.',
    );
  }

  assertNoSymlinkInRelativeChain(base, resolved, options.anchorDir);

  if (fs.existsSync(base) && fs.existsSync(resolved)) {
    let realBase: string | null = null;
    let realTarget: string | null = null;
    try {
      realBase = fs.realpathSync(base);
      realTarget = fs.realpathSync(resolved);
    } catch (err: any) {
      if (!(err && (err.code === 'ENOENT' || err.code === 'ENOTDIR'))) {
        throw err;
      }
    }
    if (realBase && realTarget) {
      const realRel = path.relative(realBase, realTarget);
      if (
        (!options.allowBaseDir && realRel === '') ||
        realRel.startsWith('..') ||
        path.isAbsolute(realRel)
      ) {
        throw new PathSecurityError(
          'Jalur kanonikal berada di luar direktori penyimpanan yang diizinkan.',
        );
      }
    }
  }

  return resolved;
}

/**
 * Validates containment and ancestor symlinks BEFORE creating a subdirectory inside trustedBaseDir.
 */
export function ensureContainedDirectory(
  trustedBaseDir: string,
  relativeSubDir: string,
): string {
  const dirPath = resolveContainedPath(trustedBaseDir, relativeSubDir, {
    allowAbsoluteCandidate: false,
  });
  if (!fs.existsSync(dirPath)) {
    fs.mkdirSync(dirPath, { recursive: true });
  } else {
    let stat: fs.Stats | null = null;
    try {
      stat = fs.lstatSync(dirPath);
    } catch (err: any) {
      if (err && (err.code === 'ENOENT' || err.code === 'ENOTDIR')) {
        fs.mkdirSync(dirPath, { recursive: true });
      } else {
        throw err;
      }
    }
    if (stat && (stat.isSymbolicLink() || !stat.isDirectory())) {
      throw new PathSecurityError(
        'Target direktori penyimpanan tidak valid atau berupa symbolic link/junction.',
      );
    }
  }
  return dirPath;
}

/**
 * Opens an existing contained regular file read-only with O_NOFOLLOW
 * (mitigates TOCTOU symlink swaps on POSIX/Linux) and verifies the opened fd is a regular file.
 * Fails closed on ENOENT, ENOTDIR, ELOOP, or non-regular files.
 */
export function openContainedFileReadOnly(
  trustedBaseDir: string,
  candidatePath: string,
  options: ResolveContainedOptions = {},
): { fd: number; resolvedPath: string } {
  const resolvedPath = resolveContainedPath(
    trustedBaseDir,
    candidatePath,
    options,
  );
  const fd = fs.openSync(resolvedPath, fs.constants.O_RDONLY | O_NOFOLLOW_FLAG);
  try {
    const stat = fs.fstatSync(fd);
    if (!stat.isFile()) {
      throw new PathSecurityError('Target bukan berkas reguler yang valid.');
    }
    return { fd, resolvedPath };
  } catch (err) {
    fs.closeSync(fd);
    throw err;
  }
}

/**
 * Reads an existing contained regular file completely via a single O_NOFOLLOW descriptor.
 */
export function readContainedFileBuffer(
  trustedBaseDir: string,
  candidatePath: string,
  options: ResolveContainedOptions = {},
): Buffer {
  const { fd } = openContainedFileReadOnly(
    trustedBaseDir,
    candidatePath,
    options,
  );
  try {
    return fs.readFileSync(fd);
  } finally {
    fs.closeSync(fd);
  }
}

/**
 * Writes a new regular file strictly inside trustedBaseDir (optionally anchored to anchorDir)
 * after validating parent containment and symlink safety BEFORE mkdirSync.
 * Uses `flag: 'wx'` (atomic O_WRONLY | O_CREAT | O_EXCL) so symlinks are never followed and
 * existing evidence files cannot be overwritten silently.
 */
export function writeContainedFileExclusive(
  trustedBaseDir: string,
  relativeFileName: string,
  data: Buffer,
  anchorDir?: string,
): string {
  const base = path.resolve(trustedBaseDir);
  if (anchorDir) {
    assertNoSymlinkInRelativeChain(anchorDir, base);
  }

  if (fs.existsSync(base)) {
    let baseStat: fs.Stats | null = null;
    try {
      baseStat = fs.lstatSync(base);
    } catch (err: any) {
      if (err && (err.code === 'ENOENT' || err.code === 'ENOTDIR')) {
        fs.mkdirSync(base, { recursive: true });
      } else {
        throw err;
      }
    }
    if (baseStat && (baseStat.isSymbolicLink() || !baseStat.isDirectory())) {
      throw new PathSecurityError(
        'Direktori target penyimpanan tidak boleh berupa symbolic link/junction atau non-direktori.',
      );
    }
  } else {
    fs.mkdirSync(base, { recursive: true });
  }

  const resolvedPath = resolveContainedPath(base, relativeFileName, {
    allowAbsoluteCandidate: false,
    anchorDir,
  });
  // `wx` opens atomically with O_WRONLY | O_CREAT | O_EXCL (refuses symlinks and silent overwrites).
  fs.writeFileSync(resolvedPath, data, { flag: 'wx', mode: 0o600 });
  return resolvedPath;
}

/**
 * Safely deletes a regular file strictly contained inside trustedBaseDir.
 * Fails safely (returns false) if outside root, missing, invalid parent, or symlink.
 */
export function safeUnlinkContainedFile(
  trustedBaseDir: string,
  candidatePath: string,
  options: ResolveContainedOptions = {},
): boolean {
  let resolvedPath: string;
  try {
    resolvedPath = resolveContainedPath(trustedBaseDir, candidatePath, options);
  } catch {
    return false;
  }

  let stat: fs.Stats;
  try {
    stat = fs.lstatSync(resolvedPath);
  } catch {
    return false;
  }

  if (stat.isSymbolicLink() || !stat.isFile()) {
    return false;
  }

  fs.unlinkSync(resolvedPath);
  return true;
}
