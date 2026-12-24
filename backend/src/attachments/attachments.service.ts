import {
  Injectable,
  NotFoundException,
  ForbiddenException,
  BadRequestException,
  InternalServerErrorException,
  Logger,
} from '@nestjs/common';
import { PrismaService } from '../prisma/prisma.service';
import { ActivityLogsService } from '../activity-logs/activity-logs.service';
import { AuthorizationScopeService } from '../auth/authorization-scope.service';
import { AttachmentType } from '@prisma/client';
import type { JwtPayloadUser } from '../common/decorators/current-user.decorator';
import * as fs from 'fs';
import * as path from 'path';
import * as crypto from 'crypto';
import { validateMagicBytes } from '../common/utils/magic-byte.util';
import {
  ensureContainedDirectory,
  PathSecurityError,
  readContainedFileBuffer,
  resolveContainedPath,
  safeUnlinkContainedFile,
} from '../common/utils/secure-path.util';
import type { Response } from 'express';
import { UploadAttachmentDto } from './dto/upload-attachment.dto';

// Shared with the standalone maintenance CLI.
const recovery = require(
  path.resolve(process.cwd(), 'scripts/attachment-recovery'),
);

const ALLOWED_MODULES = [
  'qc',
  'warehouse',
  'gate',
  'weighbridge',
  'general',
  'system',
];

@Injectable()
export class AttachmentsService {
  private readonly logger = new Logger(AttachmentsService.name);

  constructor(
    private readonly prisma: PrismaService,
    private readonly activityLogsService: ActivityLogsService,
    private readonly authorizationScopeService: AuthorizationScopeService,
  ) {}

  private get baseUploadDir(): string {
    const uploadDir = process.env.UPLOAD_DIR || './uploads';
    return path.resolve(uploadDir);
  }

  private get quarantineDir(): string {
    const dir = path.join(this.baseUploadDir, 'quarantine');
    if (!fs.existsSync(dir)) fs.mkdirSync(dir, { recursive: true });
    return dir;
  }

  private normalizeStoragePath(rawPath: string | null | undefined): string {
    if (!rawPath) return '';
    return rawPath
      .replace(/^(uploads[/\\]|\/app\/uploads[/\\])/, '')
      .replace(/^[/\\]+/, '')
      .replace(/\\/g, '/')
      .toLowerCase();
  }

  /**
   * Rechecks every persisted file reference immediately before quarantine.
   * A query failure is fail-closed: the caller must retain the source file.
   */
  private async isStoragePathUnreferenced(
    relativePath: string,
  ): Promise<boolean> {
    const normalized = this.normalizeStoragePath(relativePath);
    if (!normalized) return false;

    try {
      const [attachments, corrections, issues] = await Promise.all([
        this.prisma.attachment.findMany({
          select: { filePath: true, fileName: true },
        }),
        (this.prisma as any).transactionCorrection.findMany({
          where: { evidenceUrl: { not: null } },
          select: { evidenceUrl: true },
        }),
        (this.prisma as any).systemIssue.findMany({
          where: { screenshotUrl: { not: null } },
          select: { screenshotUrl: true },
        }),
      ]);

      const references = [
        ...attachments.flatMap((record: any) => [
          record.filePath,
          record.fileName,
        ]),
        ...corrections.map((record: any) => record.evidenceUrl),
        ...issues.map((record: any) => record.screenshotUrl),
      ];
      return !references.some(
        (candidate) => this.normalizeStoragePath(candidate) === normalized,
      );
    } catch (error: any) {
      const failClosed = new Error(
        'Unable to revalidate storage references before quarantine',
      );
      (failClosed as any).code = 'REFERENCE_QUERY_FAILED';
      (failClosed as any).cause = error;
      throw failClosed;
    }
  }

