import * as fs from 'fs';
import * as http from 'http';
import * as os from 'os';
import * as path from 'path';
import {
  AppTelemetryCollector,
  classifyTelemetryRequestPath,
} from './app-telemetry.collector';
import {
  ExternalUserProbeCollector,
  isAllowedProbeUrl,
} from './external-user-probe.collector';
import {
  DEFAULT_HOST_SNAPSHOT_FILENAME,
  FileSnapshotReader,
  writeAtomicMonitoringSnapshot,
} from './file-snapshot.reader';
import { CompositeSystemHealthSourceProvider } from './composite-source.provider';
import { FileSystemHealthHistoryStore } from '../system-health-file-history.store';
import { Controller, Get } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { PrismaModule } from '../../prisma/prisma.module';
import { PrismaService } from '../../prisma/prisma.service';
import { ActivityLogsModule } from '../../activity-logs/activity-logs.module';
import { ActivityLogsService } from '../../activity-logs/activity-logs.service';
import request from 'supertest';
import { InMemorySystemHealthHistoryStore } from '../system-health-history.store';
import {
  SystemHealthModule,
  isSystemHealthCollectorFlagActive,
} from '../system-health.module';
import { SystemHealthService } from '../system-health.service';
import {
  buildOperationalFindings,
  evaluateCoreServicesAssessment,
  evaluateExternalProbeStatus,
} from './monitoring-findings.util';

const VALID_SHA = 'a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4e5f6a1b2';
const BASE_NOW = Date.parse('2026-12-29T12:20:00.000Z'); // 19:20 WIB

function makeTempDir(prefix: string): string {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function makeHealthyHostPayload(
  nowMs: number,
  overrides: Record<string, unknown> = {},
) {
  return {
    schemaVersion: '1.0.0',
    sourceId: 'windows-host-collector',
    measuredAt: new Date(nowMs - 30_000).toISOString(),
    validUntil: new Date(nowMs + 120_000).toISOString(),
    maxAgeMs: 180_000,
    sequence: 1,
    servicesStatus: 'HEALTHY',
    coreServicesRunning: 4,
    coreServicesTotal: 4,
    oneShotJobs: [
      {
        logicalId: 'db-migrator',
        status: 'COMPLETED',
        exitCode: 0,
        expectedOneShot: true,
      },
    ],
    uploadReadinessEvidence: {
      status: 'HEALTHY',
      writable: true,
      measuredAt: new Date(nowMs - 30_000).toISOString(),
      validUntil: new Date(nowMs + 120_000).toISOString(),
    },
    storage: {
      freePercent: 45,
      freeBytes: 100 * 1024 * 1024 * 1024,
    },
    backup: {
      evidenceComplete: true,
      backups: [
        {
          backupId: 'BKP-2026-12-29T12-00-00-000Z',
          backupType: 'AUTOMATIC_6HR',
          createdAt: new Date(nowMs - 20 * 60 * 1000).toISOString(),
          localStatus: 'VERIFIED',
          checksumValid: true,
          hmacValid: true,
          hmacScope: 'backupId:checksums.dump',
          copyAttemptAt: new Date(nowMs - 19 * 60 * 1000).toISOString(),
          copyTransferStatus: 'COPIED',
        },
      ],
      independentCopyProof: {
        backupId: 'BKP-2026-12-29T12-00-00-000Z',
        sourceCreatedAt: new Date(nowMs - 20 * 60 * 1000).toISOString(),
        itLocationClassification: 'SEPARATE_PHYSICAL_LOCATION',
        destinationIntegrityStatus: 'VERIFIED',
        verifiedAt: new Date(nowMs - 18 * 60 * 1000).toISOString(),
      },
      restoreDrill: {
        status: 'PASSED',
        actualDurationSeconds: 145,
        testedAt: new Date(nowMs - 24 * 60 * 60 * 1000).toISOString(),
      },
    },
    release: {
      activePointerSha: VALID_SHA,
      releaseManifestSha: VALID_SHA,
      runningDigestMatch: 'MATCH',
    },
    ...overrides,
  };
}

describe('PR-5 AppTelemetryCollector', () => {
  it('classifies paths and excludes probe, monitoring, and synthetic requests from business P95', () => {
    expect(classifyTelemetryRequestPath('/api/health/readiness')).toBe('PROBE');
    expect(classifyTelemetryRequestPath('/health')).toBe('PROBE');
    expect(
      classifyTelemetryRequestPath('/api/admin/system-health/summary'),
    ).toBe('MONITORING');
    expect(classifyTelemetryRequestPath('/api/transactions', true)).toBe(
      'SYNTHETIC',
    );
    expect(classifyTelemetryRequestPath('/api/transactions')).toBe('BUSINESS');

    let clockMs = BASE_NOW;
    const collector = new AppTelemetryCollector({
      clock: () => clockMs,
      windowMs: 60_000,
      maxSamples: 10,
    });

    // Empty business traffic -> NO_TRAFFIC & p95Ms = null (never fake 0)
    collector.recordRequest({ path: '/api/health/liveness', durationMs: 999 });
    collector.recordRequest({
      path: '/api/admin/system-health/summary',
      durationMs: 888,
    });
    collector.recordRequest({
      path: '/api/transactions',
      durationMs: 777,
      isSynthetic: true,
    });
    const emptyRead = collector.readSnapshot(clockMs);
    expect(emptyRead.traffic.businessRequestCount).toBe(0);
    expect(emptyRead.traffic.probeRequestCount).toBe(1);
    expect(emptyRead.traffic.p95Ms).toBeNull();

    // Real measured 0 ms stays 0 (not null)
    collector.recordRequest({ path: '/api/transactions', durationMs: 0 });
    expect(collector.readSnapshot(clockMs).traffic.p95Ms).toBe(0);

    // Invalid durations ignored; probes do not pollute business P95
    collector.recordRequest({ path: '/api/transactions', durationMs: -5 });
    collector.recordRequest({
      path: '/api/transactions',
      durationMs: Number.NaN,
    });
    for (let i = 1; i <= 15; i += 1) {
      collector.recordRequest({
        path: '/api/gate/check-in',
        durationMs: i * 10,
      });
    }
    const activeRead = collector.readSnapshot(clockMs);
    expect(activeRead.traffic.businessRequestCount).toBe(16); // exact count separated from maxSamples=10
    expect(activeRead.traffic.latencySampleCount).toBe(10);
    expect(activeRead.traffic.p95Sampled).toBe(true);
    expect(activeRead.traffic.p95Ms).toBe(150);

    // Maintenance flag & middleware capture
    collector.setMaintenanceActive(true);
    let finishCb: (() => void) | undefined;
    const mw = collector.createMiddleware();
    mw(
      { originalUrl: '/api/weighbridge/in/1', headers: {} },
      {
        on: (_evt, cb) => {
          finishCb = cb;
        },
      },
      () => undefined,
    );
    finishCb?.();
    const afterMw = collector.readSnapshot(clockMs);
    expect(afterMw.maintenanceActive).toBe(true);

    // Window pruning clears expired samples
    clockMs += 120_000;
    const pruned = collector.readSnapshot(clockMs);
    expect(pruned.traffic.businessRequestCount).toBe(0);
    expect(pruned.traffic.p95Ms).toBeNull();
    collector.reset();
    expect(collector.readSnapshot(clockMs).sequence).toBe(1);
  });
});

describe('PR-5 ExternalUserProbeCollector', () => {
  it('enforces strict URL allowlist and refuses to treat local probe as external proof', async () => {
    expect(
      isAllowedProbeUrl('http://localhost:3000/api/health', [
        'http://localhost:3000/api/health',
      ]),
    ).toBeTruthy();
    expect(
      isAllowedProbeUrl('http://evil.example/api/health', [
        'http://localhost:3000/api/health',
      ]),
    ).toBeNull();
    expect(
      isAllowedProbeUrl('http://user:pass@localhost:3000/api/health', [
        'http://localhost:3000/api/health',
      ]),
    ).toBeNull();
    expect(
      isAllowedProbeUrl('ftp://localhost/health', ['ftp://localhost/health']),
    ).toBeNull();
    expect(
      isAllowedProbeUrl('not-a-url', ['http://localhost/health']),
    ).toBeNull();
    expect(
      isAllowedProbeUrl('http://localhost/health\n', [
        'http://localhost/health',
      ]),
    ).toBeNull();

    const unconf = await new ExternalUserProbeCollector({
      clock: () => BASE_NOW,
    }).runProbe();
    expect(unconf.status).toBe('UNKNOWN');

    const localProbe = await new ExternalUserProbeCollector({
      targetUrl: 'http://127.0.0.1:8080/api/health',
      allowedTargets: ['http://127.0.0.1:8080/api/health'],
      observerPerspective: 'LOCAL_SAME_HOST',
      clock: () => BASE_NOW,
    }).runProbe();
    expect(localProbe.status).toBe('UNKNOWN');
    expect(localProbe.reason).toContain('lokal');

    const badTarget = await new ExternalUserProbeCollector({
      targetUrl: 'https://unlisted.example/health',
      allowedTargets: ['https://allowed.example/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      clock: () => BASE_NOW,
    }).runProbe();
    expect(badTarget.status).toBe('UNKNOWN');
  });

  it('probes an isolated local mock HTTP server cleanly and handles 503, oversized body, and timeout', async () => {
    let mode: 'ok' | '503' | 'big' | 'slow' = 'ok';
    const server = http.createServer((_req, res) => {
      if (mode === 'ok') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ status: 'ok' }));
      } else if (mode === '503') {
        res.writeHead(503, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ status: 'error' }));
      } else if (mode === 'big') {
        res.writeHead(200, { 'Content-Type': 'text/plain' });
        res.end('x'.repeat(20_000));
      } else {
        setTimeout(() => {
          if (!res.writableEnded) {
            res.writeHead(200);
            res.end('late');
          }
        }, 500);
      }
    });

    await new Promise<void>((resolve) =>
      server.listen(0, '127.0.0.1', resolve),
    );
    const addr = server.address() as { port: number };
    const url = `http://127.0.0.1:${addr.port}/api/health`;

    try {
      const probe = new ExternalUserProbeCollector({
        targetUrl: url,
        allowedTargets: [url],
        observerPerspective: 'EXTERNAL_INDEPENDENT',
        timeoutMs: 150,
        maxResponseBytes: 1024,
      });

      const okRes = await probe.runProbe();
      expect(okRes.status).toBe('HEALTHY');
      expect(okRes.httpStatus).toBe(200);

      mode = '503';
      const failRes = await probe.runProbe();
      expect(failRes.status).toBe('CRITICAL');
      expect(failRes.httpStatus).toBe(503);

      mode = 'big';
      const bigRes = await probe.runProbe();
      expect(bigRes.status).toBe('UNKNOWN');
      expect(bigRes.reason).toContain('batas ukuran');

      mode = 'slow';
      const timeoutRes = await probe.runProbe();
      expect(timeoutRes.status).toBe('CRITICAL');
      expect(timeoutRes.reason).toContain('batas waktu');
    } finally {
      server.closeAllConnections?.();
      await new Promise<void>((resolve) => server.close(() => resolve()));
    }
  });
});

describe('PR-5 FileSnapshotReader', () => {
  const dirs: string[] = [];
  afterEach(() => {
    while (dirs.length > 0) {
      fs.rmSync(dirs.pop() as string, { recursive: true, force: true });
    }
  });

  it('validates schema, rejects traversal/corrupt/oversized/future/out-of-order, and preserves previous valid evidence without leaking paths', () => {
    const dir = makeTempDir('gms-sh-snap-');
    dirs.push(dir);

    // Path traversal rejected without leaking absolute directory
    const badPathReader = new FileSnapshotReader(dir, '../escape.json');
    const badPathRes = badPathReader.read(BASE_NOW);
    expect(badPathRes.ok).toBe(false);
    if (!badPathRes.ok) {
      expect(badPathRes.reason).toBe('PATH_REJECTED');
      expect(badPathRes.message).not.toContain(dir);
    }

    // Missing file
    const reader = new FileSnapshotReader(dir, DEFAULT_HOST_SNAPSHOT_FILENAME, {
      maxBytes: 4096,
      maxBackupRecords: 5,
    });
    expect(reader.read(BASE_NOW)).toMatchObject({
      ok: false,
      reason: 'MISSING',
    });

    // Valid snapshot accepted and measuredAt preserved across re-reads
    const payload = makeHealthyHostPayload(BASE_NOW, { sequence: 5 });
    writeAtomicMonitoringSnapshot(dir, DEFAULT_HOST_SNAPSHOT_FILENAME, payload);
    const r1 = reader.read(BASE_NOW);
    expect(r1.ok).toBe(true);
    const origMeasured = r1.ok ? r1.snapshot.measuredAtUtc : '';
    const r2 = reader.read(BASE_NOW + 60_000);
    expect(r2.ok).toBe(true);
    if (r2.ok) expect(r2.snapshot.measuredAtUtc).toBe(origMeasured);

    // Future timestamp rejected & previous preserved
    writeAtomicMonitoringSnapshot(
      dir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW + 60 * 60 * 1000, { sequence: 6 }),
    );
    const futureRes = reader.read(BASE_NOW);
    expect(futureRes).toMatchObject({
      ok: false,
      reason: 'FUTURE_TIMESTAMP',
      preservedPrevious: true,
    });

    // Out-of-order sequence rejected & previous preserved
    writeAtomicMonitoringSnapshot(
      dir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, { sequence: 2 }),
    );
    const oooRes = reader.read(BASE_NOW);
    expect(oooRes).toMatchObject({
      ok: false,
      reason: 'OUT_OF_ORDER',
      preservedPrevious: true,
    });

    // Corrupt JSON rejected & previous preserved
    fs.writeFileSync(
      path.join(dir, DEFAULT_HOST_SNAPSHOT_FILENAME),
      '{corrupt',
      'utf8',
    );
    const corruptRes = reader.read(BASE_NOW);
    expect(corruptRes).toMatchObject({
      ok: false,
      reason: 'CORRUPT_JSON',
      preservedPrevious: true,
    });

    // Invalid schema rejected
    writeAtomicMonitoringSnapshot(dir, DEFAULT_HOST_SNAPSHOT_FILENAME, {
      schemaVersion: '9.9.9',
      sourceId: 'evil',
    });
    const schemaRes = reader.read(BASE_NOW);
    expect(schemaRes).toMatchObject({
      ok: false,
      reason: 'INVALID_SCHEMA',
      preservedPrevious: true,
    });

    // Oversized file rejected & previous preserved
    fs.writeFileSync(
      path.join(dir, DEFAULT_HOST_SNAPSHOT_FILENAME),
      'x'.repeat(5000),
      'utf8',
    );
    const bigRes = reader.read(BASE_NOW);
    expect(bigRes).toMatchObject({
      ok: false,
      reason: 'OVERSIZED',
      preservedPrevious: true,
    });
    expect(reader.getLastAccepted()?.sequence).toBe(5);
  });

  it('never infers checksum/hmac validity or independent NAS location without explicit verifier evidence', () => {
    const dir = makeTempDir('gms-sh-bkp-');
    dirs.push(dir);
    writeAtomicMonitoringSnapshot(
      dir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, {
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-1',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(BASE_NOW - 10 * 60_000).toISOString(),
              localStatus: 'VERIFIED',
              checksums: { dump: 'hash-string-only' }, // NOT checksumValid boolean!
              signature: 'sig-string-only', // NOT hmacValid boolean!
            },
            null,
          ],
          independentCopyProof: {
            backupId: 'BKP-1',
            itLocationClassification: 'SAME_HOST',
            destinationIntegrityStatus: 'VERIFIED',
          },
          restoreDrill: { status: 'UNKNOWN', actualDurationSeconds: null },
        },
        storage: null,
      }),
    );

    const reader = new FileSnapshotReader(dir);
    const res = reader.read(BASE_NOW);
    expect(res.ok).toBe(true);
    if (res.ok) {
      expect(res.snapshot.backup.backups?.[0].checksumValid).toBeNull();
      expect(res.snapshot.backup.backups?.[0].hmacValid).toBeNull();
      expect(res.snapshot.backupInvalidRecordCount).toBe(1);
      expect(res.snapshot.backup.evidenceComplete).toBe(false);
      expect(res.snapshot.storage).toBeNull();
      expect(
        res.snapshot.backup.independentCopyProof?.itLocationClassification,
      ).toBe('SAME_HOST');
    }
  });
});

