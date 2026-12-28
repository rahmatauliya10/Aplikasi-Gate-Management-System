import * as fs from 'fs';
import * as path from 'path';

describe('Production Deployment & Script Contracts Gate (P0-04)', () => {
  const backendPackageJsonPath = path.resolve(__dirname, '../package.json');
  const deployScriptPath = path.resolve(
    __dirname,
    '../../scripts/deploy-with-rollback.ps1',
  );

  it('should ensure backend/package.json exists and defines required deployment scripts', () => {
    expect(fs.existsSync(backendPackageJsonPath)).toBe(true);
    const pkg = JSON.parse(fs.readFileSync(backendPackageJsonPath, 'utf8'));

    expect(pkg.scripts).toBeDefined();
    expect(pkg.scripts['test:drift']).toBeDefined();
    expect(pkg.scripts['test:drift']).toContain('check-migration-drift.js');
    expect(pkg.scripts['db:drift:check']).toBeDefined();
    expect(pkg.scripts['db:drift:check']).toContain('check-migration-drift.js');
    expect(pkg.scripts['db:verify:checksums']).toBeDefined();
    expect(pkg.scripts['db:backup:pre-deploy']).toBeDefined();
    expect(pkg.scripts['prisma:preflight']).toBeDefined();
  });

  it('should verify deploy-with-rollback.ps1 invokes hardened local Node/Prisma CLI without npm/npx inside migrator', () => {
    if (fs.existsSync(deployScriptPath)) {
      const deployScriptContent = fs.readFileSync(deployScriptPath, 'utf8');
      expect(deployScriptContent).not.toMatch(
        /Invoke-GmsRuntimeMigrator[^\r\n]*(npx|npm)/i,
      );
      expect(deployScriptContent).toContain(
        'node /app/node_modules/prisma/build/index.js migrate deploy',
      );
      expect(deployScriptContent).toContain(
        'node scripts/check-migration-drift.js',
      );
      expect(deployScriptContent).toContain(
        'node /app/node_modules/ts-node/dist/bin.js prisma/production-migration-preflight.ts',
      );
    }
  });

  it('should ensure bat scripts invoke hardened migrator local CLI without npm/npx', () => {
    const rebuildBatPath = path.resolve(__dirname, '../../rebuild-run-gms.bat');
    const provisionBatPath = path.resolve(__dirname, '../../provision-gms.bat');

    if (fs.existsSync(rebuildBatPath)) {
      const rebuildContent = fs.readFileSync(rebuildBatPath, 'utf8');
      expect(rebuildContent).not.toMatch(
        /run\s+--rm\s+(backend|migrator)\s+(npx|npm)/i,
      );
      expect(rebuildContent).toMatch(
        /run\s+--rm\s+migrator\s+node\s+\/app\/node_modules\/prisma\/build\/index\.js\s+migrate/i,
      );
    }

    if (fs.existsSync(provisionBatPath)) {
      const provisionContent = fs.readFileSync(provisionBatPath, 'utf8');
      expect(provisionContent).not.toMatch(
        /run\s+--rm\s+(backend|migrator)\s+(npx|npm)/i,
      );
      expect(provisionContent).toMatch(
        /run\s+--rm\s+migrator\s+node\s+\/app\/node_modules\/ts-node\/dist\/bin\.js\s+prisma\/check-provisioned\.ts/i,
      );
      expect(provisionContent).toMatch(
        /run\s+--rm\s+migrator\s+node\s+dist\/prisma\/seed\.js/i,
      );
    }
  });

  it('should pin postgresql15-client with build-time version checks on node:22-alpine3.22', () => {
    const dockerfilePath = path.resolve(__dirname, '../Dockerfile');
    const content = fs.readFileSync(dockerfilePath, 'utf8');
    expect(content).toContain('FROM node:22-alpine3.22 AS migrator');
    expect(content).toContain('FROM node:22-alpine3.22 AS runtime');
    expect(content).not.toMatch(/apk add[^\r\n\\]*\bpostgresql-client\b/);
    expect(content).toMatch(/postgresql15-client/);
    expect(content).toContain("pg_dump --version | grep -q ' 15\\.'");
    expect(content).toContain("pg_restore --version | grep -q ' 15\\.'");
    expect(content).toContain("psql --version | grep -q ' 15\\.'");
  });

  it('should harden cross-version restore helper in gms-production-restore.ps1 to trusted manifest offline digests', () => {
    const restoreScriptPath = path.resolve(
      __dirname,
      '../../scripts/gms-production-restore.ps1',
    );
    const content = fs.readFileSync(restoreScriptPath, 'utf8');
    expect(content).toContain('$PgCompatHelperImageDigest');
    expect(content).toContain('$PgCompatHelperManifestPath');
    expect(content).toContain('Resolve-GmsTrustedPgCompatHelperImages');
    expect(content).not.toContain("'postgres:18-alpine'");
    expect(content).not.toContain("'postgres:17-alpine'");
    expect(content).not.toContain(
      "'aplikasigatemanagementsystem-migrator:latest'",
    );
    expect(content).toMatch(
      /'--pull=never',\s*'--network',\s*'none',\s*'--cap-drop',\s*'ALL',\s*'--security-opt',\s*'no-new-privileges:true'/,
    );
    expect(content).toContain('awk -f /tmp/gms_filter.awk');
    expect(content).not.toMatch(/awk\s+'\$awkScript'/);
    expect(content).toContain('AreAccessRulesProtected');
  });
});