  async processQuarantineUpload(
    file: any,
    transactionId: string,
    dto: UploadAttachmentDto,
    user: JwtPayloadUser,
    ipAddress?: string,
  ) {
    if (!file || !file.path) {
      throw new BadRequestException('Berkas lampiran wajib diunggah.');
    }

    let safeTempPath: string;
    try {
      safeTempPath = resolveContainedPath(this.quarantineDir, file.path, {
        allowAbsoluteCandidate: true,
        anchorDir: this.baseUploadDir,
      });
    } catch (pathErr: any) {
      if (pathErr instanceof PathSecurityError) {
        throw new BadRequestException(
          'Jalur berkas sementara unggahan tidak valid atau berada di luar karantina.',
        );
      }
      throw pathErr;
    }

    let safeDestPath: string | null = null;

    try {
      if (!transactionId) {
        throw new BadRequestException('ID Transaksi wajib diberikan.');
      }

      const scope = this.authorizationScopeService.getTransactionScope(user);
      const targetTx = await this.prisma.transaction.findFirst({
        where: {
          id: transactionId,
          ...scope,
        },
      });

      if (!targetTx) {
        throw new NotFoundException(
          'Transaksi tidak ditemukan atau Anda tidak memiliki akses ke transaksi ini.',
        );
      }

      if (
        ['COMPLETED', 'CANCELLED'].includes(targetTx.status) &&
        user.role !== 'ADMIN'
      ) {
        throw new BadRequestException(
          'Lampiran tidak dapat ditambahkan pada transaksi berstatus terminal (COMPLETED/CANCELLED).',
        );
      }
      // 0. Module path containment check
      const rawModule = (dto.module || 'general').trim().toLowerCase();
      if (
        rawModule.includes('..') ||
        rawModule.includes('/') ||
        rawModule.includes('\\') ||
        rawModule.includes('\0')
      ) {
        throw new BadRequestException(
          'Nama modul mengandung karakter path traversal yang dilarang.',
        );
      }

      if (!ALLOWED_MODULES.includes(rawModule)) {
        throw new BadRequestException(
          `Modul ${rawModule} tidak terdaftar pada approved allowlist.`,
        );
      }

      const destDirCheck = resolveContainedPath(this.baseUploadDir, rawModule, {
        allowAbsoluteCandidate: false,
      });
      const relativeDir = path.relative(this.baseUploadDir, destDirCheck);
      if (relativeDir.startsWith('..') || path.isAbsolute(relativeDir)) {
        throw new BadRequestException(
          'Target direktori modul tidak berada dalam root penyimpanan unggahan.',
        );
      }

      // 1. Magic byte validation (confined strictly to trusted quarantine directory)
      const isValidMagic = validateMagicBytes(
        safeTempPath,
        file.mimetype,
        this.quarantineDir,
      );
      if (!isValidMagic) {
        throw new BadRequestException(
          'Tipe berkas tidak valid atau isi berkas tidak cocok dengan ekstensi/MIME type yang diklaim.',
        );
      }

      // 2. Compute SHA-256 checksum & read file buffer via O_NOFOLLOW contained descriptor
      const fileBuffer = readContainedFileBuffer(
        this.quarantineDir,
        safeTempPath,
        { allowAbsoluteCandidate: true },
      );
      const sha256 = crypto
        .createHash('sha256')
        .update(fileBuffer)
        .digest('hex');

      // 3. Generate UUID physical filename and unique attachment lineage ID
      const ext = path.extname(file.originalname).toLowerCase();
      const uuidFilename = `${crypto.randomUUID()}${ext}`;
      const destDir = ensureContainedDirectory(this.baseUploadDir, rawModule);
      const destPath = resolveContainedPath(
        this.baseUploadDir,
        path.join(rawModule, uuidFilename),
        { allowAbsoluteCandidate: false },
      );
      safeDestPath = destPath;
      const relativeFilePath = path
        .relative(this.baseUploadDir, destPath)
        .replace(/\\/g, '/');

      const attachmentLineageId = crypto.randomUUID();
      const attachmentType = dto.attachmentType || AttachmentType.OTHER;

      // 4. Move physical file from quarantine to permanent storage FIRST
      try {
        fs.renameSync(safeTempPath, destPath);
      } catch (moveErr: any) {
        this.logger.error(
          `Failed to move physical file: ${moveErr.message}`,
          moveErr.stack,
        );
        throw new InternalServerErrorException(
          'Gagal memindahkan berkas fisik ke lokasi permanen.',
        );
      }

      // 5. Create Attachment record & audit log in atomic DB transaction
      let attachment: any;
      try {
        attachment = await this.prisma.$transaction(async (prismaTx) => {
          const created = await prismaTx.attachment.create({
            data: {
              attachmentLineageId,
              transactionId,
              module: rawModule.toUpperCase(),
              attachmentType,
              originalName: file.originalname,
              fileName: uuidFilename,
              filePath: relativeFilePath,
              mimeType: file.mimetype,
              size: file.size,
              description: dto.description || null,
              uploadedById: user.id,
              sha256,
              isCurrent: true,
              revision: 1,
            },
          });

          await this.activityLogsService.logAction(
            {
              userId: user.id,
              action: 'ATTACHMENT_UPLOAD',
              module: 'ATTACHMENTS',
              referenceId: created.id,
              description: `Uploaded attachment ${file.originalname} (${sha256.substring(
                0,
                8,
              )}...) for transaction ${transactionId}`,
              status: 'SUCCESS',
              ipAddress,
            },
            prismaTx,
          );

          return created;
        });
      } catch (dbErr: any) {
        // Compensating action: Safely delete moved physical file inside baseUploadDir if DB transaction fails
        if (safeDestPath) {
          try {
            safeUnlinkContainedFile(this.baseUploadDir, safeDestPath, {
              allowAbsoluteCandidate: true,
            });
          } catch (unlinkErr: any) {
            this.logger.error(
              `Compensating physical file cleanup failed: ${unlinkErr.message}`,
            );
          }
        }
        throw dbErr;
      }

      return {
        success: true,
        message: 'Lampiran berhasil diunggah dan disimpan secara aman.',
        data: attachment,
      };
    } catch (err: any) {
      // Safely cleanup temporary quarantine file inside quarantineDir on ALL error paths
      try {
        safeUnlinkContainedFile(this.quarantineDir, safeTempPath, {
          allowAbsoluteCandidate: true,
        });
      } catch (cleanupErr: any) {
        this.logger.warn(`Quarantine cleanup warning: ${cleanupErr.message}`);
      }
      if (
        err instanceof BadRequestException ||
        err instanceof ForbiddenException ||
        err instanceof NotFoundException
      ) {
        throw err;
      }
      this.logger.error(
        `Attachment processing failed: ${err.message}`,
        err.stack,
      );
      throw new InternalServerErrorException(
        'Gagal memproses lampiran. Hubungi administrator.',
      );
    }
  }

