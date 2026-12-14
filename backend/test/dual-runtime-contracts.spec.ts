import * as fs from 'fs';
import * as path from 'path';

describe('Dual-Runtime Adapter & FMS-SKD Smart App Control Contracts', () => {
  const repoRoot = path.resolve(__dirname, '..', '..');
  const scriptsDir = path.join(repoRoot, 'scripts');
  const runtimeDir = path.join(scriptsDir, 'runtime');
  const runtimeConfigDir = path.join(repoRoot, 'deploy', 'runtime');

  it('should provide all required dual-runtime modules, schemas, entry points, and runbooks', () => {
    const requiredFiles = [
      path.join(scriptsDir, 'Update-GMS.ps1'),
      path.join(scriptsDir, 'verify-release-integrity.ps1'),
      path.join(runtimeDir, 'Gms.Runtime.Common.psm1'),
      path.join(runtimeDir, 'Gms.Runtime.Compose.psm1'),
      path.join(runtimeDir, 'Gms.Runtime.DockerCli.psm1'),
      path.join(runtimeConfigDir, 'gms-production.runtime.schema.json'),
      path.join(runtimeConfigDir, 'gms-production.runtime.json'),
      path.join(runtimeConfigDir, 'gms-localbackup.runtime.json'),
      path.join(repoRoot, 'docs', 'DEPLOYMENT_DUAL_RUNTIME_RUNBOOK.md'),
    ];
    for (const f of requiredFiles) {
      expect(fs.existsSync(f)).toBe(true);
    }
  });

  it('should enforce explicit runtime mode selection without silent Compose-to-DockerCli fallback', () => {
    const commonContent = fs.readFileSync(
      path.join(runtimeDir, 'Gms.Runtime.Common.psm1'),
      'utf8',
    );
    const entryContent = fs.readFileSync(
      path.join(scriptsDir, 'Update-GMS.ps1'),
      'utf8',
    );
    expect(commonContent).toContain('implicit fallback is prohibited');
    expect(commonContent).toContain('silent fallback is disabled');
    expect(entryContent).toContain('Select-GmsRuntimeAdapter');
  });

  it('should keep non-destructive protection and clean GMS metadata in DockerCli adapter', () => {
    const commonContent = fs.readFileSync(
      path.join(runtimeDir, 'Gms.Runtime.Common.psm1'),
      'utf8',
    );
    const cliContent = fs.readFileSync(
      path.join(runtimeDir, 'Gms.Runtime.DockerCli.psm1'),
      'utf8',
    );
    expect(commonContent).toContain('com.gms.managed');
    expect(cliContent).toContain('Get-GmsContainerOwnershipLabels');
    expect(cliContent).not.toMatch(/com\.docker\.compose\.config-hash\s*=/);
    expect(cliContent).not.toMatch(/docker\s+system\s+prune/i);
    expect(cliContent).not.toMatch(/docker\s+volume\s+rm/i);
    expect(cliContent).toContain('CRITICAL POSTGRES PROTECTION');
  });

  it('should block watchdog writer startup when deployment/recovery lock or maintenance freeze exists', () => {
    const wdContent = fs.readFileSync(
      path.join(scriptsDir, 'gms-autostart-watchdog.ps1'),
      'utf8',
    );
    expect(wdContent).toContain('Test-GmsActiveOperationFreeze');
    expect(wdContent).toContain('WATCHDOG WRITER STARTUP BLOCKED');
    expect(wdContent).toContain('exit 3');
  });

  it('should validate shared lock integration in standalone restore script', () => {
    const restoreContent = fs.readFileSync(
      path.join(scriptsDir, 'gms-production-restore.ps1'),
      'utf8',
    );
    expect(restoreContent).toContain('Enter-GmsDeploymentLock');
    expect(restoreContent).toContain('Exit-GmsDeploymentLock');
    expect(restoreContent).toContain('UploadsVolumeName');
    expect(restoreContent).toContain('ManagedByOrchestrator');
  });

  it('should enforce cryptographic gh attestation verify fail-closed with zero REST or unverified JSON fallback', () => {
    const verifierContent = fs.readFileSync(
      path.join(scriptsDir, 'verify-release-integrity.ps1'),
      'utf8',
    );
    expect(verifierContent).toContain('attestation');
    expect(verifierContent).toContain('--signer-workflow');
    expect(verifierContent).toContain('--source-digest');
    expect(verifierContent).toContain('--deny-self-hosted-runners');
    expect(verifierContent).toContain('Get-AuthenticodeSignature');
    expect(verifierContent).toContain('sourceRepositoryDigest');
    expect(verifierContent).toContain('buildSignerURI');
    expect(verifierContent).toContain('AllowApprovedCustomTrustedRoot');
    expect(verifierContent).toContain('ExpectedCustomTrustedRootSha256');
    expect(verifierContent).toContain(
      'Auto-trusting bundle-colocated trust roots is strictly prohibited',
    );
    expect(verifierContent).not.toMatch(/Invoke-RestMethod/i);
    expect(verifierContent).not.toMatch(
      /api\.github\.com\/repos\/.*\/attestations/i,
    );
  });
});
