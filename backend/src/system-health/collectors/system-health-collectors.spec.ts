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
import { SystemHealthService } from '../system-health.service';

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
    expect(activeRead.traffic.businessRequestCount).toBe(10); // bounded by maxSamples=10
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
    expect(cappedTel.readSnapshot().traffic.probeRequestCount).toBe(10);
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
      expect(truncRes.snapshot.backupInvalidRecordCount).toBe(2); // 1 empty id + 1 truncated
      expect(truncRes.snapshot.backup.backups?.[0].localStatus).toBe('UNKNOWN');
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