  async downloadAttachment(
    attachmentId: string,
    user: JwtPayloadUser,
    res: Response,
  ) {
    const attachment = await this.prisma.attachment.findFirst({
      where: { id: attachmentId },
      include: { transaction: true },
    });

    if (!attachment) {
      throw new NotFoundException('Lampiran tidak ditemukan.');
    }

    // Role & Warehouse Scope Authorization check
    const scope = this.authorizationScopeService.getTransactionScope(user);
    const tx = await this.prisma.transaction.findFirst({
      where: {
        id: attachment.transactionId,
        ...scope,
      },
    });

    if (!tx) {
      throw new ForbiddenException(
        'Anda tidak memiliki otoritas untuk mengunduh lampiran pada transaksi ini.',
      );
    }

    const resolvedUploadDir = path.resolve(this.baseUploadDir);
    const fullPhysicalPath = path.resolve(
      resolvedUploadDir,
      attachment.filePath,
    );

    // Path traversal safety guard
    const rel = path.relative(resolvedUploadDir, fullPhysicalPath);
    if (rel.startsWith('..') || path.isAbsolute(rel)) {
      throw new ForbiddenException('Akses jalur berkas tidak valid.');
    }

    if (!fs.existsSync(fullPhysicalPath)) {
      throw new NotFoundException(
        'Berkas fisik lampiran tidak ditemukan di penyimpanan server.',
      );
    }

    // SHA-256 integrity verification on download
    if (attachment.sha256) {
      const fileBuffer = fs.readFileSync(fullPhysicalPath);
      const computedSha256 = crypto
        .createHash('sha256')
        .update(fileBuffer)
        .digest('hex');

      if (computedSha256 !== attachment.sha256) {
        throw new InternalServerErrorException(
          'Integritas berkas lampiran rusak (Checksum SHA-256 tidak sesuai).',
        );
      }
    }

    res.setHeader('Content-Type', attachment.mimeType);
    res.setHeader(
      'Content-Disposition',
      `attachment; filename="${encodeURIComponent(attachment.originalName)}"`,
    );
    res.setHeader('Content-Length', attachment.size);

    const stream = fs.createReadStream(fullPhysicalPath);
    stream.pipe(res);
  }

