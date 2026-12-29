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
import { SystemHealthService } from './system-health.service';
import { InMemorySystemHealthHistoryStore } from './system-health-history.store';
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

describe('SystemHealth API (PR-2 read-only ADMIN endpoints)', () => {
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
  }): Promise<INestApplication> {
    mockLogAction = jest.fn().mockResolvedValue(true);
    readSnapshotMock = jest.fn().mockResolvedValue({
      sources: [],
      servicesStatus: 'UNKNOWN',
      backup: { backups: null, evidenceComplete: false },
    });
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
      .overrideProvider(SYSTEM_HEALTH_HISTORY_STORE)
      .useValue(historyStore)
      .overrideProvider(SYSTEM_HEALTH_CLOCK)
      .useValue(() => currentClockMs);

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

  describe('Feature flag SYSTEM_HEALTH_ENABLED (default false)', () => {
    it('returns HTTP 404 with no-store headers and never reads provider when flag is unset or false', async () => {
      delete process.env.SYSTEM_HEALTH_ENABLED;
      const adminToken = signToken('user-admin');

      for (const path of [
        '/api/admin/system-health/summary',
        '/api/admin/system-health/trends',
        '/api/admin/system-health/events',
      ]) {
        const res = await request(app.getHttpServer())
          .get(path)
          .set('Authorization', `Bearer ${adminToken}`);
        expect(res.status).toBe(404);
        expect(res.headers['cache-control']).toBe('no-store, private');
        expect(res.headers['pragma']).toBe('no-cache');
        expect(res.body.code).toBe('SYSTEM_HEALTH_DISABLED');
      }

      process.env.SYSTEM_HEALTH_ENABLED = 'false';
      const resFalse = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(resFalse.status).toBe(404);
      expect(readSnapshotMock).not.toHaveBeenCalled();
    });
  });

  describe('Server-side RBAC, read-only enforcement, and Cache-Control headers', () => {
    it('returns HTTP 401 for unauthenticated requests with no-store headers', async () => {
      for (const path of [
        '/api/admin/system-health/summary',
        '/api/admin/system-health/trends',
        '/api/admin/system-health/events',
      ]) {
        const res = await request(app.getHttpServer()).get(path);
        expect(res.status).toBe(401);
        expect(res.headers['cache-control']).toBe('no-store, private');
        expect(res.headers['pragma']).toBe('no-cache');
      }
    });

    it('returns HTTP 403 and logs ACCESS_DENIED for non-ADMIN roles', async () => {
      for (const userId of ['user-security', 'user-warehouse', 'user-qc']) {
        const token = signToken(userId);
        const res = await request(app.getHttpServer())
          .get('/api/admin/system-health/summary')
          .set('Authorization', `Bearer ${token}`);
        expect(res.status).toBe(403);
        expect(res.headers['cache-control']).toBe('no-store, private');
      }
      expect(mockLogAction).toHaveBeenCalledWith(
        expect.objectContaining({
          action: 'ACCESS_DENIED',
          status: 'FAILED',
        }),
      );
      expect(readSnapshotMock).not.toHaveBeenCalled();
    });

    it('returns HTTP 200 for ADMIN and rejects mutating HTTP verbs (strict GET-only)', async () => {
      const adminToken = signToken('user-admin');
      const ok = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(ok.status).toBe(200);
      expect(ok.headers['cache-control']).toBe('no-store, private');
      expect(ok.headers['pragma']).toBe('no-cache');
      expect(ok.body.meta.readOnly).toBe(true);

      for (const method of ['post', 'put', 'patch', 'delete'] as const) {
        const writeRes = await request(app.getHttpServer())
          [method]('/api/admin/system-health/events/EVT-1/ack')
          .set('Authorization', `Bearer ${adminToken}`);
        expect(writeRes.status).toBe(404);
      }
    });
  });

  describe('Default unconfigured provider & honest UNKNOWN/STALE reporting', () => {
    it('reports honest UNKNOWN across unconfigured default provider without connecting any collector', async () => {
      await app.close();
      app = await buildTestApp({ useDefaultProvider: true });
      const adminToken = signToken('user-admin');

      const summary = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(summary.status).toBe(200);
      expect(summary.body.data.overallStatus).toBe('UNKNOWN');
      expect(summary.body.data.dimensions.services.status).toBe('UNKNOWN');
      expect(summary.body.data.dimensions.dataProtection.status).toBe(
        'UNKNOWN',
      );
      expect(
        summary.body.data.dimensions.dataProtection.independentCopy.label,
      ).toBe('Belum terbukti');
      expect(summary.body.meta.dataQuality.missingCriticalSourceIds).toEqual([
        'app-telemetry',
        'windows-host-collector',
        'external-user-probe',
      ]);

      const trends = await request(app.getHttpServer())
        .get('/api/admin/system-health/trends?range=24h')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(trends.status).toBe(200);
      expect(trends.body.meta.availableFromUtc).toBeNull();
      expect(trends.body.data.series).toEqual([]);

      const events = await request(app.getHttpServer())
        .get('/api/admin/system-health/events')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(events.status).toBe(200);
      expect(events.body.meta.pagination.totalItems).toBe(0);
      expect(events.body.meta.pagination.totalPages).toBe(0);
      expect(events.body.meta.actionsDeferred).toEqual([
        'ACKNOWLEDGE',
        'RESOLVE',
      ]);
    });

    it('reports STALE when critical sources are expired and degrades corrupted or slow sources to UNKNOWN without 500', async () => {
      const adminToken = signToken('user-admin');
      readSnapshotMock.mockResolvedValueOnce({
        servicesStatus: 'HEALTHY',
        coreServicesRunning: 4,
        coreServicesTotal: 4,
        sources: [
          {
            sourceId: 'app-telemetry',
            measuredAt: '2026-12-29T12:00:00.000Z',
            maxAgeMs: 60_000,
          },
          {
            sourceId: 'windows-host-collector',
            measuredAt: '2026-12-29T12:00:00.000Z',
            maxAgeMs: 60_000,
          },
          {
            sourceId: 'external-user-probe',
            measuredAt: '2026-12-29T12:00:00.000Z',
            maxAgeMs: 60_000,
          },
        ],
        backup: {
          evidenceComplete: true,
          backups: [
            {
              backupId: 'BKP-OK',
              backupType: 'AUTOMATIC_6HR',
              createdAt: '2026-12-29T11:00:00.000Z',
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
          ],
          independentCopyProof: {
            backupId: 'BKP-OK',
            sourceCreatedAt: '2026-12-29T11:00:00.000Z',
            itLocationClassification: 'SEPARATE_PHYSICAL_LOCATION',
            destinationIntegrityStatus: 'VERIFIED',
            verifiedAt: '2026-12-29T11:05:00.000Z',
          },
        },
        traffic: { businessRequestCount: 0, probeRequestCount: 5 },
      });

      const staleRes = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(staleRes.status).toBe(200);
      expect(staleRes.body.data.overallStatus).toBe('STALE');
      expect(
        staleRes.body.data.dimensions.services.apiLatencyP95.trafficState,
      ).toBe('NO_TRAFFIC');
      expect(staleRes.body.data.dimensions.services.apiLatencyP95.value).toBe(
        null,
      );

      // Advance past cache TTL and return corrupted non-object snapshot
      currentClockMs += 31_000;
      readSnapshotMock.mockResolvedValueOnce('corrupted-json');
      const badRes = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(badRes.status).toBe(200);
      expect(badRes.body.meta.sourceState).toBe('INVALID_SNAPSHOT');
      expect(badRes.body.data.overallStatus).toBe('UNKNOWN');

      // Advance past cache TTL and simulate slow source exceeding timeout (150ms)
      currentClockMs += 31_000;
      let slowTimer: NodeJS.Timeout | undefined;
      readSnapshotMock.mockImplementationOnce(
        () =>
          new Promise((resolve) => {
            slowTimer = setTimeout(() => resolve({}), 500);
          }),
      );
      const slowRes = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      if (slowTimer) clearTimeout(slowTimer);
      expect(slowRes.status).toBe(200);
      expect(slowRes.body.meta.sourceState).toBe('TIMEOUT');
      expect(slowRes.body.data.overallStatus).toBe('UNKNOWN');

      // Advance past cache TTL and simulate provider exception
      currentClockMs += 31_000;
      readSnapshotMock.mockRejectedValueOnce(
        new Error('secret-db-password-leak'),
      );
      const errRes = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(errRes.status).toBe(200);
      expect(errRes.body.meta.sourceState).toBe('ERROR');
      expect(JSON.stringify(errRes.body)).not.toContain(
        'secret-db-password-leak',
      );
    });
  });

  describe('Sensitive data protection, isolated summary cache, pagination & retention', () => {
    it('strips secrets, raw logs, internal paths, and transaction PII via strict allowlists', async () => {
      const adminToken = signToken('user-admin');
      readSnapshotMock.mockResolvedValueOnce({
        DATABASE_URL: 'postgresql://fake:secret@host/db',
        password: 'super-secret-password',
        jwtToken: 'eyJfake.token.here',
        rawLog: 'ERROR internal path',
        plateNumber: 'B 1234 XYZ',
        driverName: 'Driver Secret',
        sources: [
          {
            sourceId: 'app-telemetry',
            measuredAt: '2026-12-29T12:19:50.000Z',
            maxAgeMs: 120_000,
            internalHostPath: '/secret/host/path',
          },
        ],
        backup: {
          evidenceComplete: true,
          backups: [],
          secretKey: 'do-not-expose',
        },
        release: {
          activePointerSha: 'f29aaf11a2ac1f655c7860a8fbeecbe9af3124e0',
          releaseManifestSha: 'f29aaf11a2ac1f655c7860a8fbeecbe9af3124e0',
          runningDigestMatch: 'MATCH',
          envDump: 'SECRET=abc',
        },
      });

      historyStore.seedEventsForIsolatedUse([
        {
          ...makeTestEvent(),
          rawStack: 'stack-trace-secret',
          driverPhone: '08123456789',
        } as any,
      ]);

      const summary = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      const events = await request(app.getHttpServer())
        .get('/api/admin/system-health/events')
        .set('Authorization', `Bearer ${adminToken}`);

      const combined = JSON.stringify({
        summary: summary.body,
        events: events.body,
      });
      for (const forbidden of [
        'super-secret-password',
        'postgresql://fake',
        'eyJfake.token.here',
        '/secret/host/path',
        'B 1234 XYZ',
        'Driver Secret',
        'do-not-expose',
        'SECRET=abc',
        'stack-trace-secret',
        '08123456789',
      ]) {
        expect(combined).not.toContain(forbidden);
      }
    });

    it('isolates summary TTL cache from trends and events history store', async () => {
      const adminToken = signToken('user-admin');
      const first = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      const second = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);

      expect(first.body.meta.cached).toBe(false);
      expect(second.body.meta.cached).toBe(true);
      expect(readSnapshotMock).toHaveBeenCalledTimes(1);

      // Update separate history store AFTER summary is cached; trends & events must reflect immediately!
      historyStore.seedEventsForIsolatedUse([
        makeTestEvent({
          eventId: 'EVT-LIVE-1',
          priority: 'P1',
          incidentStartedAtUtc: null, // unknown start -> detectionDelaySec must be null
        }),
      ]);
      historyStore.seedSeriesForIsolatedUse([
        {
          logicalId: 'api-latency-p95',
          label: 'Latensi API P95',
          unit: 'ms',
          storageLayer: 'APPLICATION',
          sourceId: 'app-telemetry',
          points: [
            {
              measuredAtUtc: '2026-12-29T12:15:00.000Z',
              value: 184,
              trafficState: 'ACTIVE',
              sampleCount: 40,
            },
          ],
        },
      ]);

      const events = await request(app.getHttpServer())
        .get('/api/admin/system-health/events')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(events.body.data.items).toHaveLength(1);
      expect(events.body.data.items[0].eventId).toBe('EVT-LIVE-1');
      expect(events.body.data.items[0].detectionDelaySec).toMatchObject({
        value: null,
        known: false,
      });
      expect(events.body.data.items[0].officerResponseSec).toMatchObject({
        value: null,
        known: false,
      });

      const trends = await request(app.getHttpServer())
        .get('/api/admin/system-health/trends?range=1h')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(trends.body.meta.availableFromUtc).toBe(
        '2026-12-29T12:15:00.000Z',
      );
      expect(trends.body.data.series[0].points).toHaveLength(1);

      // Summary cache STILL isolated until TTL expires
      expect(readSnapshotMock).toHaveBeenCalledTimes(1);
      currentClockMs += 31_000;
      const afterTtl = await request(app.getHttpServer())
        .get('/api/admin/system-health/summary')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(afterTtl.body.meta.cached).toBe(false);
      expect(readSnapshotMock).toHaveBeenCalledTimes(2);
      // Proven P1 event preserved even when monitoring sources send nothing
      expect(afterTtl.body.data.overallStatus).toBe('CRITICAL');
      expect(afterTtl.body.data.priority).toBe('P1');
    });

    it('enforces strict query validation, pagination, and 90-day retention (keeping OPEN incidents)', async () => {
      const adminToken = signToken('user-admin');
      historyStore.seedEventsForIsolatedUse([
        makeTestEvent({
          eventId: 'EVT-OPEN-OLD',
          priority: 'P1',
          state: 'OPEN',
          detectedAtUtc: '2026-08-01T00:00:00.000Z', // > 90 days, OPEN -> retained!
        }),
        makeTestEvent({
          eventId: 'EVT-RESOLVED-EXPIRED',
          priority: 'INFO',
          state: 'RESOLVED',
          detectedAtUtc: '2026-08-01T00:00:00.000Z', // > 90 days, RESOLVED -> pruned!
        }),
        makeTestEvent({
          eventId: 'EVT-OPEN-P2',
          priority: 'P2',
          state: 'OPEN',
          detectedAtUtc: '2026-12-29T12:00:00.000Z',
        }),
        makeTestEvent({
          eventId: 'EVT-RESOLVED-RECENT',
          priority: 'INFO',
          state: 'RESOLVED',
          detectedAtUtc: '2026-12-28T12:00:00.000Z',
        }),
      ]);

      const page1 = await request(app.getHttpServer())
        .get('/api/admin/system-health/events?page=1&limit=2&status=ALL')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(page1.status).toBe(200);
      expect(page1.body.meta.pagination).toEqual({
        page: 1,
        limit: 2,
        maxLimit: 100,
        totalItems: 3, // Expired RESOLVED pruned
        totalPages: 2,
      });
      expect(page1.body.data.items.map((i: any) => i.eventId)).toEqual([
        'EVT-OPEN-OLD',
        'EVT-OPEN-P2',
      ]);

      const badLimit = await request(app.getHttpServer())
        .get('/api/admin/system-health/events?limit=101')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(badLimit.status).toBe(400);

      const badPage = await request(app.getHttpServer())
        .get('/api/admin/system-health/events?page=0')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(badPage.status).toBe(400);

      const badRange = await request(app.getHttpServer())
        .get('/api/admin/system-health/trends?range=99d')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(badRange.status).toBe(400);

      const unknownParam = await request(app.getHttpServer())
        .get('/api/admin/system-health/events?exec=whoami')
        .set('Authorization', `Bearer ${adminToken}`);
      expect(unknownParam.status).toBe(400);
    });

    it('gracefully returns empty fallback on slow/failing historyStore calls', async () => {
      const svc = app.get(SystemHealthService);
      jest
        .spyOn(historyStore, 'getTrends')
        .mockRejectedValueOnce(new Error('boom'));
      jest
        .spyOn(historyStore, 'getEvents')
        .mockRejectedValueOnce(new Error('boom'));

      const trends = await svc.getTrends({ range: '6h' });
      const events = await svc.getEvents({ page: 1, limit: 10, status: 'ALL' });
      expect(trends.meta.sourceState).toBe('ERROR');
      expect(trends.data.series).toEqual([]);
      expect(events.meta.sourceState).toBe('ERROR');
      expect(events.data.items).toEqual([]);
    });
  });
});
