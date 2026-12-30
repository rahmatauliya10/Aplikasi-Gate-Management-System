import { Injectable } from '@nestjs/common';
import type { SystemHealthSourceProvider } from './system-health.types';

/**
 * Default safe read-only source provider for PR-2.
 *
 * Intentionally does NOT connect to any production collector, Docker socket,
 * filesystem backup directory, or `DatabaseBackupService` in PR-2.
 * Returns empty/unavailable evidence so unconfigured monitoring honestly reports `UNKNOWN`.
 */
@Injectable()
export class DefaultSystemHealthSourceProvider implements SystemHealthSourceProvider {
  async readSnapshot(): Promise<unknown> {
    return {
      sources: [],
      servicesStatus: 'UNKNOWN',
      coreServicesRunning: null,
      coreServicesTotal: 4,
      oneShotJobs: [],
      traffic: null,
      uploadReadinessEvidence: null,
      maintenanceActive: false,
      backup: {
        backups: null,
        evidenceComplete: false,
        independentCopyProof: null,
        restoreDrill: null,
      },
      release: null,
    };
  }
}