  /**
   * Reconciles physical files in uploads against database Attachment records.
   * Detects:
   * 1. Missing physical files: DB records pointing to files that do not exist on disk.
   * 2. Orphan physical files: Files on disk not referenced by ANY DB record (active or historical)
   *    and whose modification age exceeds the safety grace period.
   * If removeOrphans is true (and dryRun is false), orphan physical files are removed safely.
   */
  async reconcileAttachmentStorage(
    options: {
      dryRun?: boolean;
      removeOrphans?: boolean;
      quarantineOrphans?: boolean;
      gracePeriodMinutes?: number;
      reason?: string;
    } = {},
    user?: JwtPayloadUser,
    ipAddress?: string,
  ) {
    // DUAL EXPLICIT AFFIRMATION RULE (Strict Fail-Closed):
    // Physical deletion or quarantine of ANY file is strictly forbidden unless BOTH conditions are explicitly met:
    // 1. dryRun === false (caller explicitly disabled simulation)
    // 2. removeOrphans === true (caller explicitly confirmed physical deletion/quarantine)
    // In ALL other combinations (e.g. dryRun: false with removeOrphans: false, or undefined/null),
    // isDeletionPermitted is FALSE and isDryRun is TRUE.
    const isDeletionPermitted =
      options.dryRun === false && options.removeOrphans === true;
    const isDryRun = !isDeletionPermitted;
    const useQuarantine = options.quarantineOrphans !== false;
    if (isDeletionPermitted && !useQuarantine) {
      throw new BadRequestException(
        'Permanent purge dinonaktifkan pada maintenance rutin.',
      );
    }

    if (isDeletionPermitted && (!user?.id || user.role !== 'ADMIN')) {
      throw new ForbiddenException(
        'Penghapusan fisik berkas memerlukan otentikasi administrator yang sah.',
      );
    }

    const gracePeriodMinutes = options.gracePeriodMinutes ?? 1440; // 24 hours default
    const gracePeriodMs = gracePeriodMinutes * 60 * 1000;
    const now = Date.now();
    const resolvedUploadDir = path.resolve(this.baseUploadDir);

    const releaseLock = isDeletionPermitted
      ? recovery.lock(resolvedUploadDir)
      : () => {};
    try {
      // 1. Fetch ALL attachment records from database (BOTH isCurrent: true and isCurrent: false)
      const allAttachments = await this.prisma.attachment.findMany({
        select: {
          id: true,
          transactionId: true,
          filePath: true,
          fileName: true,
          sha256: true,
          size: true,
          isCurrent: true,
          revision: true,
        },
      });

      // Defensively fetch other models referencing files in uploads (Fail-Closed on live cleanup)
      let correctionsWithEvidence: Array<{
        id: string;
        evidenceUrl: string | null;
      }> = [];
      try {
        correctionsWithEvidence = await (
          this.prisma as any
        ).transactionCorrection.findMany({
          where: { evidenceUrl: { not: null } },
          select: { id: true, evidenceUrl: true },
        });
      } catch (corrErr: any) {
        this.logger.error(
          `Failed to query transaction corrections for file protection: ${corrErr.message}`,
          corrErr.stack,
        );
        if (isDeletionPermitted) {
          throw new InternalServerErrorException(
            'Rekonsiliasi dibatalkan demi keamanan integritas: Gagal memverifikasi referensi koreksi transaksi (Fail-Closed).',
          );
        }
      }

      let issuesWithScreenshot: Array<{
        id: string;
        screenshotUrl: string | null;
      }> = [];
      try {
        issuesWithScreenshot = await (this.prisma as any).systemIssue.findMany({
          where: { screenshotUrl: { not: null } },
          select: { id: true, screenshotUrl: true },
        });
      } catch (issueErr: any) {
        this.logger.error(
          `Failed to query system issues for file protection: ${issueErr.message}`,
          issueErr.stack,
        );
        if (isDeletionPermitted) {
          throw new InternalServerErrorException(
            'Rekonsiliasi dibatalkan demi keamanan integritas: Gagal memverifikasi referensi kendala sistem (Fail-Closed).',
          );
        }
      }

      const protectedDbPathsSet = new Set<string>();
      const missingRecords: Array<{
        id: string;
        transactionId: string;
        filePath: string;
        isCurrent: boolean;
        revision: number;
      }> = [];

      const normalizeRel = (rawPath: string | null | undefined): string => {
        if (!rawPath) return '';
        return rawPath
          .replace(/^(uploads[/\\]|\/app\/uploads[/\\])/, '')
          .replace(/^[/\\]+/, '')
          .replace(/\\/g, '/');
      };

      // Index all Attachment records (active + historical)
      for (const att of allAttachments) {
        const cleanRelPath = normalizeRel(att.filePath || att.fileName);
        if (!cleanRelPath) {
          missingRecords.push({
            id: att.id,
            transactionId: att.transactionId,
            filePath: '',
            isCurrent: att.isCurrent,
            revision: att.revision,
          });
          continue;
        }

        protectedDbPathsSet.add(cleanRelPath.toLowerCase());

        const fullPhysicalPath = path.resolve(resolvedUploadDir, cleanRelPath);
        const relFromUpload = path.relative(
          resolvedUploadDir,
          fullPhysicalPath,
        );
        const isInsideUpload =
          !relFromUpload.startsWith('..') && !path.isAbsolute(relFromUpload);

        if (!isInsideUpload || !fs.existsSync(fullPhysicalPath)) {
          missingRecords.push({
            id: att.id,
            transactionId: att.transactionId,
            filePath: cleanRelPath,
            isCurrent: att.isCurrent,
            revision: att.revision,
          });
        }
      }

      // Index TransactionCorrection evidence
      for (const corr of correctionsWithEvidence) {
        const clean = normalizeRel(corr.evidenceUrl);
        if (clean) protectedDbPathsSet.add(clean.toLowerCase());
      }

      // Index SystemIssue screenshot
      for (const issue of issuesWithScreenshot) {
        const clean = normalizeRel(issue.screenshotUrl);
        if (clean) protectedDbPathsSet.add(clean.toLowerCase());
      }

      // 2. Scan physical files on disk recursively (excluding quarantine directories)
      const scannedPhysicalFiles: string[] = [];
      if (fs.existsSync(resolvedUploadDir)) {
        const traverse = (currentDir: string) => {
          const entries = fs.readdirSync(currentDir, { withFileTypes: true });
          for (const entry of entries) {
            const fullPath = path.join(currentDir, entry.name);
            if (entry.isDirectory()) {
              // Skip quarantine directories from orphan candidate scanning
              if (entry.name !== 'quarantine' && entry.name !== '.quarantine') {
                traverse(fullPath);
              }
            } else if (
              entry.isFile() &&
              entry.name !== '.attachment-maintenance.lock'
            ) {
              const relPath = path
                .relative(resolvedUploadDir, fullPath)
                .replace(/\\/g, '/');
              scannedPhysicalFiles.push(relPath);
            }
          }
        };
        traverse(resolvedUploadDir);
      }

      // 3. Find candidate orphan physical files (files on disk not in protected set AND older than grace period)
      const orphanFiles: string[] = [];
      const filesInGracePeriod: string[] = [];
      const candidateOrphans: Array<{
        relPath: string;
        fullPath: string;
        size: number;
      }> = [];

      for (const relPath of scannedPhysicalFiles) {
        if (!protectedDbPathsSet.has(relPath.toLowerCase())) {
          const fullPath = path.resolve(resolvedUploadDir, relPath);
          try {
            const stats = fs.statSync(fullPath);
            const ageMs = now - stats.mtimeMs;
            if (ageMs < gracePeriodMs) {
              // File is within safety grace period (recent upload/in-flight), DO NOT touch
              filesInGracePeriod.push(relPath);
              continue;
            }

            orphanFiles.push(relPath);
            candidateOrphans.push({
              relPath,
              fullPath,
              size: stats.size,
            });
          } catch (statErr: any) {
            this.logger.warn(
              `Could not stat file ${relPath}: ${statErr.message}`,
            );
          }
        }
      }

      const executionId = `reconcile-${now}-${Math.random().toString(36).substring(2, 7)}`;

      const manifest = isDeletionPermitted
        ? recovery.prepare(
            resolvedUploadDir,
            executionId,
            user!.id,
            options.reason || 'Manual Admin Maintenance',
            candidateOrphans.map((c) => c.relPath),
          )
        : null;

      // 4A. MANDATORY INTENT AUDIT LOGGING (Strict Fail-Closed BEFORE touching files)
      if (isDeletionPermitted) {
        try {
          await this.activityLogsService.logActionStrict({
            userId: user!.id,
            action: 'ATTACHMENT_RECONCILE_INTENT',
            module: 'ATTACHMENTS',
            referenceId: executionId,
            description: {
              executionId,
              inventoryHash: manifest.inventoryHash,
              mode: 'QUARANTINE',
              scannedFilesCount: scannedPhysicalFiles.length,
              protectedDbRecordsCount: allAttachments.length,
              inGracePeriodCount: filesInGracePeriod.length,
              plannedOrphansCount: candidateOrphans.length,
              plannedOrphanFiles: candidateOrphans
                .slice(0, 50)
                .map((c) => c.relPath),
              reason: options.reason || 'Manual Admin Maintenance',
            },
            status: 'SUCCESS',
            ipAddress,
          });
        } catch (intentErr: any) {
          this.logger.error(
            `[Fail-Closed Audit Trail] Gagal mencatat ATTACHMENT_RECONCILE_INTENT ke database: ${intentErr.message}`,
            intentErr.stack,
          );
          throw new InternalServerErrorException(
            'Operasi pembersihan dibatalkan demi integritas data (Fail-Closed): Gagal mencatat niat audit (ActivityLog Intent) ke database sebelum memodifikasi berkas.',
          );
        }
      }

      const cleanedOrphanFiles: string[] = [];
      const quarantinedFiles: string[] = [];
      const freedBytes = 0;
      let quarantinedBytes = 0;
      if (isDeletionPermitted) {
        try {
          await recovery.execute(
            resolvedUploadDir,
            manifest,
            false,
            async (outcome: any) => {
              await this.activityLogsService.logActionStrict({
                userId: user!.id,
                action: 'ATTACHMENT_RECONCILE_FILES_OUTCOME',
                module: 'ATTACHMENTS',
                referenceId: executionId,
                description: outcome,
                status: outcome.state === 'COMPLETED' ? 'SUCCESS' : 'WARNING',
                ipAddress,
              });
            },
            async (entry: any) =>
              this.isStoragePathUnreferenced(entry.relativePath),
          );
        } catch {
          throw new InternalServerErrorException({
            message:
              'Rekonsiliasi belum tuntas; periksa manifest dan audit sebelum melanjutkan.',
            executionId,
            state: 'PARTIAL',
            auditPending: manifest.auditPending ?? true,
          });
        }
        for (const entry of manifest.files) {
          if (entry.state === 'QUARANTINED') {
            quarantinedFiles.push(entry.relativePath);
            cleanedOrphanFiles.push(entry.relativePath);
            quarantinedBytes += entry.size;
          }
        }
      }

      // 4C. STRUCTURED OUTCOME ACTIVITY LOGGING
      if (user?.id) {
        try {
          if (isDeletionPermitted) {
            await this.activityLogsService.logActionStrict({
              userId: user.id,
              action: 'ATTACHMENT_RECONCILE_PURGE',
              module: 'ATTACHMENTS',
              referenceId: executionId,
              description: {
                executionId,
                mode: useQuarantine ? 'QUARANTINE' : 'PERMANENT_PURGE',
                quarantineDirectory: useQuarantine
                  ? `quarantine/${executionId}`
                  : null,
                scannedFilesCount: scannedPhysicalFiles.length,
                protectedDbRecordsCount: allAttachments.length,
                inGracePeriodCount: filesInGracePeriod.length,
                orphansDetectedCount: orphanFiles.length,
                cleanedOrphansCount: cleanedOrphanFiles.length,
                quarantinedFilesCount: quarantinedFiles.length,
                freedBytes,
                quarantinedBytes,
                permanentlyDeletedBytes: 0,
                diskSpaceRecovered: null,
                state: manifest.state,
                reason: options.reason || 'Manual Admin Maintenance',
              },
              status: manifest.state === 'COMPLETED' ? 'SUCCESS' : 'WARNING',
              ipAddress,
            });
          } else {
            await this.activityLogsService.logAction({
              userId: user.id,
              action: 'ATTACHMENT_RECONCILE_AUDIT',
              module: 'ATTACHMENTS',
              referenceId: executionId,
              description: `Storage reconciliation simulation executed (DRY_RUN). Scanned: ${scannedPhysicalFiles.length}, Protected records: ${allAttachments.length}, In Grace Period: ${filesInGracePeriod.length}, Orphans: ${orphanFiles.length}, Missing: ${missingRecords.length}. Reason: ${options.reason || 'Manual Admin Maintenance'}`,
              status: 'SUCCESS',
              ipAddress,
            });
          }
        } catch (logErr: any) {
          this.logger.error(
            `Failed to record activity log outcome for reconciliation: ${logErr.message}`,
            logErr.stack,
          );
          if (isDeletionPermitted) {
            manifest.state = 'PARTIAL';
            manifest.auditPending = true;
            recovery.checkpoint(resolvedUploadDir, manifest);
            throw new InternalServerErrorException(
              'Gagal mencatat jejak audit hasil (ActivityLog Outcome) untuk operasi pembersihan berkas.',
            );
          }
        }
      }

      this.logger.log(
        `[Storage Reconciliation] Scanned ${scannedPhysicalFiles.length} files, ${allAttachments.length} DB records. In Grace Period: ${filesInGracePeriod.length}, Orphans: ${orphanFiles.length}, Missing: ${missingRecords.length}, Cleaned: ${cleanedOrphanFiles.length} (Quarantined: ${quarantinedFiles.length}, Freed: ${freedBytes}B, DryRun: ${isDryRun})`,
      );

      return {
        success: !manifest || manifest.state === 'COMPLETED',
        state: manifest?.state || 'DRY_RUN',
        quarantinedBytes,
        permanentlyDeletedBytes: 0,
        diskSpaceRecovered: null,
        timestamp: new Date().toISOString(),
        executionId,
        dryRun: isDryRun,
        quarantine: useQuarantine,
        gracePeriodMinutes,
        scannedFilesCount: scannedPhysicalFiles.length,
        allAttachmentsCount: allAttachments.length,
        filesInGracePeriodCount: filesInGracePeriod.length,
        filesInGracePeriod,
        orphanFilesCount: orphanFiles.length,
        orphanFiles,
        cleanedOrphanFilesCount: cleanedOrphanFiles.length,
        cleanedOrphanFiles,
        quarantinedFilesCount: quarantinedFiles.length,
        quarantinedFiles,
        freedBytes,
        missingRecordsCount: missingRecords.length,
        missingRecords,
      };
    } finally {
      releaseLock();
    }
  }