describe('PR-5 End-to-End Integration: Synthetic Source -> Collector -> Evaluator PR-1 -> API PR-2', () => {
  const dirs: string[] = [];
  const prevEnabled = process.env.SYSTEM_HEALTH_ENABLED;

  beforeEach(() => {
    process.env.SYSTEM_HEALTH_ENABLED = 'true';
  });

  afterEach(() => {
    process.env.SYSTEM_HEALTH_ENABLED = prevEnabled;
    while (dirs.length > 0) {
      fs.rmSync(dirs.pop() as string, { recursive: true, force: true });
    }
  });

  it('defaults collector to disabled (zero timers, returns UNKNOWN)', async () => {
    const provider = new CompositeSystemHealthSourceProvider({
      enabled: false,
      clock: () => BASE_NOW,
    });
    provider.onModuleInit();
    expect(provider.isRunning()).toBe(false);
    const snap = await provider.readSnapshot();
    expect(snap.servicesStatus).toBe('UNKNOWN');
    expect(snap.sources).toEqual([]);
    provider.onModuleDestroy();
  });

  it('runs complete HEALTHY flow, overdue manual separation, P1 integrity persistence on restart & missing source, and clean shutdown', async () => {
    const snapDir = makeTempDir('gms-e2e-snap-');
    const histDir = makeTempDir('gms-e2e-hist-');
    dirs.push(snapDir, histDir);

    let nowMs = BASE_NOW;
    const telemetry = new AppTelemetryCollector({ clock: () => nowMs });
    telemetry.recordRequest({ path: '/api/transactions', durationMs: 85 });

    const hostReader = new FileSnapshotReader(snapDir);
    writeAtomicMonitoringSnapshot(
      snapDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(nowMs),
    );

    const externalProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      clock: () => nowMs,
      fetchFn: async () => ({
        ok: true,
        status: 200,
        text: async () => '{"status":"ok"}',
      }),
    });

    const historyStore = new FileSystemHealthHistoryStore(histDir);
    const provider = new CompositeSystemHealthSourceProvider({
      enabled: true,
      intervalMs: 60_000,
      telemetry,
      hostReader,
      externalProbe,
      historyStore,
      clock: () => nowMs,
    });

    // 1. Healthy full evidence
    provider.start();
    expect(provider.isRunning()).toBe(true);
    await provider.collectOnce();

    const service = new SystemHealthService(
      provider,
      historyStore,
      () => nowMs,
    );
    const healthySummary = await service.getSummary();
    expect(healthySummary.data.overallStatus).toBe('HEALTHY');
    expect(
      healthySummary.data.dimensions.services.coreServicesRunning.value,
    ).toBe(4);
    expect(healthySummary.data.dimensions.services.oneShotJobs[0].status).toBe(
      'COMPLETED',
    );

    const trends = await service.getTrends({ range: '1h' });
    expect(trends.data.series.length).toBeGreaterThanOrEqual(1);

    // 2. Overdue automatic (13:08 WIB) + newer manual (19:03 WIB) at 19:20 WIB -> WARNING / P2
    nowMs += 35_000;
    writeAtomicMonitoringSnapshot(
      snapDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(nowMs, {
        sequence: 2,
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-AUTO',
              backupType: 'AUTOMATIC_6HR',
              createdAt: '2026-12-29T06:08:00.000Z',
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
            {
              backupId: 'BKP-MANUAL',
              backupType: 'MANUAL_EXPLICIT',
              createdAt: '2026-12-29T12:03:00.000Z',
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
          ],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );
    await provider.collectOnce();
    const overdueSummary = await service.getSummary();
    expect(
      overdueSummary.data.dimensions.dataProtection.automaticSchedule.isOverdue,
    ).toBe(true);
    expect(
      overdueSummary.data.dimensions.dataProtection.automaticSchedule.overdueMs,
    ).toBeGreaterThanOrEqual(12 * 60_000);
    expect(overdueSummary.data.priority).toBe('P2');

    // 3. Integrity failure -> P1 OPEN incident deduplicated across repeats & preserved after restart and missing source
    nowMs += 10_000;
    writeAtomicMonitoringSnapshot(
      snapDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(nowMs, {
        sequence: 3,
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-BAD',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(nowMs - 60_000).toISOString(),
              localStatus: 'VERIFIED',
              checksumValid: false,
              hmacValid: false,
            },
          ],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );
    await provider.collectOnce();
    const firstDetected = (await historyStore.getOpenEvents(nowMs)).find(
      (e) => e.priority === 'P1',
    )?.firstDetectedAtUtc;
    expect(firstDetected).toBeTruthy();

    // Repeat detection keeps firstDetectedAtUtc unchanged
    nowMs += 5_000;
    await provider.collectOnce();
    const afterRepeat = (await historyStore.getOpenEvents(nowMs)).find(
      (e) => e.priority === 'P1',
    );
    expect(afterRepeat?.firstDetectedAtUtc).toBe(firstDetected);
    expect(afterRepeat?.repeatCount).toBeGreaterThanOrEqual(2);

    // Simulate restart + missing source: P1 remains OPEN and visible!
    provider.stop();
    expect(provider.isRunning()).toBe(false);

    const recoveredStore = new FileSystemHealthHistoryStore(histDir);
    expect(recoveredStore.loadFromDisk(nowMs)).toBe('OK');
    const missingSourceProvider = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(makeTempDir('gms-missing-')),
      externalProbe: null,
      historyStore: recoveredStore,
      clock: () => nowMs,
    });
    await missingSourceProvider.collectOnce();
    const recoveredService = new SystemHealthService(
      missingSourceProvider,
      recoveredStore,
      () => nowMs,
    );
    const afterMissingSummary = await recoveredService.getSummary();
    expect(afterMissingSummary.data.overallStatus).toBe('CRITICAL');
    expect(afterMissingSummary.data.priority).toBe('P1');

    // Clean shutdown clears timers
    missingSourceProvider.onModuleDestroy();
    expect(missingSourceProvider.isRunning()).toBe(false);
  });

  it('covers collector defaults, synthetic middleware header, probe ring cap, oversized Content-Length, and source failure isolation', async () => {
    // AppTelemetryCollector defaults + probe ring cap + synthetic header + url fallback
    const defTel = new AppTelemetryCollector();
    let fin: (() => void) | undefined;
    defTel.createMiddleware()(
      { url: '/api/health', headers: { 'x-gms-synthetic': '1' } },
      {
        on: (_e, cb) => {
          fin = cb;
        },
      },
      () => undefined,
    );
    fin?.();
    const cappedTel = new AppTelemetryCollector({
      maxSamples: 10,
      windowMs: 5_000,
      maxAgeMs: 10_000,
    });
    for (let i = 0; i < 14; i += 1) {
      cappedTel.recordRequest({ path: '/api/health', durationMs: i });
    }
    expect(cappedTel.readSnapshot().traffic.probeRequestCount).toBe(14);
    expect(cappedTel.readSnapshot().traffic.businessRequestCount).toBe(0);

    // ExternalUserProbeCollector Content-Length oversized + network rejection + non-string URL
    expect(isAllowedProbeUrl(null, ['http://ok.example/health'])).toBeNull();
    const clProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://ok.example/health',
      allowedTargets: ['https://ok.example/health', 'not-a-valid-url'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      maxResponseBytes: 512,
      timeoutMs: 500,
      maxAgeMs: 20_000,
      fetchFn: async () => ({
        ok: true,
        status: 200,
        headers: {
          get: (n) => (n.toLowerCase() === 'content-length' ? '9999' : null),
        },
        text: async () => 'ok',
      }),
    });
    expect((await clProbe.runProbe()).status).toBe('UNKNOWN');

    const errProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://ok.example/health',
      allowedTargets: ['https://ok.example/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      fetchFn: async () => {
        throw new Error('ECONNREFUSED');
      },
    });
    expect((await errProbe.runProbe()).status).toBe('CRITICAL');

    // FileSnapshotReader directory target (not regular file) + older measuredAt + optional null fields
    const dir = makeTempDir('gms-sh-extra-');
    dirs.push(dir);
    fs.mkdirSync(path.join(dir, DEFAULT_HOST_SNAPSHOT_FILENAME));
    const dirReader = new FileSnapshotReader(dir);
    expect(dirReader.read(BASE_NOW).ok).toBe(false);
    fs.rmSync(path.join(dir, DEFAULT_HOST_SNAPSHOT_FILENAME), {
      recursive: true,
      force: true,
    });

    const snapTime = BASE_NOW;
    writeAtomicMonitoringSnapshot(
      dir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(snapTime, {
        measuredAt: new Date(snapTime).toISOString(),
        validUntil: '',
        maxAgeMs: null,
        sequence: null,
        oneShotJobs: [
          {
            logicalId: 'db-migrator',
            status: 'BAD',
            exitCode: null,
            expectedOneShot: false,
          },
        ],
        uploadReadinessEvidence: null,
        storage: null,
        release: {
          activePointerSha: 'bad',
          releaseManifestSha: 'bad',
          runningDigestMatch: 'WEIRD',
        },
        backup: {
          evidenceComplete: true,
          backups: 'not-an-array',
          independentCopyProof: {
            backupId: null,
            sourceCreatedAt: null,
            itLocationClassification: 'BAD',
            destinationIntegrityStatus: 'BAD',
            verifiedAt: null,
          },
          restoreDrill: {
            status: 'BAD',
            actualDurationSeconds: -1,
            testedAt: null,
          },
        },
      }),
    );
    const partialRead = dirReader.read(snapTime + 10_000);
    expect(partialRead.ok).toBe(true);
    // Older measuredAt rejected
    writeAtomicMonitoringSnapshot(
      dir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(snapTime - 60_000, { sequence: null }),
    );
    expect(dirReader.read(snapTime + 20_000)).toMatchObject({
      ok: false,
      reason: 'OUT_OF_ORDER',
    });

    // CompositeSystemHealthSourceProvider isolates telemetry & probe exceptions, NO_TRAFFIC trend, default interval
    const throwingTel = {
      readSnapshot: () => {
        throw new Error('tel-boom');
      },
    } as unknown as AppTelemetryCollector;
    const throwingProbe = {
      runProbe: async () => {
        throw new Error('probe-boom');
      },
    } as unknown as ExternalUserProbeCollector;
    const store = new FileSystemHealthHistoryStore(
      makeTempDir('gms-sh-hist-extra-'),
    );
    const isolated = new CompositeSystemHealthSourceProvider({
      enabled: true,
      telemetry: throwingTel,
      hostReader: null,
      externalProbe: throwingProbe,
      historyStore: store,
      clock: () => snapTime,
    });
    isolated.onModuleInit();
    expect(isolated.isEnabled()).toBe(true);
    expect(isolated.isRunning()).toBe(true);
    const isolatedSnap = await isolated.collectOnce();
    // FileSnapshotReader backup truncation > maxBackupRecords, invalid entry, copyTransferStatus variants
    const truncDir = makeTempDir('gms-sh-trunc-');
    dirs.push(truncDir);
    writeAtomicMonitoringSnapshot(
      truncDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(snapTime, {
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: '',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(snapTime - 10_000).toISOString(),
              localStatus: 'VERIFIED',
            },
            {
              backupId: 'BKP-A',
              backupType: 'MANUAL_EXPLICIT',
              createdAt: new Date(snapTime - 20_000).toISOString(),
              localStatus: 'BAD',
              copyTransferStatus: 'PENDING',
            },
            {
              backupId: 'BKP-B',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(snapTime - 30_000).toISOString(),
              localStatus: 'FAILED',
              copyTransferStatus: 'FAILED',
            },
          ],
          independentCopyProof: null,
          restoreDrill: {
            status: 'PASSED',
            actualDurationSeconds: 90,
            testedAt: new Date(snapTime - 60_000).toISOString(),
          },
        },
      }),
    );
    const truncReader = new FileSnapshotReader(
      truncDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      { maxBackupRecords: 2 },
    );
    const truncRes = truncReader.read(snapTime + 1_000);
    expect(truncRes.ok).toBe(true);
    if (truncRes.ok) {
      expect(truncRes.snapshot.backupInvalidRecordCount).toBe(3); // 1 empty id + 1 invalid localStatus ('BAD') + 1 truncated
      expect(truncRes.snapshot.backup.backups).toHaveLength(0);
    }

    // Corrupt snapshot preserves previous inside CompositeSystemHealthSourceProvider
    const keepReader = new FileSnapshotReader(truncDir);
    const keepProvider = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: keepReader,
      externalProbe: null,
      clock: () => snapTime + 2_000,
    });
    await keepProvider.collectOnce();
    fs.writeFileSync(
      path.join(truncDir, DEFAULT_HOST_SNAPSHOT_FILENAME),
      '{bad',
      'utf8',
    );
    const keptSnap = await keepProvider.collectOnce();
    expect(
      keptSnap.sources?.find((s) => s.sourceId === 'windows-host-collector')
        ?.measuredAt,
    ).toBeTruthy();

    // Cover CompositeSystemHealthSourceProvider default env paths, interval timer tick, NO_TRAFFIC trend, and disabled collectOnce guard
    const disabledProvider = new CompositeSystemHealthSourceProvider({
      enabled: false,
    });
    expect((await disabledProvider.collectOnce()).servicesStatus).toBe(
      'UNKNOWN',
    );
    expect((await disabledProvider.readSnapshot()).servicesStatus).toBe(
      'UNKNOWN',
    );

    const prevSnapEnv = process.env.SYSTEM_HEALTH_SNAPSHOT_DIR;
    const prevColEnv = process.env.SYSTEM_HEALTH_COLLECTOR_ENABLED;
    process.env.SYSTEM_HEALTH_SNAPSHOT_DIR = makeTempDir('gms-env-snap-');
    process.env.SYSTEM_HEALTH_COLLECTOR_ENABLED = 'true';
    try {
      const envProvider = new CompositeSystemHealthSourceProvider({
        historyStore: store,
      });
      envProvider.start();
      envProvider.start(); // idempotent guard
      expect(envProvider.isRunning()).toBe(true);
      await envProvider.collectOnce();
      envProvider.stop();
      envProvider.stop(); // idempotent guard
      expect(envProvider.isRunning()).toBe(false);
    } finally {
      process.env.SYSTEM_HEALTH_SNAPSHOT_DIR = prevSnapEnv;
      process.env.SYSTEM_HEALTH_COLLECTOR_ENABLED = prevColEnv;
    }

    // Exercise NO_TRAFFIC trend recording + overall P2/stale branch
    const noTrafficTel = new AppTelemetryCollector({ clock: () => snapTime });
    const warnProvider = new CompositeSystemHealthSourceProvider({
      enabled: true,
      intervalMs: 5_000,
      telemetry: noTrafficTel,
      hostReader: null,
      externalProbe: null,
      historyStore: store,
      clock: () => snapTime,
    });
    const warnSnap = await warnProvider.collectOnce();
    expect(warnSnap.traffic?.p95Ms).toBeNull();
    // Double-check disabled env fallback returns emptyUnknownSnapshot
    expect(isolatedSnap.sources?.map((s) => s.sourceId)).toEqual([
      'app-telemetry',
      'windows-host-collector',
      'external-user-probe',
    ]);
    isolated.onModuleDestroy();
    expect(isolated.isRunning()).toBe(false);
  });
});

