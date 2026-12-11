import * as fs from 'fs';
import * as path from 'path';

describe('Deploy Script & Production Invariants Gate (P0-05, P1-05, P2-04)', () => {
  const projectRoot = path.resolve(__dirname, '..', '..');
  const deployScriptPath = path.join(
    projectRoot,
    'scripts',
    'deploy-with-rollback.ps1',
  );
  const watchdogScriptPath = path.join(
    projectRoot,
    'scripts',
    'gms-autostart-watchdog.ps1',
  );
  const composeProdPath = path.join(projectRoot, 'docker-compose.prod.yml');

  let deployScriptContent: string;
  let watchdogScriptContent: string;
  let composeProdContent: string;

  beforeAll(() => {
    expect(fs.existsSync(deployScriptPath)).toBe(true);
    expect(fs.existsSync(watchdogScriptPath)).toBe(true);
    expect(fs.existsSync(composeProdPath)).toBe(true);

    deployScriptContent = fs.readFileSync(deployScriptPath, 'utf8');
    watchdogScriptContent = fs.readFileSync(watchdogScriptPath, 'utf8');
    composeProdContent = fs.readFileSync(composeProdPath, 'utf8');
  });

  describe('1. Canonical GHCR Image References', () => {
    it('should define canonical GHCR repository parameters with full namespace', () => {
      expect(deployScriptContent).toContain(
        '[string]$BackendRepository = "ghcr.io/rahmatauliya10/gms-backend"',
      );
      expect(deployScriptContent).toContain(
        '[string]$FrontendRepository = "ghcr.io/rahmatauliya10/gms-frontend"',
      );
      expect(deployScriptContent).toContain(
        '[string]$MigratorRepository = "ghcr.io/rahmatauliya10/gms-backend-migrator"',
      );
    });

    it('should construct immutable image references using canonical GHCR repos', () => {
      expect(deployScriptContent).toContain(
        '$env:BACKEND_IMAGE = if ($BackendDigest) { "${BackendRepository}@$BackendDigest" }',
      );
      expect(deployScriptContent).toContain(
        '$env:FRONTEND_IMAGE = if ($FrontendDigest) { "${FrontendRepository}@$FrontendDigest" }',
      );
      expect(deployScriptContent).toContain(
        '$env:MIGRATOR_IMAGE = if ($MigratorDigest) { "${MigratorRepository}@$MigratorDigest" }',
      );
    });

    it('should construct rollback image references using canonical GHCR repos', () => {
      expect(deployScriptContent).toContain(
        '$env:BACKEND_IMAGE = if ($PrevBackendDig) { "${BackendRepo}@$PrevBackendDig" }',
      );
      expect(deployScriptContent).toContain(
        '$env:FRONTEND_IMAGE = if ($PrevFrontendDig) { "${FrontendRepo}@$PrevFrontendDig" }',
      );
      expect(deployScriptContent).toContain(
        '$env:MIGRATOR_IMAGE = if ($PrevMigratorDig) { "${MigratorRepo}@$PrevMigratorDig" }',
      );
    });

    it('should NEVER produce bare local repository references for digest pinned images', () => {
      expect(deployScriptContent).not.toMatch(/"gms-backend@/);
      expect(deployScriptContent).not.toMatch(/"gms-frontend@/);
      expect(deployScriptContent).not.toMatch(/"gms-backend-migrator@/);
    });
  });

  describe('2. Mandatory 3-Tier Image Digests in Strict Production', () => {
    it('should enforce BackendDigest, FrontendDigest, and MigratorDigest during forward deploy', () => {
      expect(deployScriptContent).toMatch(
        /if \(-not \$BackendDigest -or -not \$FrontendDigest -or -not \$MigratorDigest\)/,
      );
      expect(deployScriptContent).toContain(
        'Production deployment strictly requires SHA-256 image digests for BackendDigest, FrontendDigest, and MigratorDigest',
      );
    });

    it('should enforce PreviousBackendDigest, PreviousFrontendDigest, and PreviousMigratorDigest during rollback', () => {
      expect(deployScriptContent).toMatch(
        /if \(-not \$PrevBackendDig -or -not \$PrevFrontendDig -or -not \$PrevMigratorDig\)/,
      );
      expect(deployScriptContent).toContain(
        'Production rollback requires explicit SHA-256 digests for ALL previous images',
      );
    });
  });

  describe('3. Production Compose Migrator Backup Isolation & Persistence', () => {
    it('should configure BACKUP_DATABASE_URL with gms_backup role in migrator service', () => {
      expect(composeProdContent).toContain(
        'BACKUP_DATABASE_URL=postgresql://${GMS_BACKUP_USER:-gms_backup}',
      );
    });

    it('should configure backup directories and secrets in migrator service', () => {
      expect(composeProdContent).toContain(
        'BACKUP_SIGNATURE_SECRET=${BACKUP_SIGNATURE_SECRET:?',
      );
      expect(composeProdContent).toContain(
        'LOCAL_BACKUP_DIR=/app/backups/local',
      );
      expect(composeProdContent).toContain(
        'OFFSITE_BACKUP_DIR=/app/backups/nas',
      );
      expect(composeProdContent).toContain('UPLOAD_DIR=/app/uploads');
    });

    it('should mount host backup and upload volumes to migrator service', () => {
      expect(composeProdContent).toContain(
        './backups/local:/app/backups/local',
      );
      expect(composeProdContent).toContain('./uploads:/app/uploads:ro');
      expect(composeProdContent).toContain(
        '${NAS_MOUNT_PATH:?NAS_MOUNT_PATH must be set to a remote offsite/NAS mount directory}:/app/backups/nas',
      );
    });

    it('should NOT provide JWT secrets to the migrator service', () => {
      const migratorSection = composeProdContent
        .split('migrator:')[1]
        .split('postgres:')[0];
      expect(migratorSection).not.toContain('JWT_ACCESS_SECRET');
      expect(migratorSection).not.toContain('JWT_REFRESH_SECRET');
    });
  });

  describe('4. Project Name Scoping in Watchdog and Deploy Script', () => {
    it('should default ProjectName to aplikasigatemanagementsystem in deploy script', () => {
      expect(deployScriptContent).toContain(
        '[string]$ProjectName = "aplikasigatemanagementsystem"',
      );
    });

    it('should default ProjectName to aplikasigatemanagementsystem in watchdog script', () => {
      expect(watchdogScriptContent).toContain(
        '[string]$ProjectName = "aplikasigatemanagementsystem"',
      );
    });

    it('should pass ProjectName to watchdog from deploy script', () => {
      expect(deployScriptContent).toContain('-ProjectName $ProjectName');
    });

    it('should scope all docker compose invocations with -p in watchdog script', () => {
      const composeLines = watchdogScriptContent
        .split('\n')
        .filter((l) => l.includes('& docker compose'));

      for (const line of composeLines) {
        expect(line).toContain('-p $ProjectName');
      }
    });
  });

  describe('5. P0 Container Image & Release Provenance Gates', () => {
    it('should define OCI and GMS provenance labels across backend runtime, migrator, and frontend Dockerfiles', () => {
      const backendDockerfile = fs.readFileSync(
        path.join(projectRoot, 'backend', 'Dockerfile'),
        'utf8',
      );
      const frontendDockerfile = fs.readFileSync(
        path.join(projectRoot, 'frontend', 'Dockerfile'),
        'utf8',
      );

      for (const content of [backendDockerfile, frontendDockerfile]) {
        expect(content).toContain('org.opencontainers.image.revision=');
        expect(content).toContain('org.opencontainers.image.source=');
        expect(content).toContain('com.gms.git-sha=');
      }

      // Backend Dockerfile must label both migrator and runtime stages
      expect(
        (
          backendDockerfile.match(/org\.opencontainers\.image\.revision=/g) ||
          []
        ).length,
      ).toBeGreaterThanOrEqual(2);
      expect(
        (backendDockerfile.match(/com\.gms\.git-sha=/g) || []).length,
      ).toBeGreaterThanOrEqual(2);
    });

    it('should enforce pre-publish & post-publish provenance before stable pointer promotion in release workflow', () => {
      const releaseWorkflow = fs.readFileSync(
        path.join(projectRoot, '.github', 'workflows', 'release.yml'),
        'utf8',
      );

      expect(releaseWorkflow).toContain('org.opencontainers.image.revision=');
      expect(releaseWorkflow).toContain('org.opencontainers.image.source=');
      expect(releaseWorkflow).toContain('com.gms.git-sha=');
      expect(releaseWorkflow).toContain('verify-image-provenance.js');
      expect(releaseWorkflow).toContain('--mode=pre-publish');
      expect(releaseWorkflow).toContain('--mode=post-publish');

      // Ensure stable pointer promotion happens AFTER attestation & provenance emission
      const attestIdx = releaseWorkflow.indexOf(
        'actions/attest-build-provenance',
      );
      const manifestIdx = releaseWorkflow.indexOf(
        'Emit Fresh Production Release Manifest',
      );
      const promoteIdx = releaseWorkflow.indexOf(
        'Promote Stable Pointers Post-Verification & Post-Attestation',
      );
      expect(attestIdx).toBeGreaterThan(-1);
      expect(manifestIdx).toBeGreaterThan(attestIdx);
      expect(promoteIdx).toBeGreaterThan(manifestIdx);

      // Ensure production-release-proof artifact does not sweep stale deploy/releases/ directory from git checkout
      const uploadSection = releaseWorkflow.split(
        'name: production-release-proof',
      )[1];
      expect(uploadSection).not.toContain('deploy/releases/');

      // P0-01: Must use native shell: pwsh with PowerShell splatting, NEVER pwsh -Command "..." inside Bash
      expect(releaseWorkflow).toContain('shell: pwsh');
      expect(releaseWorkflow).toContain('$provenanceParams = @{');
      expect(releaseWorkflow).toContain(
        'Assert-ReleaseProvenance @provenanceParams',
      );
      expect(releaseWorkflow).not.toMatch(/pwsh[^\n]*-Command\s+"/);

      // P1-01: Release concurrency control, monotonic promotion guard, registry-direct verify & partial rollback
      expect(releaseWorkflow).toContain('concurrency:');
      expect(releaseWorkflow).toContain('cancel-in-progress: false');
      expect(releaseWorkflow).toContain('--mode=snapshot-promotion-state');
      expect(releaseWorkflow).toContain('--mode=verify-registry-tags');
      expect(releaseWorkflow).toContain('rollback_partial_promotion');
      expect(releaseWorkflow).toContain('IMMUTABLE_DIGEST_ONLY');
    });

    it('should include verify-image-provenance.js in release checksum inventory and enforce fail-closed RepoDigests', () => {
      const checksumScript = fs.readFileSync(
        path.join(projectRoot, 'scripts', 'generate-release-checksums.ps1'),
        'utf8',
      );
      const verifyScript = fs.readFileSync(
        path.join(projectRoot, 'scripts', 'verify-image-provenance.js'),
        'utf8',
      );

      expect(checksumScript).toContain('scripts\\verify-image-provenance.js');
      expect(verifyScript).not.toContain('repoDigests.length > 0 &&');
      expect(verifyScript).toContain('missing or empty RepoDigests');
    });
  });
});