  /**
   * Resumes a previously interrupted quarantine execution or its pending audit.
   * The original intent actor and manifest inventory remain authoritative.
   */
  async resumeQuarantinedFiles(
    executionId: string,
    user: JwtPayloadUser,
    ipAddress?: string,
  ) {
    if (!user?.id || user.role !== 'ADMIN') {
      throw new ForbiddenException(
        'Melanjutkan rekonsiliasi berkas memerlukan administrator.',
      );
    }

    const releaseLock = recovery.lock(this.baseUploadDir);
    try {
      let manifest: any;
      try {
        manifest = recovery.readManifest(this.baseUploadDir, executionId);
        manifest = recovery.validateResumeManifest(
          this.baseUploadDir,
          manifest,
          {
            executionId,
          },
        );
      } catch (error: any) {
        throw new BadRequestException(
          `Manifest rekonsiliasi tidak dapat dilanjutkan: ${error.message}`,
        );
      }

      const intent = await this.prisma.activityLog.findFirst({
        where: {
          action: 'ATTACHMENT_RECONCILE_INTENT',
          module: 'ATTACHMENTS',
          status: 'SUCCESS',
          referenceId: executionId,
        },
        orderBy: { createdAt: 'asc' },
      });
      if (!intent) {
        throw new BadRequestException(
          'Niat audit rekonsiliasi asal tidak ditemukan; resume ditolak.',
        );
      }

      let description: any = {};
      try {
        description = JSON.parse(intent.description || '{}');
      } catch {
        throw new BadRequestException('Niat audit rekonsiliasi tidak valid.');
      }
      if (
        description.executionId !== executionId ||
        description.inventoryHash !== manifest.inventoryHash ||
        description.mode !== 'QUARANTINE'
      ) {
        throw new BadRequestException(
          'Manifest tidak terikat pada niat audit rekonsiliasi asal.',
        );
      }
      if (description.userId && description.userId !== manifest.actor) {
        throw new BadRequestException('Pemilik niat audit tidak cocok.');
      }

      await this.activityLogsService.logActionStrict({
        userId: user.id,
        action: 'ATTACHMENT_RECONCILE_RESUME_INTENT',
        module: 'ATTACHMENTS',
        referenceId: executionId,
        description: {
          executionId,
          inventoryHash: manifest.inventoryHash,
          originalActor: manifest.actor,
          resumeActor: user.id,
          stateBefore: manifest.state,
        },
        status: 'SUCCESS',
        ipAddress,
      });

      try {
        await recovery.execute(
          this.baseUploadDir,
          manifest,
          false,
          async (outcome: any) => {
            await this.activityLogsService.logActionStrict({
              userId: user.id,
              action: 'ATTACHMENT_RECONCILE_RESUME_OUTCOME',
              module: 'ATTACHMENTS',
              referenceId: executionId,
              description: outcome,
              status: outcome.state === 'COMPLETED' ? 'SUCCESS' : 'WARNING',
              ipAddress,
            });
          },
          async (entry: any) =>
            this.isStoragePathUnreferenced(entry.relativePath),
        );
      } catch {
        throw new InternalServerErrorException({
          message:
            'Resume rekonsiliasi belum tuntas; periksa manifest dan audit sebelum mencoba kembali.',
          executionId,
          state: 'PARTIAL',
          auditPending: manifest.auditPending ?? true,
        });
      }

      return {
        success:
          manifest.state === 'COMPLETED' && manifest.auditPending !== true,
        executionId,
        state: manifest.state,
        auditPending: manifest.auditPending === true,
        resumedFilesCount: manifest.files.filter(
          (entry: any) => entry.state === 'QUARANTINED',
        ).length,
        conflictedFiles: manifest.files
          .filter((entry: any) => entry.state === 'CONFLICT')
          .map((entry: any) => entry.relativePath),
      };
    } finally {
      releaseLock();
    }
  }