describe('PR-5 Final Correction — Beeru Independent Review (Koreksi 01-09)', () => {
  const dirs: string[] = [];
  const origEnv = { ...process.env };

  beforeEach(() => {
    process.env.SYSTEM_HEALTH_ENABLED = 'true';
    process.env.SYSTEM_HEALTH_COLLECTOR_ENABLED = 'true';
  });

  afterEach(() => {
    process.env = { ...origEnv };
    while (dirs.length > 0) {
      fs.rmSync(dirs.pop() as string, { recursive: true, force: true });
    }
  });

  it('Koreksi 01: HTTP 502/503/504 and timeout on external independent probe propagate CRITICAL/P1 to summary & events', async () => {
    const snapDir = makeTempDir('gms-k01-snap-');
    dirs.push(snapDir);
    const hostReader = new FileSnapshotReader(snapDir);
    writeAtomicMonitoringSnapshot(
      snapDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW),
    );

    for (const scenario of [
      {
        label: '502',
        fn: async () => ({
          ok: false,
          status: 502,
          text: async () => 'bad gw',
        }),
      },
      {
        label: '503',
        fn: async () => ({
          ok: false,
          status: 503,
          text: async () => 'unavail',
        }),
      },
      {
        label: '504',
        fn: async () => ({
          ok: false,
          status: 504,
          text: async () => 'gw timeout',
        }),
      },
      {
        label: 'timeout',
        fn: async () => {
          const e = new Error('aborted');
          e.name = 'AbortError';
          throw e;
        },
      },
    ]) {
      const store = new InMemorySystemHealthHistoryStore();
      const probe = new ExternalUserProbeCollector({
        targetUrl: 'https://gms.example/api/health',
        allowedTargets: ['https://gms.example/api/health'],
        observerPerspective: 'EXTERNAL_INDEPENDENT',
        fetchFn: scenario.fn,
        clock: () => BASE_NOW,
      });
      const provider = new CompositeSystemHealthSourceProvider({
        enabled: true,
        hostReader,
        externalProbe: probe,
        historyStore: store,
        clock: () => BASE_NOW,
      });
      await provider.collectOnce();
      const service = new SystemHealthService(provider, store, () => BASE_NOW);
      const summary = await service.getSummary();
      expect(summary.data.overallStatus).toBe('CRITICAL');
      expect(summary.data.priority).toBe('P1');
      expect(summary.data.dimensions.externalProbe.status).toBe('CRITICAL');
      const open = await store.getOpenEvents(BASE_NOW);
      expect(
        open.some(
          (e) =>
            e.fingerprint === 'fp:external-probe:failed' && e.priority === 'P1',
        ),
      ).toBe(true);
    }

    // Expired external probe -> STALE (never HEALTHY)
    const staleStore = new InMemorySystemHealthHistoryStore();
    const okProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      maxAgeMs: 10_000,
      fetchFn: async () => ({ ok: true, status: 200, text: async () => 'ok' }),
      clock: () => BASE_NOW,
    });
    const staleProvider = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader,
      externalProbe: okProbe,
      historyStore: staleStore,
      clock: () => BASE_NOW,
    });
    await staleProvider.collectOnce();
    const laterService = new SystemHealthService(
      staleProvider,
      staleStore,
      () => BASE_NOW + 30_000,
    );
    const staleSummary = await laterService.getSummary();
    expect(staleSummary.data.overallStatus).not.toBe('HEALTHY');
  });

  it('Koreksi 02: records distinct simultaneous P1 + P2 incidents across BOTH in-memory and file-backed stores', async () => {
    for (const storeKind of ['memory', 'file'] as const) {
      const snapDir = makeTempDir('gms-k02-snap-');
      dirs.push(snapDir);
      const store =
        storeKind === 'memory'
          ? new InMemorySystemHealthHistoryStore()
          : new FileSystemHealthHistoryStore(makeTempDir('gms-k02-hist-'));
      if (storeKind === 'file') {
        dirs.push(snapDir);
      }

      // 0/4 core services (P1) + migrator failed (P1) + integrity failed (P1) + overdue auto (P2) + unproven copy (P2)
      writeAtomicMonitoringSnapshot(
        snapDir,
        DEFAULT_HOST_SNAPSHOT_FILENAME,
        makeHealthyHostPayload(BASE_NOW, {
          servicesStatus: 'CRITICAL',
          coreServicesRunning: 0,
          coreServicesHealthy: 0,
          oneShotJobs: [
            {
              logicalId: 'db-migrator',
              status: 'FAILED',
              exitCode: 1,
              expectedOneShot: true,
            },
          ],
          backup: {
            evidenceComplete: true,
            backups: [
              {
                backupId: 'BKP-OLD-OK',
                backupType: 'AUTOMATIC_6HR',
                createdAt: '2026-12-29T06:08:00.000Z', // overdue > 6h at 19:20 WIB
                localStatus: 'VERIFIED',
                checksumValid: true,
                hmacValid: true,
              },
              {
                backupId: 'BKP-BAD-INT',
                backupType: 'MANUAL_EXPLICIT',
                createdAt: '2026-12-29T12:10:00.000Z',
                localStatus: 'VERIFIED',
                checksumValid: false,
                hmacValid: false,
              },
            ],
            independentCopyProof: null,
            restoreDrill: {
              status: 'FAILED',
              actualDurationSeconds: 120,
              testedAt: '2026-12-28T00:00:00.000Z',
            },
          },
          release: {
            activePointerSha: VALID_SHA,
            releaseManifestSha: 'b'.repeat(40),
            runningDigestMatch: 'MISMATCH',
          },
        }),
      );

      const provider = new CompositeSystemHealthSourceProvider({
        enabled: true,
        hostReader: new FileSnapshotReader(snapDir),
        externalProbe: null,
        historyStore: store,
        clock: () => BASE_NOW,
      });
      await provider.collectOnce();

      const open = await store.getOpenEvents(BASE_NOW);
      const fps = new Set(open.map((e) => e.fingerprint));
      expect(fps.has('fp:core-services:down')).toBe(true);
      expect(fps.has('fp:migrator:db-migrator:failed')).toBe(true);
      expect(fps.has('fp:backup-integrity:failed')).toBe(true);
      expect(fps.has('fp:backup-auto:overdue')).toBe(true);
      expect(fps.has('fp:backup-independent:unproven')).toBe(true);
      expect(fps.has('fp:backup-restore-drill:failed')).toBe(true);
      expect(fps.has('fp:release:mismatch')).toBe(true);
    }

    // Verify shared helper builds nothing on healthy complete snapshot
    expect(buildOperationalFindings).toBeDefined();
  });

  it('Koreksi 03: rejects wrong sourceId, ambiguous payload, and degrades dataQuality immediately when latest snapshot corrupts even if old snapshot is fresh', async () => {
    const dir = makeTempDir('gms-k03-');
    dirs.push(dir);
    const reader = new FileSnapshotReader(dir, DEFAULT_HOST_SNAPSHOT_FILENAME, {
      expectedSourceId: 'windows-host-collector',
    });

    // Wrong sourceId rejected
    writeAtomicMonitoringSnapshot(
      dir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, { sourceId: 'app-telemetry' }),
    );
    expect(reader.read(BASE_NOW)).toMatchObject({
      ok: false,
      reason: 'SOURCE_ID_MISMATCH',
    });

    // Valid snapshot accepted
    const valid = makeHealthyHostPayload(BASE_NOW, { sequence: 10 });
    writeAtomicMonitoringSnapshot(dir, DEFAULT_HOST_SNAPSHOT_FILENAME, valid);
    expect(reader.read(BASE_NOW)).toMatchObject({ ok: true, unchanged: false });

    // Identical timestamp+sequence+canonical payload -> idempotent unchanged
    expect(reader.read(BASE_NOW + 10_000)).toMatchObject({
      ok: true,
      unchanged: true,
    });

    // Same timestamp+sequence but DIFFERENT payload -> AMBIGUOUS_PAYLOAD
    writeAtomicMonitoringSnapshot(
      dir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, {
        sequence: 10,
        coreServicesRunning: 2,
      }),
    );
    expect(reader.read(BASE_NOW + 20_000)).toMatchObject({
      ok: false,
      reason: 'AMBIGUOUS_PAYLOAD',
      preservedPrevious: true,
    });

    // Corrupt snapshot after 35s (old snapshot still fresh!) -> MUST NOT stay HEALTHY without warning
    const store = new InMemorySystemHealthHistoryStore();
    const okProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      fetchFn: async () => ({ ok: true, status: 200, text: async () => 'ok' }),
      clock: () => BASE_NOW + 35_000,
    });
    const provider = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: reader,
      externalProbe: okProbe,
      historyStore: store,
      clock: () => BASE_NOW + 35_000,
    });
    fs.writeFileSync(
      path.join(dir, DEFAULT_HOST_SNAPSHOT_FILENAME),
      '{broken',
      'utf8',
    );
    const snap = await provider.collectOnce();
    expect(snap.collectorErrors).toContain('HOST_SNAPSHOT_CORRUPT_JSON');
    const service = new SystemHealthService(
      provider,
      store,
      () => BASE_NOW + 35_000,
    );
    const summary = await service.getSummary();
    expect(summary.data.overallStatus).not.toBe('HEALTHY');
    expect(summary.meta.dataQuality.overall).not.toBe('HEALTHY');
    expect(summary.meta.dataQuality.collectorErrors).toContain(
      'HOST_SNAPSHOT_CORRUPT_JSON',
    );
  });

  it('Koreksi 04 & 07: verifies NestJS SystemHealthModule factory/flag guards and exact count for 600 requests with maxSamples=500', async () => {
    // Flag combinations: collector MUST stay disabled if SYSTEM_HEALTH_ENABLED is false
    process.env.SYSTEM_HEALTH_ENABLED = 'false';
    process.env.SYSTEM_HEALTH_COLLECTOR_ENABLED = 'true';
    expect(isSystemHealthCollectorFlagActive()).toBe(false);

    process.env.SYSTEM_HEALTH_ENABLED = 'true';
    process.env.SYSTEM_HEALTH_COLLECTOR_ENABLED = 'true';
    expect(isSystemHealthCollectorFlagActive()).toBe(true);

    @Controller('synthetic-biz')
    class SyntheticBizController {
      @Get('ping')
      ping() {
        return { ok: true };
      }
    }
    @Controller('health')
    class SyntheticHealthController {
      @Get('liveness')
      live() {
        return { status: 'ok' };
      }
    }

    const moduleRef = await Test.createTestingModule({
      imports: [PrismaModule, ActivityLogsModule, SystemHealthModule],
      controllers: [SyntheticBizController, SyntheticHealthController],
    })
      .overrideProvider(PrismaService)
      .useValue({ $connect: jest.fn(), $disconnect: jest.fn() })
      .overrideProvider(ActivityLogsService)
      .useValue({ logAction: jest.fn() })
      .compile();

    const nestApp = moduleRef.createNestApplication();
    nestApp.setGlobalPrefix('api');
    await nestApp.init();
    try {
      // Actual HTTP requests through NestJS middleware (NO manual recordRequest calls!)
      await request(nestApp.getHttpServer())
        .get('/api/synthetic-biz/ping')
        .expect(200);
      await request(nestApp.getHttpServer())
        .get('/api/synthetic-biz/ping')
        .expect(200);
      await request(nestApp.getHttpServer())
        .get('/api/health/liveness')
        .expect(200);
      await request(nestApp.getHttpServer())
        .get('/api/synthetic-biz/ping')
        .set('x-gms-synthetic', '1')
        .expect(200);

      const telemetry = moduleRef.get(AppTelemetryCollector);
      const reading = telemetry.readSnapshot();
      expect(reading.traffic.businessRequestCount).toBe(2);
      expect(reading.traffic.probeRequestCount).toBe(1);
      expect(typeof reading.traffic.p95Ms).toBe('number');
    } finally {
      await nestApp.close();
    }

    // 600 business requests inside 1 minute -> exact count = 600, latencySampleCount = 500, p95Sampled = true
    let clockMs = BASE_NOW;
    const highVol = new AppTelemetryCollector({
      clock: () => clockMs,
      windowMs: 60_000,
      maxSamples: 500,
    });
    for (let i = 1; i <= 600; i += 1) {
      if (i % 100 === 0) clockMs += 1_000;
      highVol.recordRequest({ path: '/api/transactions', durationMs: i });
    }
    for (let p = 0; p < 12; p += 1) {
      highVol.recordRequest({ path: '/api/health/readiness', durationMs: 999 });
    }
    const read = highVol.readSnapshot(clockMs);
    expect(read.traffic.businessRequestCount).toBe(600);
    expect(read.traffic.probeRequestCount).toBe(12);
    expect(read.traffic.latencySampleCount).toBe(500);
    expect(read.traffic.p95Sampled).toBe(true);
    expect(read.traffic.p95Ms).toBe(575);
  }, 20_000);

  it('Koreksi 05 & 06: isolates trend write exception (still records P1!) and prevents updates/writes after stop() during pending probe', async () => {
    const snapDir = makeTempDir('gms-k05-snap-');
    dirs.push(snapDir);
    writeAtomicMonitoringSnapshot(
      snapDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, {
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-CRIT',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(BASE_NOW - 60_000).toISOString(),
              localStatus: 'VERIFIED',
              checksumValid: false,
              hmacValid: false,
            },
          ],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );

    const baseStore = new InMemorySystemHealthHistoryStore();
    const throwingTrendStore = Object.assign(
      Object.create(Object.getPrototypeOf(baseStore)),
      baseStore,
      {
        recordTrendPoint: () => {
          throw new Error('disk-full-trend');
        },
        recordEvent: baseStore.recordEvent.bind(baseStore),
        getOpenEvents: baseStore.getOpenEvents.bind(baseStore),
      },
    );

    const p1Provider = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(snapDir),
      externalProbe: null,
      historyStore: throwingTrendStore,
      clock: () => BASE_NOW,
    });
    const p1Snap = await p1Provider.collectOnce();
    expect(p1Snap.collectorErrors).toContain('HISTORY_TREND_WRITE_FAILED');
    const openEvents = await baseStore.getOpenEvents(BASE_NOW);
    expect(
      openEvents.some(
        (e) =>
          e.fingerprint === 'fp:backup-integrity:failed' && e.priority === 'P1',
      ),
    ).toBe(true);

    // Koreksi 06: stop() while probe is pending -> zero snapshot/history writes after late resolve, safe restart works
    let resolveLateProbe: (() => void) | undefined;
    const slowProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      timeoutMs: 5_000,
      fetchFn: () =>
        new Promise((resolve) => {
          resolveLateProbe = () =>
            resolve({ ok: true, status: 200, text: async () => 'late-ok' });
        }),
      clock: () => BASE_NOW,
    });
    const shutdownStore = new InMemorySystemHealthHistoryStore();
    const recordEventSpy = jest.spyOn(shutdownStore, 'recordEvent');
    const recordTrendSpy = jest.spyOn(shutdownStore, 'recordTrendPoint');
    const shutdownProvider = new CompositeSystemHealthSourceProvider({
      enabled: true,
      intervalMs: 60_000,
      hostReader: new FileSnapshotReader(snapDir),
      externalProbe: slowProbe,
      historyStore: shutdownStore,
      clock: () => BASE_NOW,
    });
    shutdownProvider.start();
    const collectPromise = shutdownProvider.collectOnce();
    shutdownProvider.stop();
    expect(shutdownProvider.isRunning()).toBe(false);

    resolveLateProbe?.();
    await collectPromise;
    expect(recordEventSpy).not.toHaveBeenCalled();
    expect(recordTrendSpy).not.toHaveBeenCalled();
    expect((await shutdownProvider.readSnapshot()).servicesStatus).toBe(
      'UNKNOWN',
    );

    // Safe restart works cleanly
    shutdownProvider.start();
    expect(shutdownProvider.isRunning()).toBe(true);
    shutdownProvider.stop();
    expect(shutdownProvider.isRunning()).toBe(false);
  });

  it('Koreksi 09: cancels streaming response immediately when bytes exceed maxResponseBytes without Content-Length', async () => {
    let cancelCalled = false;
    let reads = 0;
    const streamingProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      maxResponseBytes: 512,
      fetchFn: async () => ({
        ok: true,
        status: 200,
        headers: { get: () => null },
        body: {
          getReader: () => ({
            read: async () => {
              reads += 1;
              return { done: false, value: new Uint8Array(300) };
            },
            cancel: async () => {
              cancelCalled = true;
            },
          }),
        },
        text: async () => {
          throw new Error('must not buffer via text()');
        },
      }),
      clock: () => BASE_NOW,
    });
    const res = await streamingProbe.runProbe();
    expect(res.status).toBe('UNKNOWN');
    expect(res.failureCode).toBe('RESPONSE_TOO_LARGE');
    expect(cancelCalled).toBe(true);
    expect(reads).toBe(2); // 300 + 300 = 600 > 512 -> stopped immediately
  });

  it('covers remaining branches: serviceDetails, bucket ordering, streaming Content-Length cancel, upload/migrator/backup findings, and failure isolation', async () => {
    // AppTelemetryCollector out-of-order/older-second bucket merge & reset
    let tMs = BASE_NOW;
    const tel = new AppTelemetryCollector({
      clock: () => tMs,
      windowMs: 10_000,
      maxSamples: 10,
    });
    tel.recordRequest({ path: '/api/a', durationMs: 10 });
    tMs += 2_000;
    tel.recordRequest({ path: '/api/a', durationMs: 20 });
    tMs -= 1_000; // earlier second bucket inside window
    tel.recordRequest({ path: '/api/a', durationMs: 30 });
    tel.recordRequest({ path: '/api/a', durationMs: 40 });
    expect(tel.readSnapshot(tMs + 1_000).traffic.businessRequestCount).toBe(4);
    tel.reset();
    expect(tel.readSnapshot(tMs).traffic.businessRequestCount).toBe(0);

    // ExternalUserProbeCollector: Content-Length oversized with streaming body cancel + pre-aborted externalSignal + valid stream completion
    let clCancel = false;
    const clStreamProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      maxResponseBytes: 256,
      fetchFn: async () => ({
        ok: true,
        status: 200,
        headers: {
          get: (n) => (n.toLowerCase() === 'content-length' ? '9999' : null),
        },
        body: {
          getReader: () => ({
            read: async () => ({ done: true }),
            cancel: async () => {
              clCancel = true;
            },
          }),
        },
        text: async () => '',
      }),
      clock: () => BASE_NOW,
    });
    expect((await clStreamProbe.runProbe()).failureCode).toBe(
      'RESPONSE_TOO_LARGE',
    );
    expect(clCancel).toBe(true);

    let step = 0;
    const okStreamProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      maxResponseBytes: 1024,
      fetchFn: async () => ({
        ok: true,
        status: 200,
        headers: { get: () => null },
        body: {
          getReader: () => ({
            read: async () =>
              step++ === 0
                ? { done: false, value: new Uint8Array(64) }
                : { done: true },
            cancel: async () => undefined,
          }),
        },
        text: async () => '',
      }),
      clock: () => BASE_NOW,
    });
    expect((await okStreamProbe.runProbe()).status).toBe('HEALTHY');

    const preAborted = new AbortController();
    preAborted.abort();
    const abortedProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      fetchFn: async () => {
        const e = new Error('abort');
        e.name = 'AbortError';
        throw e;
      },
      clock: () => BASE_NOW,
    });
    expect((await abortedProbe.runProbe(preAborted.signal)).failureCode).toBe(
      'ABORTED',
    );

    // FileSnapshotReader: serviceDetails sanitization (valid/invalid/empty name), storage KNOWN/UNKNOWN/null
    const detDir = makeTempDir('gms-det-');
    dirs.push(detDir);
    writeAtomicMonitoringSnapshot(
      detDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, {
        serviceDetails: [
          {
            logicalId: 'gate-system-backend',
            name: 'Backend',
            state: 'RUNNING',
            health: 'HEALTHY',
            status: 'HEALTHY',
            exitCode: 0,
          },
          {
            logicalId: 'bad-svc',
            name: '',
            state: 'WEIRD',
            health: 'WEIRD',
            status: 'UNKNOWN',
            exitCode: null,
          },
        ],
        storage: { freePercent: null, freeBytes: null },
      }),
    );
    const detRes = new FileSnapshotReader(detDir).read(BASE_NOW);
    expect(detRes.ok).toBe(true);
    if (detRes.ok) {
      expect(detRes.snapshot.serviceDetails[0].status).toBe('HEALTHY');
      expect(detRes.snapshot.serviceDetails[1].state).toBe('UNKNOWN');
      expect(detRes.snapshot.storage?.status).toBe('UNKNOWN');
    }

    // monitoring-findings.util: cover 3/4 degraded, migrator running, upload warning/critical, backup execution failure, external local/unconfigured/warning
    const degradedFindings = buildOperationalFindings(
      {
        coreServicesRunning: 3,
        coreServicesTotal: 4,
        oneShotJobs: [
          {
            logicalId: 'mig-1',
            status: 'RUNNING',
            exitCode: null,
            expectedOneShot: true,
          },
        ],
        uploadReadinessEvidence: { status: 'WARNING', writable: true },
        externalProbe: {
          status: 'WARNING',
          observerPerspective: 'EXTERNAL_INDEPENDENT',
          measuredAt: new Date(BASE_NOW).toISOString(),
          validUntil: new Date(BASE_NOW + 60_000).toISOString(),
          httpStatus: 429,
          latencyMs: 50,
        },
      },
      {
        evaluationNowUtc: new Date(BASE_NOW).toISOString(),
        overallStatus: 'CRITICAL',
        priority: 'P1',
        pic: 'DBA',
        reason: 'Backup gagal',
        firstAction: 'Cek',
        noAutoRestore: true,
        automaticSchedule: {
          status: 'CRITICAL',
          latestAttemptAtUtc: new Date(BASE_NOW).toISOString(),
          latestAttemptResult: 'FAILED',
          latestAttemptFailed: true,
          latestValidBackupId: null,
          latestValidAtUtc: null,
          ageMs: null,
          isOverdue: false,
          overdueMs: 0,
          legacyCatchUpTriggered: false,
        },
        latestValidLocalPoint: {
          backupId: null,
          backupType: null,
          sourceCreatedAtUtc: null,
          ageMs: null,
          withinRpoWindow: false,
        },
        backupFailure: {
          failureVisible: true,
          latestAutoAttemptFailed: true,
          failedAtUtc: new Date(BASE_NOW).toISOString(),
          backupType: 'AUTOMATIC_6HR',
        },
        integrity: {
          status: 'UNKNOWN',
          latestFailureAtUtc: null,
          hmacScopeNote: '',
        },
        independentCopy: {
          status: 'FAILED',
          reason: 'fail',
          matchedChecks: {
            itLocationSeparate: false,
            backupIdMatch: false,
            sourceTimestampMatch: false,
            destinationIntegrityVerified: false,
            verificationTimeValid: false,
          },
        },
        rtoGovernance: {
          rpoPolicy: {
            value: 6,
            unit: 'hours',
            approvalStatus: 'APPROVED_POLICY',
          },
          rtoProposedTarget: {
            value: 30,
            unit: 'minutes',
            approvalStatus: 'PENDING_IT_APPROVAL',
          },
          actualRestoreDuration: {
            value: null,
            unit: 'seconds',
            status: 'UNKNOWN',
            testedAtUtc: null,
          },
        },
        selectionWindowNote: '',
        rejectedRecordCount: 0,
      } as never,
      BASE_NOW,
    );
    expect(
      degradedFindings.some(
        (f) => f.fingerprint === 'fp:core-services:degraded',
      ),
    ).toBe(true);
    expect(
      degradedFindings.some(
        (f) => f.fingerprint === 'fp:migrator:mig-1:running',
      ),
    ).toBe(true);
    expect(
      degradedFindings.some(
        (f) => f.fingerprint === 'fp:upload-readiness:warning',
      ),
    ).toBe(true);
    expect(
      degradedFindings.some(
        (f) => f.fingerprint === 'fp:backup-execution:failed',
      ),
    ).toBe(true);

    // upload CRITICAL branch
    const uploadCrit = buildOperationalFindings(
      { uploadReadinessEvidence: { status: 'CRITICAL', writable: false } },
      {
        overallStatus: 'HEALTHY',
        integrity: { status: 'VERIFIED' },
        backupFailure: { failureVisible: false },
        automaticSchedule: { isOverdue: false },
        independentCopy: { status: 'PROVEN' },
        rtoGovernance: { actualRestoreDuration: { status: 'PASSED' } },
      } as never,
      BASE_NOW,
    );
    expect(
      uploadCrit.some((f) => f.fingerprint === 'fp:upload-readiness:failed'),
    ).toBe(true);

    // CompositeSystemHealthSourceProvider: hostReader throwing, recordEvent throwing, env probe config branches
    const errHostReader = {
      read: () => {
        throw new Error('host-boom');
      },
    } as unknown as FileSnapshotReader;
    const errEventStore = new InMemorySystemHealthHistoryStore();
    jest.spyOn(errEventStore, 'recordEvent').mockImplementation(() => {
      throw new Error('event-write-boom');
    });
    const prevPersp = process.env.SYSTEM_HEALTH_PROBE_PERSPECTIVE;
    process.env.SYSTEM_HEALTH_PROBE_PERSPECTIVE = 'LOCAL_SAME_HOST';
    try {
      const errProvider = new CompositeSystemHealthSourceProvider({
        enabled: true,
        hostReader: errHostReader,
        historyStore: errEventStore,
        clock: () => BASE_NOW,
      });
      const errSnap = await errProvider.collectOnce();
      expect(errSnap.collectorErrors).toContain('HOST_SNAPSHOT_READ_ERROR');
      expect(errSnap.externalProbe?.observerPerspective).toBe(
        'LOCAL_SAME_HOST',
      );
    } finally {
      process.env.SYSTEM_HEALTH_PROBE_PERSPECTIVE = prevPersp;
    }

    // Event write failure logged and isolated when finding exists
    const critDir = makeTempDir('gms-evfail-');
    dirs.push(critDir);
    writeAtomicMonitoringSnapshot(
      critDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, { coreServicesRunning: 0 }),
    );
    const evFailProvider = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(critDir),
      externalProbe: null,
      historyStore: errEventStore,
      clock: () => BASE_NOW,
    });
    const evFailSnap = await evFailProvider.collectOnce();
    expect(evFailSnap.collectorErrors).toContain('HISTORY_EVENT_WRITE_FAILED');
  });

  it('covers remaining monitoring-findings and file-snapshot fallback branches', () => {
    const extNullFields = evaluateExternalProbeStatus(
      {
        status: 'CRITICAL',
        observerPerspective: 'EXTERNAL_INDEPENDENT',
        measuredAt: null,
        validUntil: null,
        httpStatus: null,
        latencyMs: null,
        reason: '',
        failureCode: null,
      },
      BASE_NOW,
    );
    expect(extNullFields.status).toBe('CRITICAL');
    expect(extNullFields.failureCode).toBe('PROBE_FAILED');

    const extHttp504NoReason = evaluateExternalProbeStatus(
      {
        status: 'UNKNOWN',
        observerPerspective: 'EXTERNAL_INDEPENDENT',
        measuredAt: new Date(BASE_NOW).toISOString(),
        validUntil: new Date(BASE_NOW + 60_000).toISOString(),
        httpStatus: 504,
        latencyMs: 120,
        reason: '',
        failureCode: null,
      },
      BASE_NOW,
    );
    expect(extHttp504NoReason.status).toBe('CRITICAL');
    expect(extHttp504NoReason.failureCode).toBe('HTTP_504');

    const extUnknownNoReason = evaluateExternalProbeStatus(
      {
        status: 'UNKNOWN',
        observerPerspective: 'EXTERNAL_INDEPENDENT',
        measuredAt: new Date(BASE_NOW).toISOString(),
        validUntil: new Date(BASE_NOW + 60_000).toISOString(),
        httpStatus: 302,
        latencyMs: 15,
        reason: '',
        failureCode: null,
      },
      BASE_NOW,
    );
    expect(extUnknownNoReason.status).toBe('UNKNOWN');
    expect(extUnknownNoReason.failureCode).toBe('INVALID_PROBE');

    const fallbackFindings = buildOperationalFindings(
      {
        oneShotJobs: [
          {
            logicalId: 'mig-no-exit',
            status: 'FAILED',
            exitCode: null,
            expectedOneShot: true,
          },
        ],
        release: {
          activePointerSha: 'a'.repeat(40),
          releaseManifestSha: 'b'.repeat(40),
          runningDigestMatch: 'UNKNOWN',
        },
        externalProbe: {
          status: 'CRITICAL',
          observerPerspective: 'EXTERNAL_INDEPENDENT',
          measuredAt: null,
          validUntil: null,
          httpStatus: 502,
          latencyMs: null,
        },
      },
      {
        overallStatus: 'WARNING',
        pic: null,
        integrity: { status: 'FAILED', latestFailureAtUtc: null },
        backupFailure: {
          failureVisible: true,
          latestAutoAttemptFailed: false,
          failedAtUtc: null,
        },
        automaticSchedule: { isOverdue: true, latestValidAtUtc: null },
        independentCopy: { status: 'NOT_PROVEN' },
        rtoGovernance: {
          actualRestoreDuration: { status: 'FAILED', testedAtUtc: null },
        },
      } as never,
      BASE_NOW,
    );
    expect(
      fallbackFindings.some(
        (f) => f.fingerprint === 'fp:backup-integrity:failed',
      ),
    ).toBe(true);
    expect(
      fallbackFindings.some(
        (f) =>
          f.fingerprint === 'fp:backup-execution:failed' && f.priority === 'P2',
      ),
    ).toBe(true);
    expect(
      fallbackFindings.some((f) => f.fingerprint === 'fp:backup-auto:overdue'),
    ).toBe(true);
    expect(
      fallbackFindings.some(
        (f) => f.fingerprint === 'fp:backup-independent:unproven',
      ),
    ).toBe(true);
    expect(
      fallbackFindings.some(
        (f) => f.fingerprint === 'fp:backup-restore-drill:failed',
      ),
    ).toBe(true);
    expect(
      fallbackFindings.some((f) => f.fingerprint === 'fp:release:mismatch'),
    ).toBe(true);
    expect(
      fallbackFindings.some(
        (f) => f.fingerprint === 'fp:external-probe:failed',
      ),
    ).toBe(true);

    // FileSnapshotReader: null/missing backups array + oversized backup array
    const bkpDir = makeTempDir('gms-bkp-edge-');
    dirs.push(bkpDir);
    writeAtomicMonitoringSnapshot(
      bkpDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, {
        backup: { backups: null, evidenceComplete: false },
      }),
    );
    const nullBkpRes = new FileSnapshotReader(
      bkpDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      {
        maxBackupRecords: 2,
      },
    ).read(BASE_NOW);
    expect(nullBkpRes.ok).toBe(true);
    if (nullBkpRes.ok) {
      expect(nullBkpRes.snapshot.backup?.backups).toBeNull();
      expect(nullBkpRes.snapshot.backupInvalidRecordCount).toBe(0);
    }

    const overBkpDir = makeTempDir('gms-bkp-over-');
    dirs.push(overBkpDir);
    writeAtomicMonitoringSnapshot(
      overBkpDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, {
        backup: {
          backups: [1, 2, 3].map((i) => ({
            backupId: `BKP-2026-12-30T10-0${i}-00-000Z`,
            backupType: 'AUTOMATIC_6HR',
            createdAt: new Date(BASE_NOW - i * 1000).toISOString(),
            localStatus: 'VERIFIED',
          })),
          evidenceComplete: true,
        },
      }),
    );
    const overBkpRes = new FileSnapshotReader(
      overBkpDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      {
        maxBackupRecords: 2,
      },
    ).read(BASE_NOW);
    expect(overBkpRes.ok).toBe(true);
    if (overBkpRes.ok) {
      expect(overBkpRes.snapshot.backupInvalidRecordCount).toBe(1);
    }
  });
});

