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
});