  /**
   * Restores files from quarantine back to active storage directory.
   */
  async restoreQuarantinedFiles(
    executionId: string,
    user: JwtPayloadUser,
    ipAddress?: string,
  ) {
    if (!user?.id || user.role !== 'ADMIN') {
      throw new ForbiddenException(
        'Pemulihan berkas memerlukan administrator.',
      );
    }
    const releaseLock = recovery.lock(this.baseUploadDir);
    try {
      let manifest: any;
      try {
        manifest = recovery.readManifest(this.baseUploadDir, executionId);
      } catch {
        throw new BadRequestException(
          'Manifest karantina tidak sah atau legacy; pemulihan otomatis ditolak.',
        );
      }
      const intent = await this.prisma.activityLog.findFirst({
        where: {
          action: 'ATTACHMENT_RECONCILE_INTENT',
          module: 'ATTACHMENTS',
          status: 'SUCCESS',
          referenceId: executionId,
        },
        orderBy: { createdAt: 'asc' },
      });
      let description: any;
      try {
        description = JSON.parse(intent?.description || '{}');
      } catch {
        description = {};
      }
      if (description.inventoryHash !== manifest.inventoryHash) {
        throw new BadRequestException(
          'Manifest tidak terikat pada audit rekonsiliasi yang sah.',
        );
      }
      await this.activityLogsService.logActionStrict({
        userId: user.id,
        action: 'ATTACHMENT_RESTORE_INTENT',
        module: 'ATTACHMENTS',
        referenceId: executionId,
        description: { executionId, inventoryHash: manifest.inventoryHash },
        status: 'SUCCESS',
        ipAddress,
      });
      try {
        await recovery.execute(
          this.baseUploadDir,
          manifest,
          true,
          async (outcome: any) => {
            await this.activityLogsService.logActionStrict({
              userId: user.id,
              action: 'ATTACHMENT_RECONCILE_RESTORE',
              module: 'ATTACHMENTS',
              referenceId: executionId,
              description: outcome,
              status: outcome.state === 'COMPLETED' ? 'SUCCESS' : 'WARNING',
              ipAddress,
            });
          },
        );
      } catch {
        throw new InternalServerErrorException({
          message:
            'Pemulihan belum tuntas; periksa manifest dan audit sebelum melanjutkan.',
          executionId,
          state: 'PARTIAL',
          auditPending: manifest.auditPending ?? true,
        });
      }
      const restoredFiles = manifest.files
        .filter((entry: any) => entry.state === 'RESTORED')
        .map((entry: any) => entry.relativePath);
      return {
        success: manifest.state === 'COMPLETED',
        executionId,
        state: manifest.state,
        restoredFilesCount: restoredFiles.length,
        restoredFiles,
      };
    } finally {
      releaseLock();
    }
  }
}
