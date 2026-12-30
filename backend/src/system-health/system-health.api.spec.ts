import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';
import { INestApplication } from '@nestjs/common';
import { Test, TestingModule } from '@nestjs/testing';
import { ThrottlerModule, ThrottlerGuard } from '@nestjs/throttler';
import { APP_GUARD } from '@nestjs/core';
import { ConfigModule } from '@nestjs/config';
import { JwtModule, JwtService } from '@nestjs/jwt';
import { PassportModule } from '@nestjs/passport';
import request from 'supertest';
import { configureApp } from '../app.config';
import { PrismaModule } from '../prisma/prisma.module';
import { PrismaService } from '../prisma/prisma.service';
import { ActivityLogsModule } from '../activity-logs/activity-logs.module';
import { ActivityLogsService } from '../activity-logs/activity-logs.service';
import { JwtStrategy } from '../auth/strategies/jwt.strategy';
import { SystemHealthModule } from './system-health.module';
import { InMemorySystemHealthHistoryStore } from './system-health-history.store';
import { FileSystemHealthHistoryStore } from './system-health-file-history.store';
import { RPO_POLICY_MS } from './system-health-indicators.util';
import {
  SYSTEM_HEALTH_CLOCK,
  SYSTEM_HEALTH_HISTORY_STORE,
  SYSTEM_HEALTH_SOURCE_PROVIDER,
  type SystemHealthEventRecord,
  type SystemHealthSourceProvider,
} from './system-health.types';

const TEST_JWT_SECRET = 'pr2-synthetic-jwt-access-secret-min-32-chars-long';
const EVAL_NOW_UTC = '2026-12-29T12:20:00.000Z';
const EVAL_NOW_MS = Date.parse(EVAL_NOW_UTC);

const SYNTH_USERS: Record<string, any> = {
  'user-admin': {
    id: 'user-admin',
    email: 'admin@example.test',
    username: 'admin_test',
    name: 'Admin Test',
    role: 'ADMIN',
    isActive: true,
    mustChangePassword: false,
    tokenVersion: 1,
    warehouseAccess: [],
  },
  'user-security': {
    id: 'user-security',
    email: 'security@example.test',
    username: 'sec_test',
    name: 'Security Test',
    role: 'SECURITY',
    isActive: true,
    mustChangePassword: false,
    tokenVersion: 1,
    warehouseAccess: [],
  },
  'user-warehouse': {
    id: 'user-warehouse',
    email: 'warehouse@example.test',
    username: 'wh_test',
    name: 'Warehouse Test',
    role: 'WAREHOUSE',
    isActive: true,
    mustChangePassword: false,
    tokenVersion: 1,
    warehouseAccess: [{ processType: 'GBB' }],
  },
  'user-qc': {
    id: 'user-qc',
    email: 'qc@example.test',
    username: 'qc_test',
    name: 'QC Test',
    role: 'QC',
    isActive: true,
    mustChangePassword: false,
    tokenVersion: 1,
    warehouseAccess: [{ processType: 'GSP' }],
  },
};

function makeTestEvent(
  overrides: Partial<SystemHealthEventRecord> = {},
): SystemHealthEventRecord {
  return {
    eventId: 'EVT-SYNTH-001',
    fingerprint: 'backup:auto_6hr:primary',
    logicalId: 'backup-auto-6hr',
    priority: 'P2',
    state: 'OPEN',
    metricValue: 22320,
    unit: 'seconds',
    reason: 'Backup otomatis terlambat 12 menit.',
    firstDetectedAtUtc: '2026-12-29T12:09:30.000Z',
    incidentStartedAtUtc: '2026-12-29T12:08:00.000Z',
    detectedAtUtc: '2026-12-29T12:09:30.000Z',
    measuredAtUtc: '2026-12-29T12:19:00.000Z',
    receivedAtUtc: '2026-12-29T12:19:05.000Z',
    validUntilUtc: '2026-12-29T12:25:00.000Z',
    repeatCount: 3,
    pic: 'IT Infrastructure',
    firstAction: 'Periksa log jadwal backup otomatis.',
    runbookRef: 'RUNBOOK-BKP-AUTO-01',
    ...overrides,
  };
}

function makeHealthySnapshot(nowMs: number, backupCreatedMs?: number) {
  const createdMs = backupCreatedMs ?? nowMs - 60 * 60 * 1000;
  const createdIso = new Date(createdMs).toISOString();
  const verifiedIso = new Date(
    Math.min(createdMs + 60_000, nowMs),
  ).toISOString();
  const measuredIso = new Date(nowMs - 10_000).toISOString();
  const validUntilIso = new Date(nowMs + 120_000).toISOString();
  return {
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
      measuredAt: measuredIso,
      validUntil: validUntilIso,
    },
    sources: [
      {
        sourceId: 'app-telemetry',
        measuredAt: measuredIso,
        validUntil: validUntilIso,
      },
      {
        sourceId: 'windows-host-collector',
        measuredAt: measuredIso,
        validUntil: validUntilIso,
      },
      {
        sourceId: 'external-user-probe',
        measuredAt: measuredIso,
        validUntil: validUntilIso,
      },
    ],
    backup: {
      evidenceComplete: true,
      backups: [
        {
          backupId: 'BKP-SYNTH-AUTO-OK',
          backupType: 'AUTOMATIC_6HR',
          createdAt: createdIso,
          localStatus: 'VERIFIED',
          checksumValid: true,
          hmacValid: true,
        },
      ],
      independentCopyProof: {
        backupId: 'BKP-SYNTH-AUTO-OK',
        sourceCreatedAt: createdIso,
        itLocationClassification: 'SEPARATE_PHYSICAL_LOCATION',
        destinationIntegrityStatus: 'VERIFIED',
        verifiedAt: verifiedIso,
      },
    },
    traffic: {
      businessRequestCount: 25,
      probeRequestCount: 5,
      p95Ms: 120,
    },
    release: {
      activePointerSha: 'f29aaf11a2ac1f655c7860a8fbeecbe9af3124e0',
      releaseManifestSha: 'f29aaf11a2ac1f655c7860a8fbeecbe9af3124e0',
      runningDigestMatch: 'MATCH',
    },
  };
}