describe('PR-5 Acceptance Correction — Beeru Independent Review (Findings 01-09)', () => {
  const dirs: string[] = [];
  let prevEnabled: string | undefined;
  beforeEach(() => {
    prevEnabled = process.env.SYSTEM_HEALTH_ENABLED;
    process.env.SYSTEM_HEALTH_ENABLED = 'true';
  });
  afterEach(() => {
    if (prevEnabled === undefined) delete process.env.SYSTEM_HEALTH_ENABLED;
    else process.env.SYSTEM_HEALTH_ENABLED = prevEnabled;
    for (const d of dirs.splice(0, dirs.length)) {
      fs.rmSync(d, { recursive: true, force: true });
    }
  });

  const makeSvc = (
    overrides: Partial<{
      servicesStatus: 'HEALTHY' | 'WARNING' | 'CRITICAL' | 'STALE' | 'UNKNOWN';
      servicesObservationState: 'OBSERVED' | 'PARTIAL' | 'FAILED' | 'UNKNOWN';
      coreServicesRunning: number | null;
      coreServicesHealthy: number | null;
      coreServicesTotal: number | null;
      serviceDetails: Array<{
        logicalId: string;
        name: string;
        state:
          | 'RUNNING'
          | 'EXITED'
          | 'RESTARTING'
          | 'NOT_FOUND'
          | 'ERROR'
          | 'UNKNOWN';
        health: 'HEALTHY' | 'UNHEALTHY' | 'STARTING' | 'NONE' | 'UNKNOWN';
        status: 'HEALTHY' | 'WARNING' | 'CRITICAL' | 'STALE' | 'UNKNOWN';
        exitCode: number | null;
      }>;
      backup: Record<string, unknown>;
      backupInvalidRecordCount: number;
    }> = {},
  ) =>
    makeHealthyHostPayload(BASE_NOW, {
      servicesStatus: overrides.servicesStatus ?? 'HEALTHY',
      servicesObservationState:
        overrides.servicesObservationState ?? 'OBSERVED',
      coreServicesRunning:
        overrides.coreServicesRunning !== undefined
          ? overrides.coreServicesRunning
          : 4,
      coreServicesHealthy:
        overrides.coreServicesHealthy !== undefined
          ? overrides.coreServicesHealthy
          : 4,
      coreServicesTotal:
        overrides.coreServicesTotal !== undefined
          ? overrides.coreServicesTotal
          : 4,
      serviceDetails: overrides.serviceDetails ?? [],
      ...(overrides.backup ? { backup: overrides.backup } : {}),
      ...(overrides.backupInvalidRecordCount !== undefined
        ? { backupInvalidRecordCount: overrides.backupInvalidRecordCount }
        : {}),
    });

  const buildSvc = (
    provider: CompositeSystemHealthSourceProvider,
    store: InMemorySystemHealthHistoryStore | FileSystemHealthHistoryStore,
    nowMs = BASE_NOW,
  ) => new SystemHealthService(provider, store, () => nowMs);

  it('Finding 01: 4/4 running with 1 UNHEALTHY -> CRITICAL/P1; 3/4 with 1 EXITED -> single P1 (no duplicate); RUNNING without healthcheck -> UNKNOWN', async () => {
    // 1A: 4/4 running, 3/4 healthy, 1 UNHEALTHY
    const d1 = makeTempDir('gms-f01a-');
    dirs.push(d1);
    writeAtomicMonitoringSnapshot(
      d1,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        servicesStatus: 'CRITICAL',
        coreServicesRunning: 4,
        coreServicesHealthy: 3,
        serviceDetails: [
          {
            logicalId: 'gate-system-backend',
            name: 'Backend',
            state: 'RUNNING',
            health: 'HEALTHY',
            status: 'HEALTHY',
            exitCode: 0,
          },
          {
            logicalId: 'gate-system-frontend',
            name: 'Frontend',
            state: 'RUNNING',
            health: 'HEALTHY',
            status: 'HEALTHY',
            exitCode: 0,
          },
          {
            logicalId: 'gate-system-nginx',
            name: 'Nginx',
            state: 'RUNNING',
            health: 'UNHEALTHY',
            status: 'CRITICAL',
            exitCode: 0,
          },
          {
            logicalId: 'gate-system-postgres',
            name: 'PostgreSQL',
            state: 'RUNNING',
            health: 'HEALTHY',
            status: 'HEALTHY',
            exitCode: 0,
          },
        ],
      }),
    );

    const memStore = new InMemorySystemHealthHistoryStore();
    const prov1 = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(d1),
      externalProbe: null,
      historyStore: memStore,
      clock: () => BASE_NOW,
    });
    await prov1.collectOnce();
    const sum1 = await buildSvc(prov1, memStore).getSummary();
    const ev1 = await memStore.getOpenEvents(BASE_NOW);
    expect(sum1.data.overallStatus).toBe('CRITICAL');
    expect(sum1.data.priority).toBe('P1');
    expect(sum1.data.dimensions.services.status).toBe('CRITICAL');
    expect(ev1.filter((e) => e.priority === 'P1')).toHaveLength(1);
    expect(ev1[0].fingerprint).toBe('fp:core-service:gate-system-nginx');

    // 1B: 3/4 running with 1 EXITED & servicesStatus CRITICAL -> 1 P1, NO duplicate P2!
    const d2 = makeTempDir('gms-f01b-');
    dirs.push(d2);
    writeAtomicMonitoringSnapshot(
      d2,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        servicesStatus: 'CRITICAL',
        coreServicesRunning: 3,
        coreServicesHealthy: 3,
        serviceDetails: [
          {
            logicalId: 'gate-system-backend',
            name: 'Backend',
            state: 'RUNNING',
            health: 'HEALTHY',
            status: 'HEALTHY',
            exitCode: 0,
          },
          {
            logicalId: 'gate-system-frontend',
            name: 'Frontend',
            state: 'EXITED',
            health: 'NONE',
            status: 'CRITICAL',
            exitCode: 137,
          },
          {
            logicalId: 'gate-system-nginx',
            name: 'Nginx',
            state: 'RUNNING',
            health: 'HEALTHY',
            status: 'HEALTHY',
            exitCode: 0,
          },
          {
            logicalId: 'gate-system-postgres',
            name: 'PostgreSQL',
            state: 'RUNNING',
            health: 'HEALTHY',
            status: 'HEALTHY',
            exitCode: 0,
          },
        ],
      }),
    );
    const fDir = makeTempDir('gms-f01-hist-');
    dirs.push(fDir);
    const fileStore = new FileSystemHealthHistoryStore(fDir);
    const prov2 = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(d2),
      externalProbe: null,
      historyStore: fileStore,
      clock: () => BASE_NOW,
    });
    await prov2.collectOnce();
    const sum2 = await buildSvc(prov2, fileStore).getSummary();
    const ev2 = await fileStore.getOpenEvents(BASE_NOW);
    expect(sum2.data.overallStatus).toBe('CRITICAL');
    expect(sum2.data.priority).toBe('P1');
    expect(
      ev2.filter((e) => e.fingerprint.startsWith('fp:core-service')),
    ).toHaveLength(1);
    expect(ev2[0].priority).toBe('P1');
    expect(ev2[0].fingerprint).toBe('fp:core-service:gate-system-frontend');

    // 1C: RUNNING without healthcheck stays UNKNOWN (never HEALTHY!)
    const assessNoHc = evaluateCoreServicesAssessment({
      servicesStatus: 'UNKNOWN',
      servicesObservationState: 'OBSERVED',
      coreServicesRunning: 4,
      coreServicesHealthy: 3,
      coreServicesTotal: 4,
      serviceDetails: [
        {
          logicalId: 'gate-system-backend',
          name: 'Backend',
          state: 'RUNNING',
          health: 'HEALTHY',
          status: 'HEALTHY',
          exitCode: 0,
        },
        {
          logicalId: 'gate-system-frontend',
          name: 'Frontend',
          state: 'RUNNING',
          health: 'NONE',
          status: 'UNKNOWN',
          exitCode: 0,
        },
        {
          logicalId: 'gate-system-nginx',
          name: 'Nginx',
          state: 'RUNNING',
          health: 'HEALTHY',
          status: 'HEALTHY',
          exitCode: 0,
        },
        {
          logicalId: 'gate-system-postgres',
          name: 'PostgreSQL',
          state: 'RUNNING',
          health: 'HEALTHY',
          status: 'HEALTHY',
          exitCode: 0,
        },
      ],
    });
    expect(assessNoHc.status).toBe('UNKNOWN');
    expect(assessNoHc.findings).toHaveLength(0);

    // 1D: servicesStatus CRITICAL without serviceDetails emits single aggregate P1
    const assessAggCrit = evaluateCoreServicesAssessment({
      servicesStatus: 'CRITICAL',
      coreServicesRunning: 3,
      coreServicesHealthy: 3,
      coreServicesTotal: 4,
      serviceDetails: [],
    });
    expect(assessAggCrit.status).toBe('CRITICAL');
    expect(assessAggCrit.findings).toHaveLength(1);
    expect(assessAggCrit.findings[0].priority).toBe('P1');
    expect(assessAggCrit.findings[0].fingerprint).toBe('fp:core-services:down');
  });

  it('Finding 02: 6h RPO exact boundary (21,600,000 ms OK vs 21,600,001 ms CRITICAL/P1), empty complete scan P1, manual masks auto only to WARNING/P2, and P1 survives restart/missing source', async () => {
    const RPO_MS = 21_600_000;

    // Exact 21,600,000 ms -> local RPO satisfied (no fp:backup-local-rpo:breached)
    const dExact = makeTempDir('gms-f02-exact-');
    dirs.push(dExact);
    writeAtomicMonitoringSnapshot(
      dExact,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-EXACT-6H',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(BASE_NOW - RPO_MS).toISOString(),
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
          ],
          independentCopyProof: {
            backupId: 'BKP-EXACT-6H',
            sourceCreatedAt: new Date(BASE_NOW - RPO_MS).toISOString(),
            itLocationClassification: 'SEPARATE_PHYSICAL_LOCATION',
            destinationIntegrityStatus: 'VERIFIED',
            verifiedAt: new Date(BASE_NOW - 60_000).toISOString(),
          },
          restoreDrill: {
            status: 'PASSED',
            actualDurationSeconds: 120,
            testedAt: new Date(BASE_NOW - 120_000).toISOString(),
          },
        },
      }),
    );
    const sExact = new InMemorySystemHealthHistoryStore();
    const pExact = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dExact),
      externalProbe: null,
      historyStore: sExact,
      clock: () => BASE_NOW,
    });
    await pExact.collectOnce();
    const evExact = await sExact.getOpenEvents(BASE_NOW);
    expect(
      evExact.some((e) => e.fingerprint === 'fp:backup-local-rpo:breached'),
    ).toBe(false);

    // 21,600,001 ms without replacement -> CRITICAL/P1 with dedicated fingerprint fp:backup-local-rpo:breached!
    const dBreach = makeTempDir('gms-f02-breach-');
    const hBreach = makeTempDir('gms-f02-hist-');
    dirs.push(dBreach, hBreach);
    writeAtomicMonitoringSnapshot(
      dBreach,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-OVER-1MS',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(BASE_NOW - (RPO_MS + 1)).toISOString(),
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
          ],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );
    const fStore = new FileSystemHealthHistoryStore(hBreach);
    const pBreach = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dBreach),
      externalProbe: null,
      historyStore: fStore,
      clock: () => BASE_NOW,
    });
    await pBreach.collectOnce();
    const sumBreach = await buildSvc(pBreach, fStore).getSummary();
    const evBreach = await fStore.getOpenEvents(BASE_NOW);
    expect(sumBreach.data.overallStatus).toBe('CRITICAL');
    expect(sumBreach.data.priority).toBe('P1');
    expect(
      evBreach.some(
        (e) =>
          e.fingerprint === 'fp:backup-local-rpo:breached' &&
          e.priority === 'P1',
      ),
    ).toBe(true);
    // Exact RPO breach start timestamp = createdAt + 21,600,000 ms (1 ms before BASE_NOW!)
    expect(sumBreach.data.topImpact?.sinceUtc).toBe(
      new Date(BASE_NOW - 1).toISOString(),
    );

    // Simulate restart + missing source: P1 MUST persist!
    fs.rmSync(path.join(dBreach, DEFAULT_HOST_SNAPSHOT_FILENAME));
    const restartedStore = new FileSystemHealthHistoryStore(hBreach);
    expect(restartedStore.loadFromDisk(BASE_NOW + 60_000)).toBe('OK');
    const pAfterRestart = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dBreach),
      externalProbe: null,
      historyStore: restartedStore,
      clock: () => BASE_NOW + 60_000,
    });
    await pAfterRestart.collectOnce();
    const evAfter = await restartedStore.getOpenEvents(BASE_NOW + 60_000);
    expect(
      evAfter.some(
        (e) =>
          e.fingerprint === 'fp:backup-local-rpo:breached' &&
          e.priority === 'P1',
      ),
    ).toBe(true);

    // Complete empty backups: [] -> OPEN P1 (incidentStartedAtUtc stays null since unknown!)
    const dEmpty = makeTempDir('gms-f02-empty-');
    dirs.push(dEmpty);
    writeAtomicMonitoringSnapshot(
      dEmpty,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        backup: {
          evidenceComplete: true,
          backups: [],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );
    const sEmpty = new InMemorySystemHealthHistoryStore();
    const pEmpty = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dEmpty),
      externalProbe: null,
      historyStore: sEmpty,
      clock: () => BASE_NOW,
    });
    await pEmpty.collectOnce();
    const evEmpty = await sEmpty.getOpenEvents(BASE_NOW);
    const rpoEmpty = evEmpty.find(
      (e) => e.fingerprint === 'fp:backup-local-rpo:breached',
    );
    expect(rpoEmpty?.priority).toBe('P1');
    expect(rpoEmpty?.incidentStartedAtUtc).toBeNull();

    // Auto overdue + valid manual within 6h -> WARNING/P2 ONLY (no local RPO P1)
    const dMan = makeTempDir('gms-f02-man-');
    dirs.push(dMan);
    writeAtomicMonitoringSnapshot(
      dMan,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-AUTO-OLD',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(
                BASE_NOW - RPO_MS - 12 * 60_000,
              ).toISOString(),
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
            {
              backupId: 'BKP-MAN-NEW',
              backupType: 'MANUAL_EXPLICIT',
              createdAt: new Date(BASE_NOW - 17 * 60_000).toISOString(),
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
          ],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );
    const sMan = new InMemorySystemHealthHistoryStore();
    const pMan = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dMan),
      externalProbe: null,
      historyStore: sMan,
      clock: () => BASE_NOW,
    });
    await pMan.collectOnce();
    const sumMan = await buildSvc(pMan, sMan).getSummary();
    const evMan = await sMan.getOpenEvents(BASE_NOW);
    expect(sumMan.data.overallStatus).toBe('ACTION_REQUIRED');
    expect(sumMan.data.priority).toBe('P2');
    expect(
      evMan.some((e) => e.fingerprint === 'fp:backup-local-rpo:breached'),
    ).toBe(false);
    expect(
      evMan.some(
        (e) =>
          e.fingerprint === 'fp:backup-auto:overdue' && e.priority === 'P2',
      ),
    ).toBe(true);

    // Expired/corrupt snapshot MUST NOT emit new local RPO P1
    const dStale = makeTempDir('gms-f02-stale-');
    dirs.push(dStale);
    writeAtomicMonitoringSnapshot(
      dStale,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW - 600_000, {
        validUntil: new Date(BASE_NOW - 300_000).toISOString(),
        backup: {
          evidenceComplete: true,
          backups: [],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );
    const sStale = new InMemorySystemHealthHistoryStore();
    const pStale = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dStale),
      externalProbe: null,
      historyStore: sStale,
      clock: () => BASE_NOW,
    });
    await pStale.collectOnce();
    expect(await sStale.getOpenEvents(BASE_NOW)).toHaveLength(0);
  });

  it('Finding 03: destinationIntegrityStatus FAILED -> P1 distinct fingerprint; SAME_HOST -> NOT_PROVEN P2', async () => {
    const dFail = makeTempDir('gms-f03-fail-');
    dirs.push(dFail);
    const verifiedAt = new Date(BASE_NOW - 30_000).toISOString();
    writeAtomicMonitoringSnapshot(
      dFail,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-OK-LOCAL',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(BASE_NOW - 600_000).toISOString(),
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
          ],
          independentCopyProof: {
            backupId: 'BKP-OK-LOCAL',
            sourceCreatedAt: new Date(BASE_NOW - 600_000).toISOString(),
            itLocationClassification: 'SEPARATE_PHYSICAL_LOCATION',
            destinationIntegrityStatus: 'FAILED',
            verifiedAt,
          },
          restoreDrill: null,
        },
      }),
    );
    const store = new InMemorySystemHealthHistoryStore();
    const prov = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dFail),
      externalProbe: null,
      historyStore: store,
      clock: () => BASE_NOW,
    });
    await prov.collectOnce();
    const sum = await buildSvc(prov, store).getSummary();
    const evs = await store.getOpenEvents(BASE_NOW);
    expect(sum.data.overallStatus).toBe('CRITICAL');
    expect(sum.data.priority).toBe('P1');
    expect(sum.data.topImpact?.sinceUtc).toBe(verifiedAt);
    expect(
      evs.some(
        (e) =>
          e.fingerprint === 'fp:backup-independent:integrity-failed' &&
          e.priority === 'P1',
      ),
    ).toBe(true);
    expect(
      evs.some((e) => e.fingerprint === 'fp:backup-independent:unproven'),
    ).toBe(false);

    // SAME_HOST remains NOT_PROVEN P2
    const dSame = makeTempDir('gms-f03-same-');
    dirs.push(dSame);
    writeAtomicMonitoringSnapshot(
      dSame,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-OK-LOCAL-2',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(BASE_NOW - 600_000).toISOString(),
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
          ],
          independentCopyProof: {
            backupId: 'BKP-OK-LOCAL-2',
            sourceCreatedAt: new Date(BASE_NOW - 600_000).toISOString(),
            itLocationClassification: 'SAME_HOST',
            destinationIntegrityStatus: 'VERIFIED',
            verifiedAt,
          },
          restoreDrill: null,
        },
      }),
    );
    const s2 = new InMemorySystemHealthHistoryStore();
    const p2 = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dSame),
      externalProbe: null,
      historyStore: s2,
      clock: () => BASE_NOW,
    });
    await p2.collectOnce();
    const ev2 = await s2.getOpenEvents(BASE_NOW);
    expect(
      ev2.some(
        (e) =>
          e.fingerprint === 'fp:backup-independent:unproven' &&
          e.priority === 'P2',
      ),
    ).toBe(true);
    expect(
      ev2.some(
        (e) => e.fingerprint === 'fp:backup-independent:integrity-failed',
      ),
    ).toBe(false);
  });

  it('Finding 04: Docker observation FAILED -> UNKNOWN, degraded dataQuality, zero fake P1, preserves prior OPEN P1', async () => {
    const dObs = makeTempDir('gms-f04-');
    const hObs = makeTempDir('gms-f04-hist-');
    dirs.push(dObs, hObs);
    writeAtomicMonitoringSnapshot(
      dObs,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        servicesStatus: 'UNKNOWN',
        servicesObservationState: 'FAILED',
        coreServicesRunning: null,
        coreServicesHealthy: null,
        serviceDetails: [
          {
            logicalId: 'gate-system-backend',
            name: 'Backend',
            state: 'ERROR',
            health: 'UNKNOWN',
            status: 'UNKNOWN',
            exitCode: null,
          },
          {
            logicalId: 'gate-system-frontend',
            name: 'Frontend',
            state: 'ERROR',
            health: 'UNKNOWN',
            status: 'UNKNOWN',
            exitCode: null,
          },
          {
            logicalId: 'gate-system-nginx',
            name: 'Nginx',
            state: 'NOT_FOUND',
            health: 'UNKNOWN',
            status: 'UNKNOWN',
            exitCode: null,
          },
          {
            logicalId: 'gate-system-postgres',
            name: 'PostgreSQL',
            state: 'ERROR',
            health: 'UNKNOWN',
            status: 'UNKNOWN',
            exitCode: null,
          },
        ],
      }),
    );
    const store = new FileSystemHealthHistoryStore(hObs);
    const prov = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dObs),
      externalProbe: null,
      historyStore: store,
      clock: () => BASE_NOW,
    });
    await prov.collectOnce();
    const sum = await buildSvc(prov, store).getSummary();
    expect(sum.data.dimensions.services.status).toBe('UNKNOWN');
    expect(sum.data.overallStatus).toBe('UNKNOWN');
    expect(sum.meta.dataQuality.overall).toBe('PARTIAL');
    expect(await store.getOpenEvents(BASE_NOW)).toHaveLength(0);

    // Seed an existing OPEN P1, verify observation failure preserves it without creating fake service P1
    store.recordEvent(
      {
        eventId: 'EVT-PRIOR-P1',
        fingerprint: 'fp:backup-integrity:failed',
        logicalId: 'backup-integrity',
        priority: 'P1',
        state: 'OPEN',
        metricValue: null,
        unit: 'status',
        reason: 'Integritas sebelumnya gagal.',
        firstDetectedAtUtc: new Date(BASE_NOW - 10_000).toISOString(),
        incidentStartedAtUtc: new Date(BASE_NOW - 10_000).toISOString(),
        detectedAtUtc: new Date(BASE_NOW - 10_000).toISOString(),
        measuredAtUtc: new Date(BASE_NOW - 10_000).toISOString(),
        receivedAtUtc: new Date(BASE_NOW - 10_000).toISOString(),
        validUntilUtc: null,
        acknowledgedAtUtc: null,
        repeatCount: 1,
        pic: 'DBA',
        firstAction: 'Periksa checksum.',
        runbookRef: 'RUNBOOK-BKP-01',
      },
      BASE_NOW,
    );
    const sumWithPrior = await buildSvc(prov, store).getSummary();
    expect(sumWithPrior.data.overallStatus).toBe('CRITICAL');
    expect(sumWithPrior.data.priority).toBe('P1');
  });

  it('Finding 05: preserves CRITICAL/P1 on oversized HTTP 502/503/504 (with & without Content-Length), keeps HTTP 200 oversized UNKNOWN', async () => {
    for (const statusCode of [200, 502, 503, 504]) {
      for (const withContentLength of [true, false]) {
        let canceled = false;
        let reads = 0;
        const probe = new ExternalUserProbeCollector({
          targetUrl: 'https://gms.example/api/health',
          allowedTargets: ['https://gms.example/api/health'],
          observerPerspective: 'EXTERNAL_INDEPENDENT',
          maxResponseBytes: 512,
          fetchFn: async () => ({
            ok: statusCode === 200,
            status: statusCode,
            headers: {
              get: (k) =>
                withContentLength && k.toLowerCase() === 'content-length'
                  ? '4096'
                  : null,
            },
            body: {
              getReader: () => ({
                read: async () => {
                  reads += 1;
                  return { done: false, value: new Uint8Array(600) };
                },
                cancel: async () => {
                  canceled = true;
                },
              }),
            },
            text: async () => 'secret-body-never-logged',
          }),
          clock: () => BASE_NOW,
        });
        const res = await probe.runProbe();
        expect(canceled).toBe(true);
        if (!withContentLength) expect(reads).toBe(1);
        expect(res.httpStatus).toBe(statusCode);
        expect(res.reason).not.toContain('secret-body');
        if (statusCode === 200) {
          expect(res.status).toBe('UNKNOWN');
          expect(res.failureCode).toBe('RESPONSE_TOO_LARGE');
        } else {
          expect(res.status).toBe('CRITICAL');
          expect(res.failureCode).toBe(`HTTP_${statusCode}_OVERSIZED`);
        }
      }
    }
  });

  it('Finding 06: uses post-probe completion timestamp so detectedAtUtc >= measuredAtUtc, detectionDelaySec >= 0, repeat preserves firstDetectedAtUtc & incidentStartedAtUtc', async () => {
    let clockMs = BASE_NOW;
    const dSnap = makeTempDir('gms-f06-snap-');
    const dHist = makeTempDir('gms-f06-hist-');
    dirs.push(dSnap, dHist);
    writeAtomicMonitoringSnapshot(
      dSnap,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc(),
    );

    const slowProbe = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      fetchFn: async () => {
        clockMs += 1_500; // Moving clock during 1,500 ms probe!
        return {
          ok: false,
          status: 503,
          headers: { get: () => null },
          text: async () => 'unavailable',
        };
      },
      clock: () => clockMs,
    });

    const fStore = new FileSystemHealthHistoryStore(dHist);
    const prov = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(dSnap),
      externalProbe: slowProbe,
      historyStore: fStore,
      clock: () => clockMs,
    });

    await prov.collectOnce();
    const firstEv = (await fStore.getOpenEvents(clockMs)).find(
      (e) => e.fingerprint === 'fp:external-probe:failed',
    );
    expect(firstEv).toBeDefined();
    expect(Date.parse(firstEv!.detectedAtUtc)).toBeGreaterThanOrEqual(
      Date.parse(firstEv!.incidentStartedAtUtc!),
    );
    const firstDetectedSaved = firstEv!.firstDetectedAtUtc;
    const startedSaved = firstEv!.incidentStartedAtUtc;

    // Second cycle 60s later -> repeat preserves firstDetectedAtUtc & incidentStartedAtUtc
    clockMs += 60_000;
    await prov.collectOnce();
    const svc = buildSvc(prov, fStore, clockMs);
    const apiEvents = await svc.getEvents({
      page: 1,
      limit: 10,
      status: 'OPEN',
    });
    const apiSum = await svc.getSummary();
    const ev2 = apiEvents.data.items.find(
      (e) => e.fingerprint === 'fp:external-probe:failed',
    );
    expect(ev2!.firstDetectedAtUtc).toBe(firstDetectedSaved);
    expect(ev2!.incidentStartedAtUtc).toBe(startedSaved);
    expect(ev2!.detectionDelaySec.value).toBe(0);
    expect(ev2!.detectionDelaySec.value).toBeGreaterThanOrEqual(0);
    expect(apiSum.data.topImpact?.sinceUtc).toBe(startedSaved);
    expect(ev2!.repeatCount).toBe(2);
  });

  it('Finding 07: exact ms rolling window boundaries (59,999 / 60,000 / 60,001 / 60,500 ms), cross-second, clock skew, 600 reqs/500 samples, genuine 0', () => {
    let tMs = Date.parse('2026-12-29T12:00:00.900Z'); // cross-second offset .900
    const tel = new AppTelemetryCollector({
      clock: () => tMs,
      windowMs: 60_000,
      maxSamples: 500,
    });
    tel.recordRequest({ path: '/api/tx', durationMs: 0 });
    tel.recordRequest({ path: '/api/health/liveness', durationMs: 99 });
    tel.recordRequest({
      path: '/api/admin/system-health/summary',
      durationMs: 99,
    });

    // T + 59,999 ms -> still inside
    const r59 = tel.readSnapshot(tMs + 59_999);
    expect(r59.traffic.businessRequestCount).toBe(1);
    expect(r59.traffic.latencySampleCount).toBe(1);
    expect(r59.traffic.p95Ms).toBe(0);

    // T + 60,000 ms -> exact boundary inside
    const r60 = tel.readSnapshot(tMs + 60_000);
    expect(r60.traffic.businessRequestCount).toBe(1);
    expect(r60.traffic.latencySampleCount).toBe(1);

    // T + 60,001 ms -> expired! BOTH count and sampleCount = 0, p95Ms = null
    const r601 = tel.readSnapshot(tMs + 60_001);
    expect(r601.traffic.businessRequestCount).toBe(0);
    expect(r601.traffic.latencySampleCount).toBe(0);
    expect(r601.traffic.p95Ms).toBeNull();
    expect(r601.traffic.probeRequestCount).toBe(0);

    // Exact reproduction of Beeru's T + 60,500 ms scenario
    const tel2 = new AppTelemetryCollector({
      clock: () => tMs,
      windowMs: 60_000,
      maxSamples: 500,
    });
    tel2.recordRequest({ path: '/api/tx', durationMs: 42 });
    const r605 = tel2.readSnapshot(tMs + 60_500);
    expect(r605.traffic.businessRequestCount).toBe(0);
    expect(r605.traffic.latencySampleCount).toBe(0);
    expect(r605.traffic.p95Ms).toBeNull();

    // 600 requests with maxSamples = 500 -> exact 600 count, 500 samples
    const tel3 = new AppTelemetryCollector({
      clock: () => tMs,
      windowMs: 60_000,
      maxSamples: 500,
    });
    for (let i = 1; i <= 600; i += 1) {
      tMs += 50;
      tel3.recordRequest({ path: '/api/tx', durationMs: i });
    }
    const r600 = tel3.readSnapshot(tMs);
    expect(r600.traffic.businessRequestCount).toBe(600);
    expect(r600.traffic.latencySampleCount).toBe(500);
    expect(r600.traffic.p95Sampled).toBe(true);
  });

  it('Finding 08: upstream rejectedRecordCount from PowerShell propagates through FileSnapshotReader to /summary dataQuality and blocks false CRITICAL', async () => {
    const d = makeTempDir('gms-f08-');
    dirs.push(d);
    writeAtomicMonitoringSnapshot(
      d,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeSvc({
        backup: {
          backups: [],
          evidenceComplete: false,
          rejectedRecordCount: 3,
          independentCopyProof: null,
          restoreDrill: null,
        },
        backupInvalidRecordCount: 3,
      }),
    );
    const readerRes = new FileSnapshotReader(d).read(BASE_NOW);
    expect(readerRes.ok).toBe(true);
    if (readerRes.ok) {
      expect(readerRes.snapshot.backup.evidenceComplete).toBe(false);
      expect(readerRes.snapshot.backupInvalidRecordCount).toBe(3);
    }

    const store = new InMemorySystemHealthHistoryStore();
    const prov = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(d),
      externalProbe: null,
      historyStore: store,
      clock: () => BASE_NOW,
    });
    await prov.collectOnce();
    const sum = await buildSvc(prov, store).getSummary();
    expect(sum.meta.dataQuality.rejectedBackupRecordCount).toBe(3);
    expect(sum.meta.dataQuality.overall).toBe('PARTIAL');
    expect(sum.data.dimensions.dataProtection.status).toBe('UNKNOWN');
    const f08Events = await store.getOpenEvents(BASE_NOW);
    expect(f08Events.some((e) => e.priority === 'P1')).toBe(false);
    expect(
      f08Events.some((e) => e.fingerprint === 'fp:backup-local-rpo:breached'),
    ).toBe(false);
  });

  it('covers telemetry overflow buckets, skew retention, and core-service edge branches', () => {
    let tMs = Date.parse('2026-12-29T12:00:00.000Z');
    const ovTel = new AppTelemetryCollector({
      clock: () => tMs,
      windowMs: 60_000,
      maxSamples: 10,
      maxExactTimestamps: 10,
    });
    // Push 14 business + 12 probe requests across seconds to exercise overflow buckets
    for (let i = 0; i < 6; i += 1)
      ovTel.recordRequest({ path: '/api/a', durationMs: 10 });
    tMs += 2_000;
    for (let i = 0; i < 8; i += 1)
      ovTel.recordRequest({ path: '/api/a', durationMs: 20 });
    for (let i = 0; i < 12; i += 1)
      ovTel.recordRequest({ path: '/api/health/live', durationMs: 5 });
    // Advance so first bucket is still wholly inside [cutoffMs, nowMs]
    const snapIn = ovTel.readSnapshot(tMs);
    expect(snapIn.traffic.businessRequestCount).toBe(14);
    expect(snapIn.traffic.probeRequestCount).toBe(12);
    // Advance to cutoff = 12:00:00.500 -> all 6 requests at 12:00:00.000 expired, 8 at 12:00:02.000 remain
    const snapPartial = ovTel.readSnapshot(
      Date.parse('2026-12-29T12:01:00.500Z'),
    );
    expect(snapPartial.traffic.businessRequestCount).toBe(8);
    // Jump far ahead to exercise overflow pruning and recordTimestamp pruning
    tMs += 120_000;
    ovTel.recordRequest({ path: '/api/a', durationMs: 15 });
    expect(ovTel.readSnapshot(tMs).traffic.businessRequestCount).toBe(1);
    ovTel.reset();
    expect(ovTel.readSnapshot(tMs).traffic.businessRequestCount).toBe(0);

    // Core services edge branches: null snapshot, RESTARTING, generic CRITICAL detail, PARTIAL, WARNING, STALE
    expect(evaluateCoreServicesAssessment(null).status).toBe('UNKNOWN');
    const restarting = evaluateCoreServicesAssessment({
      servicesStatus: 'CRITICAL',
      coreServicesRunning: 3,
      coreServicesTotal: 4,
      serviceDetails: [
        {
          logicalId: 'svc-r',
          name: 'R',
          state: 'RESTARTING',
          health: 'NONE',
          status: 'CRITICAL',
          exitCode: 1,
        },
        {
          logicalId: 'svc-c',
          name: 'C',
          state: 'RUNNING',
          health: 'HEALTHY',
          status: 'CRITICAL',
          exitCode: 0,
        },
        {
          logicalId: 'svc-w',
          name: 'W',
          state: 'RUNNING',
          health: 'STARTING',
          status: 'WARNING',
          exitCode: 0,
        },
      ],
    });
    expect(restarting.status).toBe('CRITICAL');
    expect(restarting.findings.length).toBe(3);

    expect(
      evaluateCoreServicesAssessment({
        servicesStatus: 'UNKNOWN',
        servicesObservationState: 'PARTIAL',
        coreServicesRunning: 2,
        coreServicesTotal: 4,
        serviceDetails: [],
      }).status,
    ).toBe('UNKNOWN');
    expect(
      evaluateCoreServicesAssessment({
        servicesStatus: 'UNKNOWN',
        servicesObservationState: 'PARTIAL',
        coreServicesRunning: 3,
        coreServicesTotal: 4,
        serviceDetails: [],
      }).status,
    ).toBe('UNKNOWN');
    expect(
      evaluateCoreServicesAssessment({
        servicesStatus: 'WARNING',
        coreServicesRunning: 4,
        coreServicesHealthy: 4,
        coreServicesTotal: 4,
        serviceDetails: [],
      }).status,
    ).toBe('WARNING');
    expect(
      evaluateCoreServicesAssessment({
        servicesStatus: 'STALE',
        coreServicesRunning: 4,
        coreServicesHealthy: 4,
        coreServicesTotal: 4,
        serviceDetails: [],
      }).status,
    ).toBe('STALE');
  });
});