describe('SystemHealth API (PR-2 final hardened regression suite)', () => {
  const originalEnv = { ...process.env };
  let app: INestApplication;
  let jwtService: JwtService;
  let mockLogAction: jest.Mock;
  let readSnapshotMock: jest.Mock;
  let mockProvider: SystemHealthSourceProvider;
  let historyStore: InMemorySystemHealthHistoryStore;
  let currentClockMs: number;

  function signToken(userId: string): string {
    const user = SYNTH_USERS[userId];
    return jwtService.sign({
      sub: user.id,
      email: user.email,
      role: user.role,
      tv: user.tokenVersion,
    });
  }

  async function buildTestApp(opts?: {
    useDefaultProvider?: boolean;
    useModuleHistoryStore?: boolean;
  }): Promise<INestApplication> {
    mockLogAction = jest.fn().mockResolvedValue(true);
    readSnapshotMock = jest
      .fn()
      .mockResolvedValue(makeHealthySnapshot(EVAL_NOW_MS));
    mockProvider = { readSnapshot: readSnapshotMock };
    historyStore = new InMemorySystemHealthHistoryStore();
    currentClockMs = EVAL_NOW_MS;

    const moduleBuilder = Test.createTestingModule({
      imports: [
        ConfigModule.forRoot({ isGlobal: true, ignoreEnvFile: true }),
        ThrottlerModule.forRoot([{ ttl: 60000, limit: 100 }]),
        PassportModule.register({ defaultStrategy: 'jwt' }),
        JwtModule.register({
          secret: TEST_JWT_SECRET,
          signOptions: { expiresIn: '1h' },
        }),
        PrismaModule,
        ActivityLogsModule,
        SystemHealthModule,
      ],
      providers: [
        JwtStrategy,
        {
          provide: APP_GUARD,
          useClass: ThrottlerGuard,
        },
      ],
    })
      .overrideProvider(PrismaService)
      .useValue({
        user: {
          findUnique: jest.fn(({ where }) =>
            Promise.resolve(SYNTH_USERS[where.id] ?? null),
          ),
        },
        $connect: jest.fn(),
        $disconnect: jest.fn(),
      })
      .overrideProvider(ActivityLogsService)
      .useValue({ logAction: mockLogAction })
      .overrideProvider(SYSTEM_HEALTH_CLOCK)
      .useValue(() => currentClockMs);

    if (!opts?.useModuleHistoryStore) {
      moduleBuilder
        .overrideProvider(SYSTEM_HEALTH_HISTORY_STORE)
        .useValue(historyStore);
    }

    if (!opts?.useDefaultProvider) {
      moduleBuilder
        .overrideProvider(SYSTEM_HEALTH_SOURCE_PROVIDER)
        .useValue(mockProvider);
    }

    const moduleRef: TestingModule = await moduleBuilder.compile();
    const nestApp = moduleRef.createNestApplication();
    configureApp(nestApp);
    await nestApp.init();
    jwtService = moduleRef.get(JwtService);
    return nestApp;
  }

  beforeEach(async () => {
    process.env = {
      ...originalEnv,
      JWT_ACCESS_SECRET: TEST_JWT_SECRET,
      SYSTEM_HEALTH_ENABLED: 'true',
      SYSTEM_HEALTH_CACHE_TTL_MS: '30000',
      SYSTEM_HEALTH_SOURCE_TIMEOUT_MS: '150',
      NODE_ENV: 'test',
      CORS_ORIGIN: '*',
    };
    app = await buildTestApp();
  });

  afterEach(async () => {
    await app?.close();
    process.env = { ...originalEnv };
  });

  it('Findings #1 & #2: reflects new P1 immediately despite warm snapshot cache and re-evaluates exact RPO 6h-1ms/6h/6h+1ms', async () => {
    const adminToken = signToken('user-admin');
    const createdAtMs = EVAL_NOW_MS - RPO_POLICY_MS + 1; // 6h - 1ms
    readSnapshotMock.mockResolvedValueOnce(
      makeHealthySnapshot(EVAL_NOW_MS, createdAtMs),
    );

    // 6h - 1ms -> HEALTHY
    const resBefore = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resBefore.status).toBe(200);
    expect(resBefore.body.data.overallStatus).toBe('HEALTHY');
    expect(resBefore.body.meta.cached).toBe(false);

    // Exactly 6h (still inside 30s snapshot cache!) -> NOT overdue, still HEALTHY
    currentClockMs = createdAtMs + RPO_POLICY_MS;
    const resExact = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resExact.body.meta.cached).toBe(true);
    expect(
      resExact.body.data.dimensions.dataProtection.automaticSchedule.isOverdue,
    ).toBe(false);
    expect(
      resExact.body.data.dimensions.dataProtection.automaticSchedule
        .legacyCatchUpTriggered,
    ).toBe(true);
    expect(resExact.body.data.overallStatus).toBe('HEALTHY');

    // 6h + 1ms (STILL inside 30s snapshot cache!) -> MUST recalculate to CRITICAL/P1!
    currentClockMs = createdAtMs + RPO_POLICY_MS + 1;
    const resPast = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resPast.body.meta.cached).toBe(true);
    expect(
      resPast.body.data.dimensions.dataProtection.automaticSchedule.isOverdue,
    ).toBe(true);
    expect(resPast.body.data.overallStatus).toBe('CRITICAL');
    expect(resPast.body.data.priority).toBe('P1');

    // Reset to healthy clock & verify new P1 event appears IMMEDIATELY despite warm snapshot cache
    currentClockMs = EVAL_NOW_MS;
    historyStore.seedEventsForIsolatedUse([
      makeTestEvent({
        eventId: 'EVT-NEW-P1',
        priority: 'P1',
        reason: 'Kegagalan disk kritis terdeteksi.',
        runbookRef: 'RUNBOOK-DISK-01',
      }),
    ]);
    const resWithP1 = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resWithP1.body.data.overallStatus).toBe('CRITICAL');
    expect(resWithP1.body.data.priority).toBe('P1');
    expect(resWithP1.body.data.topImpact.runbookRef).toBe('RUNBOOK-DISK-01');
  });

  it('Findings #3 & #10: handles history store error, timeout, and corrupt [null] without HEALTHY or TypeError, preserving last-known P1', async () => {
    const adminToken = signToken('user-admin');
    historyStore.seedEventsForIsolatedUse([
      makeTestEvent({
        eventId: 'EVT-SAVED-P1',
        fingerprint: 'fp:saved-p1',
        priority: 'P1',
        reason: 'Insiden P1 yang terbukti.',
      }),
    ]);
    const first = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(first.body.data.overallStatus).toBe('CRITICAL');

    // History store returns [null] -> zero TypeError, preserves saved P1, historyState INVALID_DATA
    jest
      .spyOn(historyStore, 'getOpenEvents')
      .mockResolvedValueOnce([null as any]);
    const corruptOpen = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(corruptOpen.status).toBe(200);
    expect(corruptOpen.body.meta.historyState).toBe('INVALID_DATA');
    expect(corruptOpen.body.data.overallStatus).toBe('CRITICAL');

    // History store error -> preserves saved P1, historyState ERROR
    jest
      .spyOn(historyStore, 'getOpenEvents')
      .mockRejectedValueOnce(new Error('store-down'));
    const errOpen = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(errOpen.status).toBe(200);
    expect(errOpen.body.meta.historyState).toBe('ERROR');
    expect(errOpen.body.data.overallStatus).toBe('CRITICAL');

    // /events and /trends returning [null] -> zero TypeError, INVALID_DATA
    jest.spyOn(historyStore, 'getEvents').mockResolvedValueOnce({
      items: [null as any],
      totalItems: 1,
      retentionDays: 90,
    });
    jest.spyOn(historyStore, 'getTrends').mockResolvedValueOnce({
      series: [null as any],
      availableFromUtc: null,
      availableToUtc: null,
      retentionDays: 90,
    });

    const badEvents = await request(app.getHttpServer())
      .get('/api/admin/system-health/events')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(badEvents.status).toBe(200);
    expect(badEvents.body.meta.sourceState).toBe('INVALID_DATA');

    const badTrends = await request(app.getHttpServer())
      .get('/api/admin/system-health/trends')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(badTrends.status).toBe(200);
    expect(badTrends.body.meta.sourceState).toBe('INVALID_DATA');
  });

  it('Findings #6, #7, #8: rejects [null] backup, enforces service/migrator/upload/digest consistency, and attributes topImpact accurately', async () => {
    const adminToken = signToken('user-admin');

    // backups: [null] -> UNKNOWN with rejectedRecordCount=1 (NOT CRITICAL!)
    const snapNullBackup = makeHealthySnapshot(EVAL_NOW_MS);
    (snapNullBackup.backup as any).backups = [null];
    readSnapshotMock.mockResolvedValueOnce(snapNullBackup);
    const nullBkpRes = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(nullBkpRes.body.data.dimensions.dataProtection.status).toBe(
      'UNKNOWN',
    );
    expect(
      nullBkpRes.body.data.dimensions.dataProtection.rejectedRecordCount,
    ).toBe(1);
    expect(nullBkpRes.body.data.overallStatus).not.toBe('HEALTHY');

    // Unrelated P2 disk event must NOT pollute P1 backup topImpact runbook/sinceUtc (#8)
    currentClockMs += 31_000;
    const snapBadIntegrity = makeHealthySnapshot(currentClockMs);
    snapBadIntegrity.backup.backups[0].hmacValid = false;
    readSnapshotMock.mockResolvedValueOnce(snapBadIntegrity);
    historyStore.seedEventsForIsolatedUse([
      makeTestEvent({
        eventId: 'EVT-DISK-P2',
        priority: 'P2',
        incidentStartedAtUtc: '2026-12-29T08:00:00.000Z',
        runbookRef: 'RUNBOOK-DISK-P2',
      }),
    ]);
    const impactRes = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(impactRes.body.data.topImpact.priority).toBe('P1');
    expect(impactRes.body.data.topImpact.runbookRef).toBe('RUNBOOK-BKP-01');
    expect(impactRes.body.data.topImpact.sinceUtc).not.toBe(
      '2026-12-29T08:00:00.000Z',
    );

    // Clear events for service consistency tests (#7)
    historyStore.seedEventsForIsolatedUse([]);

    // 3/4 core services -> WARNING/P2 (not HEALTHY)
    currentClockMs += 31_000;
    const snap3of4 = makeHealthySnapshot(currentClockMs);
    snap3of4.coreServicesRunning = 3;
    readSnapshotMock.mockResolvedValueOnce(snap3of4);
    const res3of4 = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(res3of4.body.data.overallStatus).toBe('ACTION_REQUIRED');
    expect(res3of4.body.data.priority).toBe('P2');

    // Migrator FAILED exitCode=1 -> CRITICAL/P1
    currentClockMs += 31_000;
    const snapMigFail = makeHealthySnapshot(currentClockMs);
    snapMigFail.oneShotJobs = [
      {
        logicalId: 'db-migrator',
        status: 'FAILED',
        exitCode: 1,
        expectedOneShot: true,
      },
    ];
    readSnapshotMock.mockResolvedValueOnce(snapMigFail);
    const resMigFail = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resMigFail.body.data.overallStatus).toBe('CRITICAL');
    expect(resMigFail.body.data.priority).toBe('P1');

    // Upload readiness writable=false -> CRITICAL/P1
    currentClockMs += 31_000;
    const snapUploadFail = makeHealthySnapshot(currentClockMs);
    snapUploadFail.uploadReadinessEvidence.writable = false;
    readSnapshotMock.mockResolvedValueOnce(snapUploadFail);
    const resUploadFail = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resUploadFail.body.data.overallStatus).toBe('CRITICAL');

    // Digest MISMATCH -> WARNING/P2 (not HEALTHY)
    currentClockMs += 31_000;
    const snapMismatch = makeHealthySnapshot(currentClockMs);
    snapMismatch.release.runningDigestMatch = 'MISMATCH';
    readSnapshotMock.mockResolvedValueOnce(snapMismatch);
    const resMismatch = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resMismatch.body.data.overallStatus).toBe('ACTION_REQUIRED');
    expect(resMismatch.body.data.priority).toBe('P2');
  });

  it('Finding #9: sanitizes sensitive values inside allowed fields across summary, trends, and events', async () => {
    const adminToken = signToken('user-admin');
    const snap = makeHealthySnapshot(EVAL_NOW_MS);
    (snap.release as any).activePointerSha = 'SECRET=do-not-leak';
    readSnapshotMock.mockResolvedValueOnce(snap);

    historyStore.seedEventsForIsolatedUse([
      makeEvent({
        reason: 'DB error postgresql://admin:secret@internal/gms',
        pic: 'secret@company.local',
        runbookRef: 'C:\\secret\\runbook.md',
        logicalId: '../bad/id',
      }),
    ]);
    historyStore.seedSeriesForIsolatedUse([
      {
        logicalId: 'api-latency-p95',
        label: 'Latensi',
        unit: 'ms',
        sourceId: 'app-telemetry',
        points: [
          {
            measuredAtUtc: '2026-12-29T12:15:00.000Z',
            value: 100,
            trafficState: 'ACTIVE',
            sampleCount: 10,
            note: 'Bearer eyJhbGciOiJIUzI1NiJ9.secret',
          },
        ],
      },
    ]);

    const s = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    const t = await request(app.getHttpServer())
      .get('/api/admin/system-health/trends')
      .set('Authorization', `Bearer ${adminToken}`);
    const e = await request(app.getHttpServer())
      .get('/api/admin/system-health/events')
      .set('Authorization', `Bearer ${adminToken}`);

    const blob = JSON.stringify({ s: s.body, t: t.body, e: e.body });
    for (const secret of [
      'SECRET=do-not-leak',
      'postgresql://admin:secret',
      'secret@company.local',
      'C:\\secret\\runbook.md',
      'eyJhbGciOiJIUzI1NiJ9',
    ]) {
      expect(blob).not.toContain(secret);
    }
    expect(s.body.data.dimensions.releaseIdentity.activePointerSha).toBeNull();
  });

  it('Finding #12: single-flight coalesces 10 concurrent /summary requests into exactly 1 snapshot read', async () => {
    const adminToken = signToken('user-admin');
    let resolveRead: ((v: unknown) => void) | undefined;
    readSnapshotMock.mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          resolveRead = resolve;
        }),
    );

    const pending = Array.from({ length: 10 }, () =>
      request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`)
        .then((res) => res),
    );

    // Wait until the single-flight provider promise is actually registered
    const waitStart = Date.now();
    while (!resolveRead && Date.now() - waitStart < 1000) {
      await new Promise((r) => setTimeout(r, 10));
    }
    expect(resolveRead).toBeDefined();
    resolveRead!(makeHealthySnapshot(EVAL_NOW_MS));

    const results = await Promise.all(pending);
    expect(readSnapshotMock).toHaveBeenCalledTimes(1);
    expect(results.every((r) => r.status === 200)).toBe(true);
    expect(results.every((r) => r.body.data.overallStatus === 'HEALTHY')).toBe(
      true,
    );
  });

  it('Finding #13: enforces 401, 403 (all endpoints), 400 (incl. /summary?foo=bar), 404 (flag off, no reads), 429, no-store, and read-only verbs', async () => {
    const adminToken = signToken('user-admin');
    const qcToken = signToken('user-qc');
    const paths = [
      '/api/admin/system-health/summary',
      '/api/admin/system-health/trends',
      '/api/admin/system-health/events',
    ];

    // Feature flag unset AND false -> 404, zero provider/history reads
    delete process.env.SYSTEM_HEALTH_ENABLED;
    const openSpy = jest.spyOn(historyStore, 'getOpenEvents');
    for (const p of paths) {
      const r = await request(app.getHttpServer())
        .get(p)
        .set('Authorization', `Bearer ${adminToken}`);
      expect(r.status).toBe(404);
      expect(r.headers['cache-control']).toBe('no-store, private');
    }
    process.env.SYSTEM_HEALTH_ENABLED = 'false';
    for (const p of paths) {
      const r = await request(app.getHttpServer())
        .get(p)
        .set('Authorization', `Bearer ${adminToken}`);
      expect(r.status).toBe(404);
      expect(r.headers['cache-control']).toBe('no-store, private');
    }
    expect(readSnapshotMock).not.toHaveBeenCalled();
    expect(openSpy).not.toHaveBeenCalled();

    // Re-enable flag
    process.env.SYSTEM_HEALTH_ENABLED = 'true';

    // 401 unauthenticated + 403 non-ADMIN (SECURITY, WAREHOUSE, QC) + ACCESS_DENIED audit log
    const secToken = signToken('user-security');
    const whToken = signToken('user-warehouse');
    for (const p of paths) {
      const unauth = await request(app.getHttpServer()).get(p);
      expect(unauth.status).toBe(401);
      expect(unauth.headers['cache-control']).toBe('no-store, private');

      for (const nonAdminToken of [secToken, whToken, qcToken]) {
        const forbid = await request(app.getHttpServer())
          .get(p)
          .set('Authorization', `Bearer ${nonAdminToken}`);
        expect(forbid.status).toBe(403);
        expect(forbid.headers['cache-control']).toBe('no-store, private');
      }
    }
    expect(mockLogAction).toHaveBeenCalledWith(
      expect.objectContaining({
        action: 'ACCESS_DENIED',
      }),
    );

    // Mutating verbs on ALL 3 endpoints -> 404
    for (const p of paths) {
      for (const method of ['post', 'put', 'patch', 'delete'] as const) {
        const w = await request(app.getHttpServer())
          [method](p)
          .set('Authorization', `Bearer ${adminToken}`);
        expect(w.status).toBe(404);
        expect(w.headers['cache-control']).toBe('no-store, private');
      }
    }
  }, 30_000);

  it('Finding #13b & #8: rejects invalid queries/pagination (400) and enforces HTTP 429 rate limit with no-store', async () => {
    const adminToken = signToken('user-admin');

    // 400 validation: /summary?foo=bar, limit=101, page=0, limit=0, page=abc, range=99d
    for (const badPath of [
      '/api/admin/system-health/summary?foo=bar',
      '/api/admin/system-health/events?limit=101',
      '/api/admin/system-health/events?page=0',
      '/api/admin/system-health/events?limit=0',
      '/api/admin/system-health/events?page=abc',
      '/api/admin/system-health/trends?range=99d',
    ]) {
      const badRes = await request(app.getHttpServer())
        .get(badPath)
        .set('Authorization', `Bearer ${adminToken}`);
      expect(badRes.status).toBe(400);
      expect(badRes.headers['cache-control']).toBe('no-store, private');
    }

    const pagedEvents = await request(app.getHttpServer())
      .get('/api/admin/system-health/events?page=1&limit=10&status=ALL')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(pagedEvents.status).toBe(200);
    expect(pagedEvents.headers['cache-control']).toBe('no-store, private');

    // Actual HTTP 429 rate-limit check (throttle limit = 30/min on controller)
    let hit429 = false;
    for (let i = 0; i < 35; i += 1) {
      const r = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      if (r.status === 429) {
        hit429 = true;
        expect(r.headers['cache-control']).toBe('no-store, private');
        break;
      }
    }
    expect(hit429).toBe(true);
  }, 30_000);

  it('covers timeout cleanup, remaining service/upload/release branches, and history store errors on /trends and /events', async () => {
    const adminToken = signToken('user-admin');

    // Timeout on slow snapshot provider clears pending promise cleanly
    let slowTimer: NodeJS.Timeout | undefined;
    readSnapshotMock.mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          slowTimer = setTimeout(() => resolve({}), 500);
        }),
    );
    const timeoutRes = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    if (slowTimer) clearTimeout(slowTimer);
    expect(timeoutRes.status).toBe(200);
    expect(timeoutRes.body.meta.sourceState).toBe('TIMEOUT');

    // 0/4 core services -> CRITICAL
    currentClockMs += 31_000;
    const snapZero = makeHealthySnapshot(currentClockMs);
    snapZero.coreServicesRunning = 0;
    readSnapshotMock.mockResolvedValueOnce(snapZero);
    const resZero = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resZero.body.data.overallStatus).toBe('CRITICAL');

    // 5/4 inconsistent count -> UNKNOWN
    currentClockMs += 31_000;
    const snapOver = makeHealthySnapshot(currentClockMs);
    snapOver.coreServicesRunning = 5;
    readSnapshotMock.mockResolvedValueOnce(snapOver);
    const resOver = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resOver.body.data.dimensions.services.status).toBe('UNKNOWN');

    // Migrator RUNNING -> WARNING
    currentClockMs += 31_000;
    const snapMigRun = makeHealthySnapshot(currentClockMs);
    snapMigRun.oneShotJobs = [
      {
        logicalId: 'db-migrator',
        status: 'RUNNING',
        exitCode: null,
        expectedOneShot: true,
      },
    ];
    readSnapshotMock.mockResolvedValueOnce(snapMigRun);
    const resMigRun = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resMigRun.body.data.dimensions.services.status).toBe('WARNING');

    // Upload readiness STALE
    currentClockMs += 31_000;
    const snapUpStale = makeHealthySnapshot(currentClockMs);
    snapUpStale.uploadReadinessEvidence.validUntil = new Date(
      currentClockMs - 10_000,
    ).toISOString();
    readSnapshotMock.mockResolvedValueOnce(snapUpStale);
    const resUpStale = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(
      resUpStale.body.data.dimensions.services.uploadReadinessEvidence.status,
    ).toBe('STALE');

    // Upload readiness UNKNOWN (missing validUntil)
    currentClockMs += 31_000;
    const snapUpUnk = makeHealthySnapshot(currentClockMs);
    (snapUpUnk.uploadReadinessEvidence as any).validUntil = null;
    readSnapshotMock.mockResolvedValueOnce(snapUpUnk);
    const resUpUnk = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(
      resUpUnk.body.data.dimensions.services.uploadReadinessEvidence.status,
    ).toBe('UNKNOWN');

    // Upload readiness WARNING
    currentClockMs += 31_000;
    const snapUpWarn = makeHealthySnapshot(currentClockMs);
    snapUpWarn.uploadReadinessEvidence.status = 'WARNING';
    readSnapshotMock.mockResolvedValueOnce(snapUpWarn);
    const resUpWarn = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resUpWarn.body.data.dimensions.services.status).toBe('WARNING');

    // Release pointer SHA != manifest SHA -> WARNING/P2
    currentClockMs += 31_000;
    const snapShaDiff = makeHealthySnapshot(currentClockMs);
    snapShaDiff.release.activePointerSha =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    snapShaDiff.release.releaseManifestSha =
      'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    readSnapshotMock.mockResolvedValueOnce(snapShaDiff);
    const resShaDiff = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resShaDiff.body.data.overallStatus).toBe('ACTION_REQUIRED');
    expect(resShaDiff.body.data.topImpact.runbookRef).toBe(
      'RUNBOOK-RELEASE-01',
    );

    // P2 open event topImpact
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce(makeHealthySnapshot(currentClockMs));
    historyStore.seedEventsForIsolatedUse([
      makeEvent({
        eventId: 'EVT-P2-ONLY',
        priority: 'P2',
        runbookRef: 'RUNBOOK-TLS-01',
      }),
    ]);
    const resP2 = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resP2.body.data.overallStatus).toBe('ACTION_REQUIRED');
    expect(resP2.body.data.topImpact.runbookRef).toBe('RUNBOOK-TLS-01');

    // /trends and /events history store errors
    jest
      .spyOn(historyStore, 'getTrends')
      .mockRejectedValueOnce(new Error('trend-err'));
    jest
      .spyOn(historyStore, 'getEvents')
      .mockRejectedValueOnce(new Error('event-err'));
    const tErr = await request(app.getHttpServer())
      .get('/api/admin/system-health/trends')
      .set('Authorization', `Bearer ${adminToken}`);
    const eErr = await request(app.getHttpServer())
      .get('/api/admin/system-health/events')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(tErr.body.meta.sourceState).toBe('ERROR');
    expect(eErr.body.meta.sourceState).toBe('ERROR');

    // Non-array getOpenEvents + mixed corrupt record in getEvents/getTrends + known detection timing
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce(makeHealthySnapshot(currentClockMs));
    jest
      .spyOn(historyStore, 'getOpenEvents')
      .mockResolvedValueOnce(null as unknown as SystemHealthEventRecord[]);
    const resNonArr = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resNonArr.body.meta.historyState).toBe('INVALID_DATA');
    expect(resNonArr.body.data.overallStatus).not.toBe('HEALTHY');

    // Healthy snapshot + invalid backup record must NOT produce HEALTHY
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce({
      ...makeHealthySnapshot(currentClockMs),
      backup: {
        ...makeHealthySnapshot(currentClockMs).backup,
        backups: [
          ...makeHealthySnapshot(currentClockMs).backup.backups,
          null as unknown as Record<string, unknown>,
        ],
      },
    });
    historyStore.seedEventsForIsolatedUse([]);
    const resInvBkp = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resInvBkp.body.data.overallStatus).not.toBe('HEALTHY');

    // Backup WARNING topImpact (non-overdue vs overdue) + migrator RUNNING/UNKNOWN + release UNKNOWN + restoreDrill UNKNOWN
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce({
      ...makeHealthySnapshot(currentClockMs),
      sources: [
        ...makeHealthySnapshot(currentClockMs).sources,
        { sourceId: '', measuredAt: null },
      ],
      oneShotJobs: [
        {
          logicalId: 'migrator-1',
          status: 'RUNNING',
          exitCode: null,
          expectedOneShot: true,
        },
        {
          logicalId: 'migrator-2',
          status: 'UNKNOWN',
          exitCode: null,
          expectedOneShot: true,
        },
        {
          logicalId: 'migrator-3',
          status: 'WEIRD',
          exitCode: 0,
          expectedOneShot: false,
        },
      ],
      uploadReadinessEvidence: {
        status: 'HEALTHY',
        writable: null,
        measuredAt: new Date(currentClockMs - 1_000).toISOString(),
        validUntil: new Date(currentClockMs + 60_000).toISOString(),
      },
      backup: {
        evidenceComplete: true,
        backups: [
          {
            backupId: 'bkp-warn-1',
            backupType: 'AUTOMATIC_6HR',
            createdAt: new Date(currentClockMs - 30 * 60_000).toISOString(),
            localStatus: 'VERIFIED',
            checksumValid: true,
            hmacValid: true,
          },
        ],
        independentCopyProof: {
          backupId: 'bkp-warn-1',
          sourceCreatedAt: new Date(currentClockMs - 30 * 60_000).toISOString(),
          itLocationClassification: 'SAME_HOST',
          destinationIntegrityStatus: 'PENDING',
          verifiedAt: new Date(currentClockMs - 10 * 60_000).toISOString(),
        },
        restoreDrill: { status: 'WEIRD', actualDurationSeconds: 120 },
      },
      release: {
        activePointerSha: 'a'.repeat(40),
        releaseManifestSha: 'a'.repeat(40),
        runningDigestMatch: 'WEIRD',
      },
    });
    const resWarn = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resWarn.body.data.topImpact).not.toBeNull();
    expect(resWarn.body.data.topImpact.priority).toBe('P2');

    // Present event with known incidentStartedAtUtc and acknowledgedAtUtc
    jest.spyOn(historyStore, 'getEvents').mockResolvedValueOnce({
      items: [
        makeEvent({
          eventId: 'EVT-ACK',
          incidentStartedAtUtc: new Date(
            currentClockMs - 120_000,
          ).toISOString(),
          firstDetectedAtUtc: new Date(currentClockMs - 60_000).toISOString(),
          detectedAtUtc: new Date(currentClockMs - 60_000).toISOString(),
          acknowledgedAtUtc: new Date(currentClockMs - 30_000).toISOString(),
        }),
        null as unknown as SystemHealthEventRecord,
      ],
      totalItems: 2,
      retentionDays: 90,
      integrityState: 'OK',
      capacityInfo: {
        openCount: 1,
        resolvedCount: 0,
        droppedResolvedCount: 0,
        capacityOverflow: false,
        corruptRecordCount: 0,
      },
    });
    const resAck = await request(app.getHttpServer())
      .get('/api/admin/system-health/events')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resAck.body.meta.sourceState).toBe('INVALID_DATA');
    expect(resAck.body.data.items[0].detectionDelaySec.known).toBe(true);
    expect(resAck.body.data.items[0].officerResponseSec.known).toBe(true);

    // Corrupt trend series entry
    jest.spyOn(historyStore, 'getTrends').mockResolvedValueOnce({
      series: [
        null as unknown as SystemHealthTrendSeriesRecord,
        {
          logicalId: 'ok-s',
          label: 'OK',
          unit: 'ms',
          sourceId: 'src',
          points: [
            {
              measuredAtUtc: new Date(currentClockMs - 60_000).toISOString(),
              value: 15,
              trafficState: 'ACTIVE',
              sampleCount: 1,
            },
          ],
        },
      ],
      availableFromUtc: null,
      availableToUtc: null,
      retentionDays: 90,
      integrityState: 'OK',
      capacityInfo: {
        openCount: 0,
        resolvedCount: 0,
        droppedResolvedCount: 0,
        capacityOverflow: false,
        corruptRecordCount: 0,
      },
    });
    const resTr = await request(app.getHttpServer())
      .get('/api/admin/system-health/trends')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resTr.body.meta.sourceState).toBe('INVALID_DATA');
    expect(resTr.body.data.series).toHaveLength(1);
    expect(resTr.body.meta.availableFromUtc).not.toBeNull();

    // Non-object snapshot + clampEnvInt bounds
    process.env.SYSTEM_HEALTH_CACHE_TTL_MS = 'abc';
    process.env.SYSTEM_HEALTH_SOURCE_TIMEOUT_MS = '1';
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce('not-an-object');
    const resBadSnap = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resBadSnap.body.meta.sourceState).toBe('INVALID_SNAPSHOT');
    process.env.SYSTEM_HEALTH_SOURCE_TIMEOUT_MS = '999999';
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce(makeHealthySnapshot(currentClockMs));
    await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    delete process.env.SYSTEM_HEALTH_CACHE_TTL_MS;
    delete process.env.SYSTEM_HEALTH_SOURCE_TIMEOUT_MS;

    // Cover servicesStatus CRITICAL / WARNING directly + overdue backup RUNBOOK-BKP-AUTO-01 + empty /events
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce({
      ...makeHealthySnapshot(currentClockMs),
      servicesStatus: 'CRITICAL',
      coreServicesRunning: 4,
    });
    const resCritSvc = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resCritSvc.body.data.overallStatus).toBe('CRITICAL');

    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce({
      ...makeHealthySnapshot(currentClockMs),
      servicesStatus: 'WARNING',
      coreServicesRunning: 3,
      coreServicesTotal: 4,
    });
    const resWarnSvc = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resWarnSvc.body.data.topImpact.priority).toBe('P2');

    // Overdue auto backup (>6h) with valid manual backup (<6h) -> RUNBOOK-BKP-AUTO-01
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce({
      ...makeHealthySnapshot(currentClockMs),
      backup: {
        evidenceComplete: true,
        backups: [
          {
            backupId: 'bkp-auto-old',
            backupType: 'AUTOMATIC_6HR',
            createdAt: new Date(
              currentClockMs - (6 * 60 + 12) * 60_000,
            ).toISOString(),
            localStatus: 'VERIFIED',
            checksumValid: true,
            hmacValid: true,
          },
          {
            backupId: 'bkp-manual-new',
            backupType: 'MANUAL_EXPLICIT',
            createdAt: new Date(currentClockMs - 15 * 60_000).toISOString(),
            localStatus: 'VERIFIED',
            checksumValid: true,
            hmacValid: true,
          },
        ],
        independentCopyProof: null,
        restoreDrill: { status: 'PASSED', actualDurationSeconds: 120 },
      },
    });
    const resOverdue = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resOverdue.body.data.topImpact.runbookRef).toBe(
      'RUNBOOK-BKP-AUTO-01',
    );

    // Empty /events page (totalItems = 0 -> totalPages = 0)
    historyStore.seedEventsForIsolatedUse([]);
    const resEmptyEv = await request(app.getHttpServer())
      .get('/api/admin/system-health/events')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resEmptyEv.body.meta.pagination.totalPages).toBe(0);
    expect(resEmptyEv.body.data.items).toEqual([]);

    // Exercise fallback branches in getTrends, getEvents, and normalizeSnapshot
    jest.spyOn(historyStore, 'getTrends').mockResolvedValueOnce({
      series: [],
      availableFromUtc: null,
      availableToUtc: null,
    } as unknown as Awaited<ReturnType<typeof historyStore.getTrends>>);
    const resTrFb = await request(app.getHttpServer())
      .get('/api/admin/system-health/trends?range=1h')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resTrFb.body.meta.sourceState).toBe('OK');
    expect(resTrFb.body.meta.retentionDays).toBe(90);

    jest.spyOn(historyStore, 'getEvents').mockResolvedValueOnce({
      items: [],
    } as unknown as Awaited<ReturnType<typeof historyStore.getEvents>>);
    const resEvFb = await request(app.getHttpServer())
      .get('/api/admin/system-health/events?page=1&limit=10')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resEvFb.body.meta.sourceState).toBe('OK');
    expect(resEvFb.body.meta.retentionDays).toBe(90);
    expect(resEvFb.body.meta.pagination.totalItems).toBe(0);

    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce({
      ...makeHealthySnapshot(currentClockMs),
      sources: [
        {
          sourceId: 'app-telemetry',
          measuredAt: new Date(currentClockMs - 1_000).toISOString(),
          validUntil: new Date(currentClockMs + 60_000).toISOString(),
          maxAgeMs: 120_000,
          maxFutureSkewMs: 5_000,
          maxReceiveSkewMs: 5_000,
        },
        {
          sourceId: 'windows-host-collector',
          measuredAt: new Date(currentClockMs - 1_000).toISOString(),
          validUntil: new Date(currentClockMs + 60_000).toISOString(),
          maxAgeMs: 120_000,
          maxFutureSkewMs: 5_000,
          maxReceiveSkewMs: 5_000,
        },
      ],
      oneShotJobs: [
        {
          logicalId: 'migrator-fb',
          status: 'FAILED',
          exitCode: null,
          expectedOneShot: true,
        },
      ],
      uploadReadinessEvidence: {
        status: 'HEALTHY',
        writable: true,
        measuredAt: new Date(currentClockMs - 1_000).toISOString(),
      },
      backup: {
        evidenceComplete: true,
        backups: [
          {
            backupId: 'bkp-sep-1',
            backupType: 'AUTOMATIC_6HR',
            createdAt: new Date(currentClockMs - 10 * 60_000).toISOString(),
            localStatus: 'VERIFIED',
            checksumValid: true,
            hmacValid: true,
          },
        ],
        independentCopyProof: {
          backupId: 'bkp-sep-1',
          sourceCreatedAt: new Date(currentClockMs - 10 * 60_000).toISOString(),
          itLocationClassification: 'SEPARATE_PHYSICAL_LOCATION',
          destinationIntegrityStatus: 'FAILED',
          verifiedAt: new Date(currentClockMs - 5 * 60_000).toISOString(),
        },
        restoreDrill: { status: 'FAILED', actualDurationSeconds: 180 },
      },
    });
    const resSepFail = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resSepFail.body.data.overallStatus).toBe('CRITICAL');
  }, 30_000);

  it('reports honest UNKNOWN on default unconfigured provider', async () => {
    await app.close();
    app = await buildTestApp({ useDefaultProvider: true });
    const adminToken = signToken('user-admin');

    const res = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(res.status).toBe(200);
    expect(res.body.data.overallStatus).toBe('UNKNOWN');
    expect(res.body.data.dimensions.dataProtection.independentCopy.label).toBe(
      'Belum terbukti',
    );

    // Also verify default module history store factory (SYSTEM_HEALTH_HISTORY_DIR unset -> in-memory)
    await app.close();
    delete process.env.SYSTEM_HEALTH_HISTORY_DIR;
    app = await buildTestApp({
      useDefaultProvider: true,
      useModuleHistoryStore: true,
    });
    const resMem = await request(app.getHttpServer())
      .get('/api/admin/system-health/events')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resMem.status).toBe(200);
    expect(resMem.body.meta.sourceState).toBe('OK');
  });

  it('Acceptance v2 #1, #2, #3: wires FileSystemHealthHistoryStore via SystemHealthModule DI with startup recovery and propagates integrityState', async () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gms-sh-module-di-'));
    try {
      const writer = new FileSystemHealthHistoryStore(dir);
      writer.recordEvent(
        makeEvent({
          eventId: 'EVT-DI-P1',
          fingerprint: 'fp:di-p1',
          priority: 'P1',
          state: 'OPEN',
          detectedAtUtc: '2026-12-29T12:00:00.000Z',
        }),
        EVAL_NOW_MS,
      );

      await app.close();
      process.env.SYSTEM_HEALTH_HISTORY_DIR = dir;
      app = await buildTestApp({ useModuleHistoryStore: true });
      const adminToken = signToken('user-admin');
      readSnapshotMock.mockResolvedValue(makeHealthySnapshot(currentClockMs));

      const resRecovered = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(resRecovered.status).toBe(200);
      expect(resRecovered.body.meta.historyState).toBe('OK');
      expect(resRecovered.body.data.overallStatus).toBe('CRITICAL');
      expect(resRecovered.body.data.topImpact.priority).toBe('P1');

      // Missing state dir through real module DI must NOT report HEALTHY
      await app.close();
      const missingDir = fs.mkdtempSync(
        path.join(os.tmpdir(), 'gms-sh-module-missing-'),
      );
      try {
        process.env.SYSTEM_HEALTH_HISTORY_DIR = missingDir;
        app = await buildTestApp({ useModuleHistoryStore: true });
        readSnapshotMock.mockResolvedValue(makeHealthySnapshot(currentClockMs));
        const resMissing = await request(app.getHttpServer())
          .get('/api/admin/system-health/summary')
          .set('Authorization', `Bearer ${adminToken}`);
        expect(resMissing.body.meta.historyState).toBe('MISSING_STATE');
        expect(resMissing.body.data.overallStatus).not.toBe('HEALTHY');
      } finally {
        fs.rmSync(missingDir, { recursive: true, force: true });
      }

      // Corrupt state file through real module DI must NOT report HEALTHY
      await app.close();
      const corruptDir = fs.mkdtempSync(
        path.join(os.tmpdir(), 'gms-sh-module-corrupt-'),
      );
      try {
        fs.writeFileSync(
          path.join(corruptDir, 'incidents-state.json'),
          '{bad-json',
        );
        process.env.SYSTEM_HEALTH_HISTORY_DIR = corruptDir;
        app = await buildTestApp({ useModuleHistoryStore: true });
        readSnapshotMock.mockResolvedValue(makeHealthySnapshot(currentClockMs));
        const resCorrupt = await request(app.getHttpServer())
          .get('/api/admin/system-health/summary')
          .set('Authorization', `Bearer ${adminToken}`);
        expect(resCorrupt.body.meta.historyState).toBe('CORRUPT_STATE');
        expect(resCorrupt.body.data.overallStatus).not.toBe('HEALTHY');
      } finally {
        fs.rmSync(corruptDir, { recursive: true, force: true });
      }

      // Partial corrupt read retains BOTH previous P1 and newly observed valid P1
      await app.close();
      delete process.env.SYSTEM_HEALTH_HISTORY_DIR;
      app = await buildTestApp();
      const adminToken2 = signToken('user-admin');
      historyStore.seedEventsForIsolatedUse([
        makeEvent({
          eventId: 'EVT-PREV-P1',
          fingerprint: 'fp:prev-p1',
          priority: 'P1',
          state: 'OPEN',
        }),
      ]);
      await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken2}`);

      currentClockMs += 31_000;
      readSnapshotMock.mockResolvedValue(makeHealthySnapshot(currentClockMs));
      jest.spyOn(historyStore, 'getOpenEvents').mockResolvedValueOnce([
        null as unknown as SystemHealthEventRecord,
        makeEvent({
          eventId: 'EVT-NEW-P1',
          fingerprint: 'fp:new-p1',
          priority: 'P1',
          state: 'OPEN',
        }),
      ]);
      const resPartial1 = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken2}`);
      expect(resPartial1.body.meta.historyState).toBe('INVALID_DATA');
      expect(resPartial1.body.data.overallStatus).toBe('CRITICAL');

      // Subsequent total failure must STILL retain BOTH P1 events
      currentClockMs += 31_000;
      readSnapshotMock.mockResolvedValue(makeHealthySnapshot(currentClockMs));
      jest
        .spyOn(historyStore, 'getOpenEvents')
        .mockRejectedValueOnce(new Error('disk-err'));
      const resPartial2 = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken2}`);
      expect(resPartial2.body.meta.historyState).toBe('ERROR');
      expect(resPartial2.body.data.overallStatus).toBe('CRITICAL');
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }, 30_000);

  it('Acceptance v2 #5, #6, #7: enforces integer core services total=4, migrator exitCode=0, upload UNKNOWN/STALE, overdue sinceUtc=19:08 WIB, release SHA validity, and strict output sanitization', async () => {
    const adminToken = signToken('user-admin');

    // #5: 0/0, 3/3, 4.5/4.5 MUST NOT be HEALTHY
    for (const pair of [
      [0, 0],
      [3, 3],
      [4.5, 4.5],
      [null, 4],
    ]) {
      currentClockMs += 31_000;
      const snap = makeHealthySnapshot(currentClockMs);
      snap.coreServicesRunning = pair[0];
      snap.coreServicesTotal = pair[1];
      readSnapshotMock.mockResolvedValueOnce(snap);
      const res = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(res.body.data.overallStatus).not.toBe('HEALTHY');
      expect(res.body.data.dimensions.services.status).toBe('UNKNOWN');
    }

    // #5: migrator COMPLETED without exitCode=0 -> UNKNOWN
    currentClockMs += 31_000;
    const snapMigNoCode = makeHealthySnapshot(currentClockMs);
    snapMigNoCode.oneShotJobs = [
      {
        logicalId: 'db-migrator',
        status: 'COMPLETED',
        exitCode: null,
        expectedOneShot: true,
      },
    ];
    readSnapshotMock.mockResolvedValueOnce(snapMigNoCode);
    const resMig = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resMig.body.data.dimensions.services.status).toBe('UNKNOWN');
    expect(resMig.body.data.overallStatus).not.toBe('HEALTHY');

    // #5: upload missing / UNKNOWN / STALE must affect composite services status
    for (const uploadVal of [
      null,
      {
        status: 'UNKNOWN',
        writable: true,
        measuredAt: new Date(currentClockMs - 1_000).toISOString(),
        validUntil: new Date(currentClockMs + 60_000).toISOString(),
      },
      {
        status: 'STALE',
        writable: true,
        measuredAt: new Date(currentClockMs - 1_000).toISOString(),
        validUntil: new Date(currentClockMs + 60_000).toISOString(),
      },
    ]) {
      currentClockMs += 31_000;
      const snap = makeHealthySnapshot(currentClockMs);
      snap.uploadReadinessEvidence = uploadVal;
      readSnapshotMock.mockResolvedValueOnce(snap);
      const res = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(res.body.data.overallStatus).not.toBe('HEALTHY');
      expect(['UNKNOWN', 'STALE']).toContain(
        res.body.data.dimensions.services.status,
      );
    }

    // #6: Backup otomatis 13:08 WIB (06:08Z), dievaluasi 19:20 WIB (12:20Z) -> overdue since 19:08 WIB (12:08Z)
    currentClockMs = Date.parse('2026-12-29T12:20:00.000Z');
    const snapOverdue = makeHealthySnapshot(currentClockMs);
    snapOverdue.backup = {
      evidenceComplete: true,
      backups: [
        {
          backupId: 'bkp-auto-1308',
          backupType: 'AUTOMATIC_6HR',
          createdAt: '2026-12-29T06:08:00.000Z',
          localStatus: 'VERIFIED',
          checksumValid: true,
          hmacValid: true,
        },
        {
          backupId: 'bkp-manual-1903',
          backupType: 'MANUAL_EXPLICIT',
          createdAt: '2026-12-29T12:03:00.000Z',
          localStatus: 'VERIFIED',
          checksumValid: true,
          hmacValid: true,
        },
      ],
      independentCopyProof: null,
    };
    readSnapshotMock.mockResolvedValueOnce(snapOverdue);
    const resOverdueExact = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resOverdueExact.body.data.topImpact.runbookRef).toBe(
      'RUNBOOK-BKP-AUTO-01',
    );
    expect(resOverdueExact.body.data.topImpact.sinceUtc).toBe(
      '2026-12-29T12:08:00.000Z',
    );

    // #7: Invalid release SHA with runningDigestMatch=MATCH MUST NOT be HEALTHY
    currentClockMs += 31_000;
    const snapBadSha = makeHealthySnapshot(currentClockMs);
    snapBadSha.release = {
      activePointerSha: 'not-a-valid-sha',
      releaseManifestSha: 'also-invalid',
      runningDigestMatch: 'MATCH',
    };
    readSnapshotMock.mockResolvedValueOnce(snapBadSha);
    const resBadSha = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resBadSha.body.data.dimensions.releaseIdentity.status).toBe(
      'UNKNOWN',
    );
    expect(resBadSha.body.data.overallStatus).not.toBe('HEALTHY');

    // #7: Events/Trends sanitize transaction numbers, raw logs, integrityState, capacityInfo
    jest.spyOn(historyStore, 'getEvents').mockResolvedValueOnce({
      items: [
        makeEvent({
          eventId: 'EVT-LEAK-CHECK',
          reason: 'Gagal TX-20261229-001 TypeError: boom',
          firstAction: 'Cek SELECT * FROM transactions WHERE id=1',
        }),
      ],
      totalItems: 1,
      retentionDays: 90,
      integrityState: 'EVIL_STATE' as 'OK',
      capacityInfo: {
        openCount: 1,
        resolvedCount: 0,
        droppedResolvedCount: 0,
        capacityOverflow: false,
        corruptRecordCount: 0,
        extraLeak: 'TX-20261229-999',
      } as unknown as {
        openCount: number;
        resolvedCount: number;
        droppedResolvedCount: number;
        capacityOverflow: boolean;
        corruptRecordCount: number;
      },
    });
    const resSanEv = await request(app.getHttpServer())
      .get('/api/admin/system-health/events')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resSanEv.body.meta.sourceState).toBe('INVALID_DATA');
    const serialized = JSON.stringify(resSanEv.body);
    expect(serialized).not.toContain('TX-20261229-001');
    expect(serialized).not.toContain('TX-20261229-999');
    expect(serialized).not.toContain('SELECT * FROM');
    expect(serialized).not.toContain('TypeError:');
  }, 30_000);

  it('Beeru final corrections #1-#6: end-to-end verification with real history store, P1 protection, GMS tx sanitization, overdue timing, detection delay, and dataQuality', async () => {
    const adminToken = signToken('user-admin');

    // #1 + #6: Real in-memory history store consistency between /events and /summary
    currentClockMs += 31_000;
    historyStore.seedEventsForIsolatedUse([
      makeEvent({ eventId: 'EVT-VALID-1', fingerprint: 'fp:valid-1' }),
      null as unknown as SystemHealthEventRecord,
    ]);
    readSnapshotMock.mockResolvedValueOnce(makeHealthySnapshot(currentClockMs));
    const [evCorruptRes, sumCorruptRes] = await Promise.all([
      request(app.getHttpServer())
        .get('/api/admin/system-health/events')
        .set('Authorization', `Bearer ${adminToken}`),
      request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`),
    ]);
    expect(evCorruptRes.body.meta.sourceState).toBe('INVALID_DATA');
    expect(sumCorruptRes.body.meta.historyState).toBe('INVALID_DATA');
    expect(sumCorruptRes.body.meta.dataQuality.corruptRecordCount).toBe(1);
    expect(sumCorruptRes.body.meta.dataQuality.overall).not.toBe('HEALTHY');
    expect(sumCorruptRes.body.data.overallStatus).not.toBe('HEALTHY');

    // #2: Partial corrupt read producing P2 with SAME fingerprint MUST NOT downgrade known P1
    historyStore.seedEventsForIsolatedUse([
      makeEvent({
        eventId: 'EVT-P1-ORIGIN',
        fingerprint: 'fp:same-fp-p1',
        priority: 'P1',
        state: 'OPEN',
        reason: 'Gangguan kritis awal.',
        firstDetectedAtUtc: new Date(currentClockMs - 120_000).toISOString(),
        incidentStartedAtUtc: new Date(currentClockMs - 125_000).toISOString(),
        detectedAtUtc: new Date(currentClockMs - 120_000).toISOString(),
      }),
    ]);
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce(makeHealthySnapshot(currentClockMs));
    const sumP1Establish = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(sumP1Establish.body.data.overallStatus).toBe('CRITICAL');
    expect(sumP1Establish.body.data.priority).toBe('P1');

    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce(makeHealthySnapshot(currentClockMs));
    jest.spyOn(historyStore, 'getOpenEvents').mockResolvedValueOnce([
      null as unknown as SystemHealthEventRecord,
      makeEvent({
        eventId: 'EVT-P2-DOWNGRADE',
        fingerprint: 'fp:same-fp-p1',
        priority: 'P2',
        state: 'OPEN',
        reason: 'Pembacaan parsial menghasilkan P2.',
        detectedAtUtc: new Date(currentClockMs - 10_000).toISOString(),
      }),
    ]);
    const sumP1Preserved = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(sumP1Preserved.body.meta.historyState).toBe('INVALID_DATA');
    expect(sumP1Preserved.body.meta.dataQuality.overall).not.toBe('HEALTHY');
    expect(sumP1Preserved.body.data.overallStatus).toBe('CRITICAL');
    expect(sumP1Preserved.body.data.priority).toBe('P1');
    expect(sumP1Preserved.body.data.topImpact.priority).toBe('P1');

    // Partial corrupt read returning P2 before P1 with same fingerprint keeps P1
    currentClockMs += 31_000;
    readSnapshotMock.mockResolvedValueOnce(makeHealthySnapshot(currentClockMs));
    jest.spyOn(historyStore, 'getOpenEvents').mockResolvedValueOnce([
      null as unknown as SystemHealthEventRecord,
      makeEvent({
        eventId: 'EVT-P2-FIRST',
        fingerprint: 'fp:dup-order',
        priority: 'P2',
        state: 'OPEN',
        reason: 'Peringatan.',
      }),
      makeEvent({
        eventId: 'EVT-P1-SECOND',
        fingerprint: 'fp:dup-order',
        priority: 'P1',
        state: 'OPEN',
        reason: 'Kritis setelah P2.',
      }),
    ]);
    const sumDupOrder = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(sumDupOrder.body.data.overallStatus).toBe('CRITICAL');
    expect(sumDupOrder.body.data.priority).toBe('P1');

    // #3: GMS-YYYYMMDD-XXXX must never leak through /summary, /events, or /trends
    currentClockMs += 31_000;
    const snapGmsLeak = makeHealthySnapshot(currentClockMs);
    snapGmsLeak.oneShotJobs = [
      {
        logicalId: 'job-GMS-20261229-0001',
        status: 'COMPLETED',
        exitCode: 0,
        expectedOneShot: true,
      },
    ];
    snapGmsLeak.backup.backups.push({
      backupId: 'bkp-GMS-20261229-0002',
      backupType: 'AUTOMATIC_6HR',
      createdAt: new Date(currentClockMs - 30 * 60 * 1000).toISOString(),
      localStatus: 'VERIFIED',
      checksumValid: true,
      hmacValid: true,
      hmacScope: 'scope GMS-20261229-0003',
    });
    snapGmsLeak.backup.backups[0].hmacScope = 'hmac GMS-20261229-0004';
    readSnapshotMock.mockResolvedValueOnce(snapGmsLeak);
    historyStore.seedEventsForIsolatedUse([
      makeEvent({
        eventId: 'EVT-GMS-CLEAN',
        fingerprint: 'fp:gms-clean',
        reason: 'Kesalahan GMS-20261229-0005',
        firstAction: 'Tinjau GMS-20261229-0006',
      }),
    ]);
    historyStore.seedSeriesForIsolatedUse([
      {
        logicalId: 'api-latency-p95',
        label: 'Latensi GMS-20261229-0007',
        unit: 'ms',
        sourceId: 'app-telemetry',
        points: [
          {
            measuredAtUtc: new Date(currentClockMs - 60_000).toISOString(),
            value: 55,
            trafficState: 'ACTIVE',
            sampleCount: 12,
            note: 'Lonjakan GMS-20261229-0008',
          },
        ],
      },
    ]);
    const [sumGmsRes, evGmsRes, trGmsRes] = await Promise.all([
      request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`),
      request(app.getHttpServer())
        .get('/api/admin/system-health/events')
        .set('Authorization', `Bearer ${adminToken}`),
      request(app.getHttpServer())
        .get('/api/admin/system-health/trends?range=24h')
        .set('Authorization', `Bearer ${adminToken}`),
    ]);
    const gmsPattern = /GMS-20261229-000[1-8]/i;
    expect(JSON.stringify(sumGmsRes.body)).not.toMatch(gmsPattern);
    expect(JSON.stringify(evGmsRes.body)).not.toMatch(gmsPattern);
    expect(JSON.stringify(trGmsRes.body)).not.toMatch(gmsPattern);

    // #4: Backup overdue exact scenario (old failed 11:20 WIB, auto OK 13:08 WIB, manual OK 19:03 WIB, eval 19:20 WIB)
    historyStore.seedEventsForIsolatedUse([]);
    currentClockMs = Date.parse('2026-12-29T12:20:00.000Z');
    const snapBeeruOverdue = makeHealthySnapshot(currentClockMs);
    snapBeeruOverdue.backup = {
      evidenceComplete: true,
      backups: [
        {
          backupId: 'bkp-old-fail-1120',
          backupType: 'AUTOMATIC_6HR',
          createdAt: '2026-12-29T04:20:00.000Z',
          localStatus: 'FAILED',
          checksumValid: null,
          hmacValid: null,
        },
        {
          backupId: 'bkp-auto-ok-1308',
          backupType: 'AUTOMATIC_6HR',
          createdAt: '2026-12-29T06:08:00.000Z',
          localStatus: 'VERIFIED',
          checksumValid: true,
          hmacValid: true,
        },
        {
          backupId: 'bkp-manual-ok-1903',
          backupType: 'MANUAL_EXPLICIT',
          createdAt: '2026-12-29T12:03:00.000Z',
          localStatus: 'VERIFIED',
          checksumValid: true,
          hmacValid: true,
        },
      ],
      independentCopyProof: null,
    };
    readSnapshotMock.mockResolvedValueOnce(snapBeeruOverdue);
    const resBeeruOverdue = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    const dp = resBeeruOverdue.body.data.dimensions.dataProtection;
    expect(dp.automaticSchedule.isOverdue).toBe(true);
    expect(dp.automaticSchedule.overdueMs).toBe(12 * 60 * 1000);
    expect(dp.latestValidLocalPoint.ageMs).toBe(17 * 60 * 1000);
    expect(resBeeruOverdue.body.data.priority).toBe('P2');
    expect(resBeeruOverdue.body.data.topImpact.priority).toBe('P2');
    expect(resBeeruOverdue.body.data.topImpact.sinceUtc).toBe(
      '2026-12-29T12:08:00.000Z',
    );
    expect(resBeeruOverdue.body.data.topImpact.runbookRef).toBe(
      'RUNBOOK-BKP-AUTO-01',
    );

    // #5: Recurring incident uses firstDetectedAtUtc for detectionDelaySec (10:00:00 -> 10:00:05 -> repeat 10:00:12 => 5s)
    historyStore.seedEventsForIsolatedUse([
      makeEvent({
        eventId: 'EVT-REPEAT-DELAY',
        fingerprint: 'fp:repeat-delay',
        incidentStartedAtUtc: '2026-12-29T10:00:00.000Z',
        firstDetectedAtUtc: '2026-12-29T10:00:05.000Z',
        detectedAtUtc: '2026-12-29T10:00:12.000Z',
        repeatCount: 3,
      }),
    ]);
    const resDelay = await request(app.getHttpServer())
      .get('/api/admin/system-health/events')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resDelay.body.data.items[0].detectionDelaySec).toMatchObject({
      known: true,
      value: 5,
      unit: 'seconds',
    });

    // #6: Incomplete backup evidence and rejected backup metadata MUST degrade meta.dataQuality.overall
    historyStore.seedEventsForIsolatedUse([]);
    currentClockMs += 31_000;
    const snapIncomplete = makeHealthySnapshot(currentClockMs);
    snapIncomplete.backup.evidenceComplete = false;
    readSnapshotMock.mockResolvedValueOnce(snapIncomplete);
    const resIncomplete = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resIncomplete.body.meta.dataQuality.overall).not.toBe('HEALTHY');

    currentClockMs += 31_000;
    const snapRejected = makeHealthySnapshot(currentClockMs);
    snapRejected.backup.backups.push({
      backupId: '',
      backupType: 'AUTOMATIC_6HR',
      createdAt: 'not-a-timestamp',
      localStatus: 'VERIFIED',
      checksumValid: true,
      hmacValid: true,
    });
    readSnapshotMock.mockResolvedValueOnce(snapRejected);
    const resRejected = await request(app.getHttpServer())
      .get('/api/admin/system-health/summary')
      .set('Authorization', `Bearer ${adminToken}`);
    expect(resRejected.body.meta.dataQuality.overall).not.toBe('HEALTHY');
    expect(
      resRejected.body.meta.dataQuality.rejectedBackupRecordCount,
    ).toBeGreaterThanOrEqual(1);

    // #2 via real FileSystemHealthHistoryStore + module DI: CORRUPT_STATE receiving INFO preserves P1 & CORRUPT_STATE
    await app.close();
    const corruptFsDir = fs.mkdtempSync(
      path.join(os.tmpdir(), 'gms-sh-beeru-corrupt-'),
    );
    try {
      const statePath = path.join(corruptFsDir, 'incidents-state.json');
      const journalPath = path.join(corruptFsDir, 'events-journal.jsonl');
      fs.writeFileSync(statePath, '{broken-json', 'utf8');
      fs.writeFileSync(
        journalPath,
        JSON.stringify({
          op: 'RECORD',
          event: makeEvent({
            eventId: 'EVT-FS-P1',
            fingerprint: 'fp:fs-p1',
            priority: 'P1',
            state: 'OPEN',
            reason: 'Gangguan P1 pada riwayat korup.',
          }),
        }) + '\n',
        'utf8',
      );
      process.env.SYSTEM_HEALTH_HISTORY_DIR = corruptFsDir;
      app = await buildTestApp({ useModuleHistoryStore: true });
      const fsStore = app.get<FileSystemHealthHistoryStore>(
        SYSTEM_HEALTH_HISTORY_STORE,
      );
      fsStore.recordEvent(
        makeEvent({
          eventId: 'EVT-FS-INFO',
          fingerprint: 'fp:fs-info',
          priority: 'INFO',
          state: 'OPEN',
          reason: 'Event informasi setelah korup.',
        }),
        currentClockMs,
      );
      readSnapshotMock.mockResolvedValueOnce(
        makeHealthySnapshot(currentClockMs),
      );
      const [resFsCorrupt, resFsEvents] = await Promise.all([
        request(app.getHttpServer())
          .get('/api/admin/system-health/summary')
          .set('Authorization', `Bearer ${adminToken}`),
        request(app.getHttpServer())
          .get('/api/admin/system-health/events')
          .set('Authorization', `Bearer ${adminToken}`),
      ]);
      expect(resFsEvents.body.meta.sourceState).toBe('CORRUPT_STATE');
      expect(resFsCorrupt.body.meta.historyState).toBe('CORRUPT_STATE');
      expect(
        resFsCorrupt.body.meta.dataQuality.corruptRecordCount,
      ).toBeGreaterThanOrEqual(1);
      expect(resFsCorrupt.body.meta.dataQuality.overall).not.toBe('HEALTHY');
      expect(resFsCorrupt.body.data.overallStatus).toBe('CRITICAL');
      expect(resFsCorrupt.body.data.priority).toBe('P1');
      expect(fs.readFileSync(statePath, 'utf8')).toBe('{broken-json');
    } finally {
      delete process.env.SYSTEM_HEALTH_HISTORY_DIR;
      fs.rmSync(corruptFsDir, { recursive: true, force: true });
    }
  }, 30_000);
});

function makeEvent(
  overrides: Partial<SystemHealthEventRecord> = {},
): SystemHealthEventRecord {
  return makeTestEvent(overrides);
}