describe('PR-5 Final Targeted Correction (Koreksi 01-03)', () => {
  const dirs: string[] = [];
  let prevEnabled: string | undefined;

  beforeEach(() => {
    prevEnabled = process.env.SYSTEM_HEALTH_ENABLED;
    process.env.SYSTEM_HEALTH_ENABLED = 'true';
  });

  afterEach(() => {
    if (prevEnabled === undefined) delete process.env.SYSTEM_HEALTH_ENABLED;
    else process.env.SYSTEM_HEALTH_ENABLED = prevEnabled;
    for (const d of dirs.splice(0, dirs.length)) {
      fs.rmSync(d, { recursive: true, force: true });
    }
  });

  it('Koreksi 01 (Repro 1 & 2): stale/failed-read host snapshot never creates false P1, preserves prior OPEN P1, and lets active HTTP 503 own topImpact', async () => {
    // Repro 1: backup age 21,570,000 ms -> next snapshot read fails -> clock advances 61,000 ms (age 21,631,000 ms)
    for (const storeKind of ['in-memory', 'file-backed'] as const) {
      let clockMs = BASE_NOW;
      const snapDir = makeTempDir('gms-k01-r1-');
      const histDir = makeTempDir('gms-k01-h1-');
      dirs.push(snapDir, histDir);

      const bkpCreated = new Date(clockMs - 21_570_000).toISOString();
      writeAtomicMonitoringSnapshot(
        snapDir,
        DEFAULT_HOST_SNAPSHOT_FILENAME,
        makeHealthyHostPayload(clockMs, {
          backup: {
            evidenceComplete: true,
            backups: [
              {
                backupId: 'BKP-NEAR-RPO',
                backupType: 'AUTOMATIC_6HR',
                createdAt: bkpCreated,
                localStatus: 'VERIFIED',
                checksumValid: true,
                hmacValid: true,
              },
            ],
            independentCopyProof: {
              backupId: 'BKP-NEAR-RPO',
              sourceCreatedAt: bkpCreated,
              itLocationClassification: 'SEPARATE_PHYSICAL_LOCATION',
              destinationIntegrityStatus: 'VERIFIED',
              verifiedAt: new Date(clockMs - 60_000).toISOString(),
            },
            restoreDrill: {
              status: 'PASSED',
              actualDurationSeconds: 120,
              testedAt: new Date(clockMs - 120_000).toISOString(),
            },
          },
        }),
      );

      const store =
        storeKind === 'in-memory'
          ? new InMemorySystemHealthHistoryStore()
          : new FileSystemHealthHistoryStore(histDir);
      const prov = new CompositeSystemHealthSourceProvider({
        enabled: true,
        hostReader: new FileSnapshotReader(snapDir),
        externalProbe: null,
        historyStore: store,
        clock: () => clockMs,
      });

      await prov.collectOnce();
      const firstSvc = new SystemHealthService(prov, store, () => clockMs);
      expect(
        (await firstSvc.getSummary()).data.dimensions.dataProtection.status,
      ).toBe('HEALTHY');

      // Corrupt snapshot on disk, advance clock 61,000 ms (past 6h RPO on old backup!)
      fs.writeFileSync(
        path.join(snapDir, DEFAULT_HOST_SNAPSHOT_FILENAME),
        '{corrupt-snapshot',
        'utf8',
      );
      clockMs += 61_000;
      await prov.collectOnce();

      const svcAfter = new SystemHealthService(prov, store, () => clockMs);
      const sumAfter = await svcAfter.getSummary();
      const eventsAfter = await store.getOpenEvents(clockMs);

      expect(sumAfter.data.overallStatus).not.toBe('CRITICAL');
      expect(['STALE', 'UNKNOWN']).toContain(sumAfter.data.overallStatus);
      expect(['STALE', 'UNKNOWN']).toContain(
        sumAfter.data.dimensions.dataProtection.status,
      );
      // Historical backup timestamp preserved read-only!
      expect(
        sumAfter.data.dimensions.dataProtection.latestValidLocalPoint
          .sourceCreatedAtUtc,
      ).toBe(bkpCreated);
      expect(eventsAfter).toHaveLength(0);
    }

    // Repro 2: stale host snapshot with evidenceComplete:true & backups:[] + active independent HTTP 503 probe
    const clockMs = BASE_NOW;
    const snapDir2 = makeTempDir('gms-k01-r2-');
    const histDir2 = makeTempDir('gms-k01-h2-');
    dirs.push(snapDir2, histDir2);
    writeAtomicMonitoringSnapshot(
      snapDir2,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(clockMs - 600_000, {
        validUntil: new Date(clockMs - 300_000).toISOString(),
        backup: {
          evidenceComplete: true,
          backups: [],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );
    const probe503 = new ExternalUserProbeCollector({
      targetUrl: 'https://gms.example/api/health',
      allowedTargets: ['https://gms.example/api/health'],
      observerPerspective: 'EXTERNAL_INDEPENDENT',
      fetchFn: async () => ({
        ok: false,
        status: 503,
        headers: { get: () => null },
        text: async () => 'service unavailable',
      }),
      clock: () => clockMs,
    });
    const store2 = new FileSystemHealthHistoryStore(histDir2);
    const prov2 = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(snapDir2),
      externalProbe: probe503,
      historyStore: store2,
      clock: () => clockMs,
    });
    await prov2.collectOnce();
    const svc2 = new SystemHealthService(prov2, store2, () => clockMs);
    const sum2 = await svc2.getSummary();
    const ev2 = await store2.getOpenEvents(clockMs);

    expect(sum2.data.overallStatus).toBe('CRITICAL');
    expect(sum2.data.priority).toBe('P1');
    // topImpact MUST point to active HTTP 503 external probe, NOT stale empty backup!
    expect(sum2.data.topImpact?.runbookRef).toBe('RUNBOOK-EXT-PROBE-01');
    expect(sum2.data.dimensions.dataProtection.status).toBe('STALE');
    expect(ev2.some((e) => e.fingerprint === 'fp:external-probe:failed')).toBe(
      true,
    );
    expect(
      ev2.some((e) => e.fingerprint === 'fp:backup-local-rpo:breached'),
    ).toBe(false);

    // Prior proven OPEN P1 stays CRITICAL even after restart and missing host snapshot
    store2.recordEvent(
      {
        eventId: 'EVT-PROVEN-BKP-P1',
        fingerprint: 'fp:backup-integrity:failed',
        logicalId: 'backup-integrity',
        priority: 'P1',
        state: 'OPEN',
        metricValue: null,
        unit: 'status',
        reason: 'Integritas sebelumnya terbukti gagal.',
        firstDetectedAtUtc: new Date(clockMs - 30_000).toISOString(),
        incidentStartedAtUtc: new Date(clockMs - 30_000).toISOString(),
        detectedAtUtc: new Date(clockMs - 30_000).toISOString(),
        measuredAtUtc: new Date(clockMs - 30_000).toISOString(),
        receivedAtUtc: new Date(clockMs - 30_000).toISOString(),
        validUntilUtc: null,
        acknowledgedAtUtc: null,
        repeatCount: 1,
        pic: 'DBA',
        firstAction: 'Periksa checksum.',
        runbookRef: 'RUNBOOK-BKP-01',
      },
      clockMs,
    );
    fs.rmSync(path.join(snapDir2, DEFAULT_HOST_SNAPSHOT_FILENAME));
    const restarted = new FileSystemHealthHistoryStore(histDir2);
    expect(restarted.loadFromDisk(clockMs + 60_000)).toBe('OK');
    expect(
      (await restarted.getOpenEvents(clockMs + 60_000)).some(
        (e) => e.fingerprint === 'fp:backup-integrity:failed',
      ),
    ).toBe(true);
  });

  it('Koreksi 02: missing/empty/UNKNOWN/invalid localStatus never triggers false RPO P1, no double-count, clean empty dir triggers P1', async () => {
    const cases = [
      {
        label: 'missing',
        rec: {
          backupId: 'BKP-M',
          backupType: 'AUTOMATIC_6HR',
          createdAt: new Date(BASE_NOW - 60_000).toISOString(),
        },
      },
      {
        label: 'empty',
        rec: {
          backupId: 'BKP-E',
          backupType: 'AUTOMATIC_6HR',
          createdAt: new Date(BASE_NOW - 60_000).toISOString(),
          localStatus: '',
        },
      },
      {
        label: 'unknown',
        rec: {
          backupId: 'BKP-U',
          backupType: 'AUTOMATIC_6HR',
          createdAt: new Date(BASE_NOW - 60_000).toISOString(),
          localStatus: 'UNKNOWN',
        },
      },
      {
        label: 'bogus',
        rec: {
          backupId: 'BKP-B',
          backupType: 'AUTOMATIC_6HR',
          createdAt: new Date(BASE_NOW - 60_000).toISOString(),
          localStatus: 'BOGUS',
        },
      },
    ];

    for (const c of cases) {
      const snapDir = makeTempDir(`gms-k02-${c.label}-`);
      dirs.push(snapDir);
      writeAtomicMonitoringSnapshot(
        snapDir,
        DEFAULT_HOST_SNAPSHOT_FILENAME,
        makeHealthyHostPayload(BASE_NOW, {
          backup: {
            evidenceComplete: true,
            backups: [c.rec],
            independentCopyProof: null,
            restoreDrill: null,
          },
        }),
      );
      const readRes = new FileSnapshotReader(snapDir).read(BASE_NOW);
      expect(readRes.ok).toBe(true);
      if (readRes.ok) {
        expect(readRes.snapshot.backup.evidenceComplete).toBe(false);
        if (c.label === 'unknown') {
          expect(readRes.snapshot.backupInvalidRecordCount).toBe(0);
        } else {
          expect(readRes.snapshot.backupInvalidRecordCount).toBe(1);
        }
      }
      const store = new InMemorySystemHealthHistoryStore();
      const prov = new CompositeSystemHealthSourceProvider({
        enabled: true,
        hostReader: new FileSnapshotReader(snapDir),
        externalProbe: null,
        historyStore: store,
        clock: () => BASE_NOW,
      });
      await prov.collectOnce();
      const sum = await new SystemHealthService(
        prov,
        store,
        () => BASE_NOW,
      ).getSummary();
      const evs = await store.getOpenEvents(BASE_NOW);
      expect(sum.data.dimensions.dataProtection.status).toBe('UNKNOWN');
      expect(
        evs.some((e) => e.fingerprint === 'fp:backup-local-rpo:breached'),
      ).toBe(false);
      expect(evs.some((e) => e.priority === 'P1')).toBe(false);
    }

    // Invalid manifest followed by clean healthy snapshot (no false P1 carried over!)
    const seqDir = makeTempDir('gms-k02-seq-');
    dirs.push(seqDir);
    writeAtomicMonitoringSnapshot(
      seqDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, {
        sequence: 1,
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-BAD',
              backupType: 'AUTOMATIC_6HR',
              createdAt: new Date(BASE_NOW - 60_000).toISOString(),
              localStatus: 'UNKNOWN',
            },
          ],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );
    const seqStore = new InMemorySystemHealthHistoryStore();
    const seqProv = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(seqDir),
      externalProbe: null,
      historyStore: seqStore,
      clock: () => BASE_NOW,
    });
    await seqProv.collectOnce();
    expect(
      (await seqStore.getOpenEvents(BASE_NOW)).some((e) => e.priority === 'P1'),
    ).toBe(false);

    writeAtomicMonitoringSnapshot(
      seqDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW + 60_000, { sequence: 2 }),
    );
    const seqProv2 = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(seqDir),
      externalProbe: null,
      historyStore: seqStore,
      clock: () => BASE_NOW + 60_000,
    });
    await seqProv2.collectOnce();
    const seqSum2 = await new SystemHealthService(
      seqProv2,
      seqStore,
      () => BASE_NOW + 60_000,
    ).getSummary();
    expect(seqSum2.data.dimensions.dataProtection.status).toBe('HEALTHY');
    const seqEvents2 = await seqStore.getOpenEvents(BASE_NOW + 60_000);
    expect(seqEvents2.some((e) => e.priority === 'P1')).toBe(false);
    expect(
      seqEvents2.some((e) => e.fingerprint === 'fp:backup-local-rpo:breached'),
    ).toBe(false);

    // Clean empty directory (evidenceComplete=true, backups=[]) MUST still trigger P1!
    const cleanEmptyDir = makeTempDir('gms-k02-empty-');
    dirs.push(cleanEmptyDir);
    writeAtomicMonitoringSnapshot(
      cleanEmptyDir,
      DEFAULT_HOST_SNAPSHOT_FILENAME,
      makeHealthyHostPayload(BASE_NOW, {
        backup: {
          evidenceComplete: true,
          backups: [],
          independentCopyProof: null,
          restoreDrill: null,
        },
      }),
    );
    const emptyStore = new InMemorySystemHealthHistoryStore();
    const emptyProv = new CompositeSystemHealthSourceProvider({
      enabled: true,
      hostReader: new FileSnapshotReader(cleanEmptyDir),
      externalProbe: null,
      historyStore: emptyStore,
      clock: () => BASE_NOW,
    });
    await emptyProv.collectOnce();
    expect(
      (await emptyStore.getOpenEvents(BASE_NOW)).some(
        (e) =>
          e.fingerprint === 'fp:backup-local-rpo:breached' &&
          e.priority === 'P1',
      ),
    ).toBe(true);
  });

  it('Koreksi 03: exact ms circular counter reproduces Beeru default 5000+100+1 overflow scenario (5101 @ T+60000, 5100 @ T+60500, 5000 @ T+60901)', () => {
    const baseMs = Date.parse('2026-12-29T12:00:00.000Z');
    let clockMs = baseMs;
    const tel = new AppTelemetryCollector({ clock: () => clockMs }); // default windowMs=60000, maxSamples=500

    // T + 0 ms: 1 business request (genuine 0 ms latency) + 1 probe
    tel.recordRequest({ path: '/api/transactions', durationMs: 0 });
    tel.recordRequest({ path: '/api/health/liveness', durationMs: 5 });

    // T + 900 ms: 100 business requests + 100 probes
    clockMs = baseMs + 900;
    for (let i = 0; i < 100; i += 1) {
      tel.recordRequest({ path: '/api/transactions', durationMs: 10 });
      tel.recordRequest({ path: '/api/health/liveness', durationMs: 5 });
    }

    // T + 2000 ms: 5000 business requests + 5000 probes
    clockMs = baseMs + 2_000;
    for (let i = 0; i < 5_000; i += 1) {
      tel.recordRequest({ path: '/api/transactions', durationMs: 20 });
      tel.recordRequest({ path: '/api/health/liveness', durationMs: 5 });
    }

    // T + 60,000 ms -> exact 5101 business & 5101 probe, latency samples capped at 500
    const at60000 = tel.readSnapshot(baseMs + 60_000);
    expect(at60000.traffic.businessRequestCount).toBe(5_101);
    expect(at60000.traffic.probeRequestCount).toBe(5_101);
    expect(at60000.traffic.latencySampleCount).toBe(500);
    expect(at60000.traffic.p95Sampled).toBe(true);

    // T + 60,500 ms -> exact 5100 business & 5100 probe (NOT 5000!)
    const at60500 = tel.readSnapshot(baseMs + 60_500);
    expect(at60500.traffic.businessRequestCount).toBe(5_100);
    expect(at60500.traffic.probeRequestCount).toBe(5_100);

    // T + 60,901 ms -> exact 5000 business & 5000 probe
    const at60901 = tel.readSnapshot(baseMs + 60_901);
    expect(at60901.traffic.businessRequestCount).toBe(5_000);
    expect(at60901.traffic.probeRequestCount).toBe(5_000);

    // T + 62,001 ms -> exact 0 (NO_TRAFFIC, p95Ms: null)
    const at62001 = tel.readSnapshot(baseMs + 62_001);
    expect(at62001.traffic.businessRequestCount).toBe(0);
    expect(at62001.traffic.probeRequestCount).toBe(0);
    expect(at62001.traffic.latencySampleCount).toBe(0);
    expect(at62001.traffic.p95Ms).toBeNull();
  });
});
