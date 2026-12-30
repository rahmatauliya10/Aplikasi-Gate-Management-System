import * as fs from 'fs';
import * as os from 'os';
import * as path from 'path';
import { FileSystemHealthHistoryStore } from './system-health-file-history.store';
import {
  InMemorySystemHealthHistoryStore,
  deduplicateAndCapEvents,
} from './system-health-history.store';
import {
  isSensitiveText,
  safeFiniteNumber,
  sanitizeBackupArray,
  sanitizeCapacityInfo,
  sanitizeControlledText,
  sanitizeGitSha,
  sanitizeHealthStatus,
  sanitizeHistoryStoreState,
  sanitizeIdentifier,
  sanitizePic,
  sanitizeRunbookRef,
  sanitizeUnit,
  validateAndNormalizeEventRecord,
  validateAndNormalizeTrendSeries,
} from './system-health-sanitizer.util';
import {
  SYSTEM_HEALTH_MAX_OPEN_EVENTS,
  SYSTEM_HEALTH_MAX_TREND_SERIES,
  type SystemHealthEventRecord,
  type SystemHealthTrendSeriesRecord,
} from './system-health.types';

const EVAL_NOW_UTC = '2026-12-29T12:20:00.000Z';
const EVAL_NOW_MS = Date.parse(EVAL_NOW_UTC);

function makeEvent(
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
    repeatCount: 1,
    pic: 'IT Infrastructure',
    firstAction: 'Periksa log jadwal backup otomatis.',
    runbookRef: 'RUNBOOK-BKP-AUTO-01',
    ...overrides,
  };
}

describe('PR-2 Persistence, Capacity, Sanitizer & Trend Normalization', () => {
  describe('Finding #4: FileSystemHealthHistoryStore restart & recovery', () => {
    let tempDir: string;

    beforeEach(() => {
      tempDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gms-sh-test-'));
    });

    afterEach(() => {
      fs.rmSync(tempDir, { recursive: true, force: true });
    });

    it('persists OPEN incidents across restart with atomic snapshot & append-only journal', async () => {
      const writer = new FileSystemHealthHistoryStore(tempDir);
      const first = writer.recordEvent(
        makeEvent({
          eventId: 'EVT-P1-1',
          fingerprint: 'backup:integrity:primary',
          priority: 'P1',
          firstDetectedAtUtc: '2026-12-29T10:00:00.000Z',
          detectedAtUtc: '2026-12-29T10:00:00.000Z',
          repeatCount: 1,
        }),
        EVAL_NOW_MS,
      );
      expect(first).not.toBeNull();
      writer.recordEvent(
        makeEvent({
          eventId: 'EVT-P1-2',
          fingerprint: 'backup:integrity:primary',
          priority: 'P1',
          firstDetectedAtUtc: '2026-12-29T11:00:00.000Z',
          detectedAtUtc: '2026-12-29T11:00:00.000Z',
          repeatCount: 2,
        }),
        EVAL_NOW_MS,
      );
      expect(writer.getIntegrityState()).toBe('OK');
      expect(writer.recordEvent(null as any, EVAL_NOW_MS)).toBeNull();

      // Simulate process restart with a brand new store instance
      const restarted = new FileSystemHealthHistoryStore(tempDir);
      expect(restarted.loadFromDisk(EVAL_NOW_MS)).toBe('OK');

      const open = await restarted.getOpenEvents(EVAL_NOW_MS);
      expect(open).toHaveLength(1);
      expect(open[0].fingerprint).toBe('backup:integrity:primary');
      expect(open[0].priority).toBe('P1');
      expect(open[0].firstDetectedAtUtc).toBe('2026-12-29T10:00:00.000Z');
      expect(open[0].repeatCount).toBeGreaterThanOrEqual(3);

      // Verify GET reads perform zero filesystem writes (state & journal unchanged)
      const statePath = path.join(tempDir, 'incidents-state.json');
      const journalPath = path.join(tempDir, 'events-journal.jsonl');
      const filesBefore = fs.readdirSync(tempDir).sort();
      const stateBefore = fs.readFileSync(statePath, 'utf8');
      const journalBefore = fs.readFileSync(journalPath, 'utf8');
      await restarted.getEvents(
        { page: 1, limit: 10, status: 'ALL' },
        EVAL_NOW_MS,
      );
      await restarted.getTrends('24h', EVAL_NOW_MS);
      expect(fs.readdirSync(tempDir).sort()).toEqual(filesBefore);
      expect(fs.readFileSync(statePath, 'utf8')).toBe(stateBefore);
      expect(fs.readFileSync(journalPath, 'utf8')).toBe(journalBefore);
    });

    it('marks missing or corrupt state/journal honestly and never treats them as healthy', () => {
      const missingStore = new FileSystemHealthHistoryStore(tempDir);
      expect(missingStore.loadFromDisk(EVAL_NOW_MS)).toBe('MISSING_STATE');

      fs.writeFileSync(
        path.join(tempDir, 'incidents-state.json'),
        '{not-json',
        'utf8',
      );
      const corruptJson = new FileSystemHealthHistoryStore(tempDir);
      expect(corruptJson.loadFromDisk(EVAL_NOW_MS)).toBe('CORRUPT_STATE');

      fs.writeFileSync(
        path.join(tempDir, 'incidents-state.json'),
        JSON.stringify({
          schemaVersion: '1.0.0',
          savedAtUtc: EVAL_NOW_UTC,
          events: [null],
        }),
        'utf8',
      );
      fs.writeFileSync(
        path.join(tempDir, 'events-journal.jsonl'),
        [
          'bad-json-line',
          JSON.stringify({ op: 'RECORD', event: null }),
          JSON.stringify({ op: 'RECORD', event: makeEvent({ eventId: 'E1' }) }),
          JSON.stringify({
            op: 'REPEAT',
            event: makeEvent({
              eventId: 'E1',
              firstDetectedAtUtc: '2026-12-29T09:00:00.000Z',
              repeatCount: 5,
            }),
          }),
        ].join('\n'),
        'utf8',
      );
      const corruptItems = new FileSystemHealthHistoryStore(tempDir);
      expect(corruptItems.loadFromDisk(EVAL_NOW_MS)).toBe('CORRUPT_STATE');
    });
  });

  describe('Finding #5: Capacity limits & P1 preservation over 500 events', () => {
    it('never drops OPEN P1 events even when more than 500 events exist', () => {
      const list: SystemHealthEventRecord[] = [];
      for (let i = 0; i < 504; i += 1) {
        list.push(
          makeEvent({
            eventId: `EVT-P2-${i}`,
            fingerprint: `fp:p2:${i}`,
            priority: 'P2',
            state: 'OPEN',
            detectedAtUtc: '2026-12-29T12:00:00.000Z',
          }),
        );
      }
      // Place P1 at position 505 (beyond the old slice(0, 500) cap!)
      list.push(
        makeEvent({
          eventId: 'EVT-P1-LATE-505',
          fingerprint: 'fp:p1:critical',
          priority: 'P1',
          state: 'OPEN',
          detectedAtUtc: '2026-12-29T12:19:00.000Z',
        }),
      );

      const { events, capacityInfo } = deduplicateAndCapEvents(
        list,
        EVAL_NOW_MS,
        90,
      );
      expect(capacityInfo.capacityOverflow).toBe(true);
      expect(capacityInfo.openCount).toBe(SYSTEM_HEALTH_MAX_OPEN_EVENTS);
      expect(events.some((e) => e.eventId === 'EVT-P1-LATE-505')).toBe(true);
    });

    it('deduplicates repeated OPEN fingerprints and caps trend series count', async () => {
      const store = new InMemorySystemHealthHistoryStore();
      store.seedEventsForIsolatedUse([
        makeEvent({
          eventId: 'EVT-DUP-1',
          fingerprint: 'fp:same',
          priority: 'P2',
          firstDetectedAtUtc: '2026-12-29T10:00:00.000Z',
          repeatCount: 2,
        }),
        makeEvent({
          eventId: 'EVT-DUP-2',
          fingerprint: 'fp:same',
          priority: 'P1',
          firstDetectedAtUtc: '2026-12-29T11:00:00.000Z',
          repeatCount: 3,
        }),
        null as any,
      ]);

      const res = await store.getEvents(
        { page: 1, limit: 20, status: 'OPEN', priority: 'P1' },
        EVAL_NOW_MS,
      );
      expect(res.integrityState).toBe('INVALID_DATA');
      expect(res.items).toHaveLength(1);
      expect(res.items[0].priority).toBe('P1');
      expect(res.items[0].firstDetectedAtUtc).toBe('2026-12-29T10:00:00.000Z');
      expect(res.items[0].repeatCount).toBe(5);

      const manySeries: SystemHealthTrendSeriesRecord[] = [];
      for (let i = 0; i < SYSTEM_HEALTH_MAX_TREND_SERIES + 5; i += 1) {
        manySeries.push({
          logicalId: `series-${i}`,
          label: `Series ${i}`,
          unit: 'ms',
          sourceId: 'app-telemetry',
          points: [
            {
              measuredAtUtc: '2026-12-29T12:15:00.000Z',
              value: i,
              trafficState: 'ACTIVE',
              sampleCount: 1,
            },
          ],
        });
      }
      store.seedSeriesForIsolatedUse(manySeries);
      const trends = await store.getTrends('1h', EVAL_NOW_MS);
      expect(trends.series).toHaveLength(SYSTEM_HEALTH_MAX_TREND_SERIES);
      expect(trends.capacityInfo.droppedTrendSeriesCount).toBe(5);
      expect(trends.capacityInfo.capacityOverflow).toBe(true);

      // Cover resolved retention pruning + >500 resolved cap + per-series & global trend point caps
      const resolvedBatch: SystemHealthEventRecord[] = [
        makeEvent({
          eventId: 'EVT-RES-EXPIRED',
          fingerprint: 'fp:exp',
          state: 'RESOLVED',
          detectedAtUtc: '2026-08-01T00:00:00.000Z',
        }),
      ];
      for (let i = 0; i < 505; i += 1) {
        resolvedBatch.push(
          makeEvent({
            eventId: `EVT-RES-${i}`,
            fingerprint: `fp:res:${i}`,
            state: 'RESOLVED',
            detectedAtUtc: '2026-12-28T12:00:00.000Z',
          }),
        );
      }
      const resCap = deduplicateAndCapEvents(resolvedBatch, EVAL_NOW_MS, 90);
      expect(resCap.capacityInfo.resolvedCount).toBe(500);
      expect(resCap.capacityInfo.droppedResolvedCount).toBe(5);

      const bigPoints = Array.from({ length: 1_010 }, (_, idx) => ({
        measuredAtUtc: new Date(EVAL_NOW_MS - idx * 1_000).toISOString(),
        value: idx,
        trafficState: 'ACTIVE' as const,
        sampleCount: 1,
      }));
      const globalCapSeries: SystemHealthTrendSeriesRecord[] = [];
      for (let s = 0; s < 12; s += 1) {
        globalCapSeries.push({
          logicalId: `cap-s-${s}`,
          label: `Cap ${s}`,
          unit: 'ms',
          sourceId: 'app-telemetry',
          points: bigPoints,
        });
      }
      store.seedSeriesForIsolatedUse(globalCapSeries);
      const capTrends = await store.getTrends('24h', EVAL_NOW_MS);
      expect(capTrends.capacityInfo.totalTrendPoints).toBe(10_000);
      expect(capTrends.capacityInfo.droppedTrendPointsCount).toBeGreaterThan(0);

      // Cover invalid schema version and invalid storageLayer/fromMs branches
      const badSchemaDir = fs.mkdtempSync(
        path.join(os.tmpdir(), 'gms-sh-bad-'),
      );
      try {
        const badSchema = new FileSystemHealthHistoryStore(badSchemaDir);
        expect(badSchema.loadFromDisk(EVAL_NOW_MS)).toBe('MISSING_STATE');
      } finally {
        fs.rmSync(badSchemaDir, { recursive: true, force: true });
      }
      expect(
        validateAndNormalizeTrendSeries(
          {
            logicalId: 'x',
            sourceId: 's',
            storageLayer: 'UNKNOWN_LAYER',
            points: [
              {
                measuredAtUtc: '2026-12-29T10:00:00.000Z',
                receivedAtUtc: '2026-12-29T10:00:01.000Z',
                validUntilUtc: '2026-12-29T12:00:00.000Z',
                value: 1,
                noteCode: 'NO_TRAFFIC',
                trafficState: 'ACTIVE',
                sampleCount: 2,
              },
            ],
          },
          EVAL_NOW_MS,
          Date.parse('2026-12-29T11:00:00.000Z'),
        ).series?.points,
      ).toEqual([]);
    });
  });

  describe('Findings #6, #9, #10, #11: Sanitizer & Trend normalization', () => {
    it('rejects sensitive content inside allowed string fields and validates formats (#9)', () => {
      expect(isSensitiveText('postgresql://u:p@host/db')).toBe(true);
      expect(isSensitiveText('password=abc')).toBe(true);
      expect(isSensitiveText('C:\\Users\\secret')).toBe(true);
      expect(isSensitiveText('/etc/passwd')).toBe(true);
      expect(isSensitiveText('admin@example.test')).toBe(true);
      expect(isSensitiveText('081234567890')).toBe(true);
      expect(isSensitiveText('192.168.1.10')).toBe(true);
      expect(isSensitiveText('Backup otomatis terlambat')).toBe(false);

      expect(sanitizeIdentifier('../etc/passwd')).toBeNull();
      expect(sanitizeIdentifier('valid-id_01:ok')).toBe('valid-id_01:ok');
      expect(sanitizeGitSha('SECRET=abc')).toBeNull();
      expect(sanitizeGitSha('f29aaf11a2ac1f655c7860a8fbeecbe9af3124e0')).toBe(
        'f29aaf11a2ac1f655c7860a8fbeecbe9af3124e0',
      );
      expect(sanitizeUnit('drop-table')).toBe('none');
      expect(sanitizeUnit('ms')).toBe('ms');
      expect(sanitizePic('admin@internal')).toBe('UNASSIGNED');
      expect(sanitizePic('DBA')).toBe('DBA');
      expect(sanitizeRunbookRef('bad ref')).toBeNull();
      expect(sanitizeRunbookRef('RUNBOOK-BKP-01')).toBe('RUNBOOK-BKP-01');
      expect(
        sanitizeControlledText(
          'leak password=123',
          'BACKUP_AUTO_OVERDUE',
          null,
        ),
      ).toBe('Jadwal backup otomatis melewati batas 6 jam.');
      expect(
        sanitizeControlledText('leak password=123', null, 'FALLBACK'),
      ).toBe('FALLBACK');
    });

    it('rejects malformed backup records strictly without silent dropping (#6)', () => {
      expect(sanitizeBackupArray([null], EVAL_NOW_MS)).toEqual({
        backups: [],
        invalidRecordCount: 1,
      });
      expect(sanitizeBackupArray('bad', EVAL_NOW_MS)).toEqual({
        backups: null,
        invalidRecordCount: 1,
      });
      expect(
        sanitizeBackupArray(
          [
            {
              backupId: 'BKP-OK',
              backupType: 'AUTOMATIC_6HR',
              createdAt: '2026-12-29T11:00:00.000Z',
              localStatus: 'VERIFIED',
              checksumValid: true,
              hmacValid: true,
            },
            {
              backupId: 'BKP-BAD-TYPE',
              backupType: 'BOGUS',
              createdAt: '2026-12-29T11:00:00.000Z',
              localStatus: 'VERIFIED',
            },
          ],
          EVAL_NOW_MS,
        ),
      ).toMatchObject({ invalidRecordCount: 1 });
    });

    it('enforces NO_TRAFFIC/sampleCount=0 => null, probe exclusion, sorting, and deterministic dedup (#11)', () => {
      const normalized = validateAndNormalizeTrendSeries(
        {
          logicalId: 'api-latency-p95',
          label: 'Latensi P95',
          unit: 'ms',
          storageLayer: 'APPLICATION',
          sourceId: 'app-telemetry',
          points: [
            {
              measuredAtUtc: '2026-12-29T12:15:00.000Z',
              value: 184,
              trafficState: 'NO_TRAFFIC',
              sampleCount: 0,
            },
            {
              measuredAtUtc: '2026-12-29T12:10:00.000Z',
              value: 0,
              trafficState: 'ACTIVE',
              sampleCount: 3,
              sequence: 1,
            },
            {
              measuredAtUtc: '2026-12-29T12:10:00.000Z',
              value: 42,
              trafficState: 'ACTIVE',
              sampleCount: 3,
              sequence: 2,
            },
            {
              measuredAtUtc: '2026-12-29T12:10:00.000Z',
              value: 999,
              trafficState: 'ACTIVE',
              sampleCount: 3,
              sequence: 1, // Older seq -> ignored deterministically
            },
            {
              measuredAtUtc: '2026-12-29T12:12:00.000Z',
              value: 5,
              isProbe: true, // Excluded!
            },
            {
              measuredAtUtc: '2026-12-29T12:13:00.000Z',
              value: -10, // Negative latency -> null + corrupt count
              trafficState: 'ACTIVE',
              sampleCount: 2,
            },
            null,
            { measuredAtUtc: 'invalid-ts', value: 1 },
          ],
        },
        EVAL_NOW_MS,
      );

      expect(normalized.corruptPointCount).toBe(3);
      expect(normalized.series?.points).toHaveLength(3);
      // Sorted ascending by measuredAtUtc
      expect(normalized.series?.points.map((p) => p.measuredAtUtc)).toEqual([
        '2026-12-29T12:10:00.000Z',
        '2026-12-29T12:13:00.000Z',
        '2026-12-29T12:15:00.000Z',
      ]);
      expect(normalized.series?.points[0].value).toBe(42);
      expect(normalized.series?.points[1].value).toBeNull();
      expect(normalized.series?.points[2].value).toBeNull();
      expect(normalized.series?.points[2].trafficState).toBe('NO_TRAFFIC');

      expect(validateAndNormalizeEventRecord(null, EVAL_NOW_MS)).toBeNull();
      expect(
        validateAndNormalizeTrendSeries(null, EVAL_NOW_MS).series,
      ).toBeNull();
    });

    it('covers remaining edge branches in file store, history store, and sanitizer', async () => {
      // File store: schemaVersion mismatch, bad journal entry, bad JSON, journal-only recovery & merge
      const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gms-sh-edge-'));
      try {
        const statePath = path.join(dir, 'incidents-state.json');
        const journalPath = path.join(dir, 'events-journal.jsonl');

        fs.writeFileSync(
          statePath,
          JSON.stringify({ schemaVersion: '9.9.9', events: [] }),
        );
        const s1 = new FileSystemHealthHistoryStore(dir);
        expect(s1.loadFromDisk(EVAL_NOW_MS)).toBe('CORRUPT_STATE');

        fs.writeFileSync(
          statePath,
          JSON.stringify({
            schemaVersion: '1.0.0',
            events: [makeEvent({ eventId: 'E1', fingerprint: 'fp:j1' })],
          }),
        );
        fs.writeFileSync(
          journalPath,
          [
            JSON.stringify({
              op: 'REPEAT',
              event: makeEvent({
                eventId: 'E1',
                fingerprint: 'fp:j1',
                firstDetectedAtUtc: '2026-12-29T10:00:00.000Z',
                repeatCount: 5,
              }),
            }),
            JSON.stringify({
              op: 'REPEAT',
              event: makeEvent({
                eventId: 'E1',
                fingerprint: 'fp:j1',
                firstDetectedAtUtc: '2026-12-29T11:30:00.000Z',
                repeatCount: 2,
              }),
            }),
            JSON.stringify({
              op: 'RECORD',
              event: makeEvent({ eventId: 'E2', fingerprint: 'fp:j2' }),
            }),
            JSON.stringify({ op: 'BAD_EVENT', event: null }),
            JSON.stringify({ bad: true }),
            '{not-json',
          ].join('\n'),
        );
        const s2 = new FileSystemHealthHistoryStore(dir);
        expect(s2.loadFromDisk(EVAL_NOW_MS)).toBe('CORRUPT_STATE');
        const ev2 = await s2.getOpenEvents(EVAL_NOW_MS);
        const merged = ev2.find((e) => e.fingerprint === 'fp:j1');
        expect(merged?.repeatCount).toBe(5);
        expect(merged?.firstDetectedAtUtc).toBe('2026-12-29T10:00:00.000Z');
        expect(ev2.some((e) => e.fingerprint === 'fp:j2')).toBe(true);

        // EISDIR on journal path exercises outer journal read catch
        const badJournalDir = fs.mkdtempSync(
          path.join(os.tmpdir(), 'gms-sh-jdir-'),
        );
        try {
          fs.mkdirSync(path.join(badJournalDir, 'events-journal.jsonl'));
          const s3 = new FileSystemHealthHistoryStore(badJournalDir);
          expect(s3.loadFromDisk(EVAL_NOW_MS)).toBe('CORRUPT_STATE');
        } finally {
          fs.rmSync(badJournalDir, { recursive: true, force: true });
        }

        // recordEvent on expired RESOLVED event returns normalized fallback
        const oldRes = s2.recordEvent(
          makeEvent({
            eventId: 'E-OLD',
            fingerprint: 'fp:old-res',
            state: 'RESOLVED',
            detectedAtUtc: '2025-01-01T00:00:00.000Z',
          }),
          EVAL_NOW_MS,
        );
        expect(oldRes?.eventId).toBe('E-OLD');
        expect(
          s2.recordEvent(
            null as unknown as SystemHealthEventRecord,
            EVAL_NOW_MS,
          ),
        ).toBeNull();
      } finally {
        fs.rmSync(dir, { recursive: true, force: true });
      }

      // In-memory store: non-array seeds, priority escalation in dedup, non-P1 cap, filters, bad range
      const mem = new InMemorySystemHealthHistoryStore();
      mem.seedEventsForIsolatedUse(
        null as unknown as SystemHealthEventRecord[],
      );
      mem.seedSeriesForIsolatedUse(
        null as unknown as SystemHealthTrendSeriesRecord[],
      );
      mem.seedSeriesForIsolatedUse([
        {
          logicalId: 'no-pts',
          label: 'NoPts',
          unit: 'ms',
          sourceId: 'src-a',
          points: null as unknown as [],
        },
        {
          logicalId: 'has-bad-pt',
          label: 'BadPt',
          unit: 'ms',
          sourceId: 'src-a',
          points: [null as unknown as { measuredAtUtc: string; value: number }],
        },
      ]);
      const tBad = await mem.getTrends('invalid' as '24h', EVAL_NOW_MS);
      expect(tBad.integrityState).toBe('INVALID_DATA');

      const dedupInputs: SystemHealthEventRecord[] = [
        makeEvent({
          eventId: 'D1',
          fingerprint: 'fp:dup',
          priority: 'P2',
          firstDetectedAtUtc: '2026-12-29T11:30:00.000Z',
          incidentStartedAtUtc: null,
          measuredAtUtc: '2026-12-29T11:30:00.000Z',
          repeatCount: 0,
        }),
        makeEvent({
          eventId: 'D2',
          fingerprint: 'fp:dup',
          priority: 'P1',
          firstDetectedAtUtc: '2026-12-29T11:00:00.000Z',
          incidentStartedAtUtc: '2026-12-29T10:55:00.000Z',
          measuredAtUtc: '2026-12-29T12:00:00.000Z',
          repeatCount: 2,
        }),
        makeEvent({
          eventId: 'D3',
          fingerprint: 'fp:dup',
          priority: 'INFO',
          firstDetectedAtUtc: '2026-12-29T12:05:00.000Z',
          measuredAtUtc: '2026-12-29T11:00:00.000Z',
          repeatCount: 1,
        }),
      ];
      // Add >500 non-P1 open events so P2/INFO slice budget branch runs
      for (let i = 0; i < 510; i += 1) {
        dedupInputs.push(
          makeEvent({
            eventId: `NP-${i}`,
            fingerprint: `fp:np:${i}`,
            priority: i % 2 === 0 ? 'P2' : 'INFO',
            detectedAtUtc: '2026-12-29T11:00:00.000Z',
          }),
        );
      }
      mem.seedEventsForIsolatedUse(dedupInputs);
      const filtered = await mem.getEvents(
        { page: 1, limit: 10, status: 'OPEN', priority: 'P1' },
        EVAL_NOW_MS,
      );
      expect(filtered.items[0].priority).toBe('P1');
      expect(filtered.items[0].firstDetectedAtUtc).toBe(
        '2026-12-29T11:00:00.000Z',
      );
      expect(filtered.items[0].incidentStartedAtUtc).toBe(
        '2026-12-29T10:55:00.000Z',
      );
      expect(filtered.capacityInfo.capacityOverflow).toBe(true);
      expect(filtered.capacityInfo.openCount).toBe(
        SYSTEM_HEALTH_MAX_OPEN_EVENTS,
      );

      // Sanitizer helpers edge cases
      expect(safeFiniteNumber(NaN)).toBeNull();
      expect(safeFiniteNumber(42)).toBe(42);
      expect(sanitizeIdentifier(123, 'FB')).toBe('FB');
      expect(sanitizeIdentifier('a..b', 'FB')).toBe('FB');
      expect(sanitizeIdentifier('ok-id_1', null)).toBe('ok-id_1');
      expect(sanitizeGitSha(123)).toBeNull();
      expect(sanitizeGitSha('not-a-sha')).toBeNull();
      expect(sanitizeUnit(123)).toBe('none');
      expect(sanitizeUnit('lightyears')).toBe('none');
      expect(sanitizePic(123)).toBe('UNASSIGNED');
      expect(sanitizePic('random-user')).toBe('UNASSIGNED');
      expect(sanitizeRunbookRef(123)).toBeNull();
      expect(sanitizeHealthStatus('NOPE')).toBe('UNKNOWN');
      expect(sanitizeControlledText(123, null, 'FB')).toBe('FB');
      expect(sanitizeControlledText('   ', null, 'FB')).toBe('FB');
      expect(sanitizeControlledText('ignored', 'NO_TRAFFIC', 'FB')).toBe(
        sanitizeControlledText(null, 'NO_TRAFFIC', null),
      );
      expect(sanitizeControlledText('ok text', 'UNKNOWN_CODE', 'FB')).toBe(
        'ok text',
      );
      expect(isSensitiveText('password=123')).toBe(true);

      expect(sanitizeBackupArray(null, EVAL_NOW_MS)).toEqual({
        backups: null,
        invalidRecordCount: 0,
      });
      expect(sanitizeBackupArray('not-array', EVAL_NOW_MS)).toEqual({
        backups: null,
        invalidRecordCount: 1,
      });
      const mixedBkp = sanitizeBackupArray(
        [
          {
            backupId: 'b1',
            backupType: 'AUTOMATIC_6HR',
            createdAt: '2026-12-29T10:00:00.000Z',
            localStatus: 'VERIFIED',
            checksumValid: 'yes',
            hmacValid: null,
          },
          {
            backupId: 'b2',
            backupType: 'AUTOMATIC_6HR',
            createdAt: '2026-12-29T10:00:00.000Z',
            localStatus: 'VERIFIED',
            checksumValid: true,
            hmacValid: true,
            copyTransferStatus: 'COPIED',
          },
          {
            backupId: 'b3',
            backupType: 'AUTOMATIC_6HR',
            createdAt: '2026-12-29T10:00:00.000Z',
            localStatus: 'VERIFIED',
            copyTransferStatus: 'WEIRD',
          },
        ],
        EVAL_NOW_MS,
      );
      expect(mixedBkp.invalidRecordCount).toBe(1);
      expect(mixedBkp.backups?.[0].copyTransferStatus).toBe('COPIED');
      expect(mixedBkp.backups?.[1].copyTransferStatus).toBeNull();

      // Event record with all optional fields & invalid repeatCount / bad core fields
      expect(
        validateAndNormalizeEventRecord(
          {
            eventId: 'E-BAD',
            fingerprint: 'fp:b',
            logicalId: 'l',
            priority: 'P9',
            state: 'OPEN',
            detectedAtUtc: '2026-12-29T10:00:00.000Z',
          },
          EVAL_NOW_MS,
        ),
      ).toBeNull();
      const fullEvt = validateAndNormalizeEventRecord(
        {
          eventId: 'E-FULL',
          fingerprint: 'fp:full',
          logicalId: 'svc-api',
          priority: 'P1',
          state: 'OPEN',
          detectedAtUtc: '2026-12-29T12:00:00.000Z',
          firstDetectedAtUtc: '2026-12-29T11:50:00.000Z',
          incidentStartedAtUtc: '2026-12-29T11:45:00.000Z',
          measuredAtUtc: '2026-12-29T11:59:00.000Z',
          receivedAtUtc: '2026-12-29T11:59:30.000Z',
          validUntilUtc: '2026-12-29T13:00:00.000Z',
          acknowledgedAtUtc: '2026-12-29T12:05:00.000Z',
          repeatCount: -5,
          reasonCode: 'NO_TRAFFIC',
          firstAction: 123,
          unit: 'ms',
          pic: 'SRE',
          runbookRef: 'RUNBOOK-API-01',
        },
        EVAL_NOW_MS,
      );
      expect(fullEvt?.repeatCount).toBe(1);
      expect(fullEvt?.acknowledgedAtUtc).toBe('2026-12-29T12:05:00.000Z');
      expect(fullEvt?.firstDetectedAtUtc).toBe('2026-12-29T11:50:00.000Z');

      // Trend series invalid structure + tie dedup with equal/null sequence + valid higher seq
      expect(
        validateAndNormalizeTrendSeries({ logicalId: 'a' }, EVAL_NOW_MS).series,
      ).toBeNull();
      const dupSeq = validateAndNormalizeTrendSeries(
        {
          logicalId: 'seq-test',
          sourceId: 'src',
          label: 123,
          storageLayer: 'APPLICATION',
          points: [
            {
              measuredAtUtc: '2026-12-29T12:00:00.000Z',
              value: 10,
              trafficState: 'UNKNOWN',
              sampleCount: -1,
              sequence: 1,
            },
            {
              measuredAtUtc: '2026-12-29T12:00:00.000Z',
              value: 20,
              trafficState: 'ACTIVE',
              sampleCount: 2,
              sequence: 5,
            },
          ],
        },
        EVAL_NOW_MS,
      );
      expect(dupSeq.series?.points[0].value).toBe(20);
      expect(dupSeq.series?.label).toBe('seq-test');
    });

    it('Acceptance v2 #4 & #7: keeps OPEN -> RESOLVED closed idempotently on replay and enforces strict sanitization', async () => {
      const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gms-sh-lifecycle-'));
      try {
        const writer = new FileSystemHealthHistoryStore(dir);
        writer.recordEvent(
          makeEvent({
            eventId: 'EVT-LC-1',
            fingerprint: 'fp:lc-1',
            state: 'OPEN',
            priority: 'P1',
            firstDetectedAtUtc: '2026-12-29T10:00:00.000Z',
            detectedAtUtc: '2026-12-29T10:00:00.000Z',
          }),
          Date.parse('2026-12-29T10:00:00.000Z'),
        );
        writer.recordEvent(
          makeEvent({
            eventId: 'EVT-LC-1-RES',
            fingerprint: 'fp:lc-1',
            state: 'RESOLVED',
            priority: 'P1',
            detectedAtUtc: '2026-12-29T11:00:00.000Z',
          }),
          Date.parse('2026-12-29T11:00:00.000Z'),
        );

        // Same-timestamp tie-break: RESOLVED must still win over OPEN on replay
        writer.recordEvent(
          makeEvent({
            eventId: 'EVT-LC-TIE-OPEN',
            fingerprint: 'fp:lc-tie',
            state: 'OPEN',
            priority: 'P2',
            detectedAtUtc: '2026-12-29T11:30:00.000Z',
          }),
          Date.parse('2026-12-29T11:30:00.000Z'),
        );
        writer.recordEvent(
          makeEvent({
            eventId: 'EVT-LC-TIE-RES',
            fingerprint: 'fp:lc-tie',
            state: 'RESOLVED',
            priority: 'P2',
            detectedAtUtc: '2026-12-29T11:30:00.000Z',
          }),
          Date.parse('2026-12-29T11:30:00.000Z'),
        );

        // Verify restart + repeated replay idempotency (zero resurrection!)
        const restarted = new FileSystemHealthHistoryStore(dir);
        expect(restarted.loadFromDisk(EVAL_NOW_MS)).toBe('OK');
        expect(await restarted.getOpenEvents(EVAL_NOW_MS)).toEqual([]);
        const resolvedList = await restarted.getEvents(
          { page: 1, limit: 10, status: 'RESOLVED' },
          EVAL_NOW_MS,
        );
        expect(resolvedList.items.map((e) => e.fingerprint).sort()).toEqual([
          'fp:lc-1',
          'fp:lc-tie',
        ]);

        // Second replay must yield identical state
        expect(restarted.loadFromDisk(EVAL_NOW_MS)).toBe('OK');
        expect(await restarted.getOpenEvents(EVAL_NOW_MS)).toEqual([]);

        // Re-opening later with a strictly newer timestamp IS allowed
        restarted.recordEvent(
          makeEvent({
            eventId: 'EVT-LC-1-REOPEN',
            fingerprint: 'fp:lc-1',
            state: 'OPEN',
            priority: 'P1',
            detectedAtUtc: '2026-12-29T12:00:00.000Z',
          }),
          Date.parse('2026-12-29T12:00:00.000Z'),
        );
        const reopened = new FileSystemHealthHistoryStore(dir);
        expect(reopened.loadFromDisk(EVAL_NOW_MS)).toBe('OK');
        const openAfterReopen = await reopened.getOpenEvents(EVAL_NOW_MS);
        expect(openAfterReopen).toHaveLength(1);
        expect(openAfterReopen[0].fingerprint).toBe('fp:lc-1');
        // New OPEN after RESOLVED starts its own detection window consistently across runtime & replay
        expect(openAfterReopen[0].firstDetectedAtUtc).toBe(
          '2026-12-29T12:00:00.000Z',
        );
      } finally {
        fs.rmSync(dir, { recursive: true, force: true });
      }

      // Deduplication directly closes OPEN when RESOLVED follows with newer timestamp
      const dedupClosed = deduplicateAndCapEvents(
        [
          makeEvent({
            eventId: 'D-OPEN',
            fingerprint: 'fp:dedup-close',
            state: 'OPEN',
            detectedAtUtc: '2026-12-29T10:00:00.000Z',
          }),
          makeEvent({
            eventId: 'D-RES',
            fingerprint: 'fp:dedup-close',
            state: 'RESOLVED',
            detectedAtUtc: '2026-12-29T10:30:00.000Z',
          }),
          makeEvent({
            eventId: 'D-STALE-OPEN',
            fingerprint: 'fp:dedup-close',
            state: 'OPEN',
            detectedAtUtc: '2026-12-29T10:15:00.000Z',
          }),
          makeEvent({
            eventId: 'D-NEW-OPEN',
            fingerprint: 'fp:dedup-close',
            state: 'OPEN',
            detectedAtUtc: '2026-12-29T11:00:00.000Z',
          }),
          makeEvent({
            eventId: 'D-RES-2A',
            fingerprint: 'fp:dedup-res2',
            state: 'RESOLVED',
            firstDetectedAtUtc: '2026-12-29T09:00:00.000Z',
            detectedAtUtc: '2026-12-29T10:00:00.000Z',
            repeatCount: 1,
          }),
          makeEvent({
            eventId: 'D-RES-2B',
            fingerprint: 'fp:dedup-res2',
            state: 'RESOLVED',
            firstDetectedAtUtc: '2026-12-29T08:00:00.000Z',
            detectedAtUtc: '2026-12-29T10:30:00.000Z',
            repeatCount: 3,
          }),
          makeEvent({
            eventId: 'D-RES-2C',
            fingerprint: 'fp:dedup-res2',
            state: 'RESOLVED',
            detectedAtUtc: '2026-12-29T09:30:00.000Z',
            repeatCount: 1,
          }),
        ],
        EVAL_NOW_MS,
        90,
      );
      expect(dedupClosed.events.filter((e) => e.state === 'OPEN')).toHaveLength(
        1,
      );
      expect(
        dedupClosed.events.find((e) => e.fingerprint === 'fp:dedup-res2')
          ?.repeatCount,
      ).toBe(3);

      // Verify journal replay ignores stale OPEN after newer RESOLVED and keeps max repeatCount
      const replayDir = fs.mkdtempSync(
        path.join(os.tmpdir(), 'gms-sh-replay-'),
      );
      try {
        fs.writeFileSync(
          path.join(replayDir, 'events-journal.jsonl'),
          [
            JSON.stringify({
              op: 'RESOLVE',
              event: makeEvent({
                eventId: 'R-RES',
                fingerprint: 'fp:rep',
                state: 'RESOLVED',
                detectedAtUtc: '2026-12-29T11:00:00.000Z',
                repeatCount: 2,
              }),
            }),
            JSON.stringify({
              op: 'RECORD',
              event: makeEvent({
                eventId: 'R-STALE-OPEN',
                fingerprint: 'fp:rep',
                state: 'OPEN',
                detectedAtUtc: '2026-12-29T10:00:00.000Z',
                repeatCount: 1,
              }),
            }),
            JSON.stringify({
              op: 'REPEAT',
              event: makeEvent({
                eventId: 'R-RES-2',
                fingerprint: 'fp:rep',
                state: 'RESOLVED',
                detectedAtUtc: '2026-12-29T11:30:00.000Z',
                repeatCount: 4,
              }),
            }),
          ].join('\n'),
        );
        const replayStore = new FileSystemHealthHistoryStore(replayDir);
        expect(replayStore.loadFromDisk(EVAL_NOW_MS)).toBe('OK');
        expect(await replayStore.getOpenEvents(EVAL_NOW_MS)).toEqual([]);
        const repEv = await replayStore.getEvents(
          { page: 1, limit: 10, status: 'RESOLVED' },
          EVAL_NOW_MS,
        );
        expect(repEv.items[0].repeatCount).toBe(4);
      } finally {
        fs.rmSync(replayDir, { recursive: true, force: true });
      }

      // Strict sanitization: tx numbers, raw logs, SQL, plate numbers, integrityState, capacityInfo
      expect(isSensitiveText('Gagal pada transaksi TX-20261229-001')).toBe(
        true,
      );
      expect(isSensitiveText('TypeError: Cannot read properties of null')).toBe(
        true,
      );
      expect(isSensitiveText('SELECT * FROM users WHERE id = 1')).toBe(true);
      expect(isSensitiveText('Kendaraan nopol B 1234 XYZ')).toBe(true);
      expect(sanitizeIdentifier('TX-20261229-001', null)).toBeNull();
      expect(sanitizeHistoryStoreState('CORRUPT_STATE')).toBe('CORRUPT_STATE');
      expect(sanitizeHistoryStoreState('EVIL_CUSTOM_STATE')).toBe(
        'INVALID_DATA',
      );
      expect(sanitizeCapacityInfo('not-an-object')).toBeNull();
      expect(sanitizeCapacityInfo({ openCount: -1 })).toBeNull();
      expect(
        sanitizeCapacityInfo({
          openCount: 2,
          resolvedCount: 3,
          droppedResolvedCount: 0,
          capacityOverflow: false,
          corruptRecordCount: 0,
          trendSeriesCount: 1,
          totalTrendPoints: 5,
          droppedTrendSeriesCount: 0,
          droppedTrendPointsCount: 0,
          extraLeak: 'TX-20261229-999',
        }),
      ).toEqual({
        openCount: 2,
        resolvedCount: 3,
        droppedResolvedCount: 0,
        capacityOverflow: false,
        corruptRecordCount: 0,
        trendSeriesCount: 1,
        totalTrendPoints: 5,
        droppedTrendSeriesCount: 0,
        droppedTrendPointsCount: 0,
      });
    });

    it('Beeru final corrections #1, #2, #3: propagates corruptRecordCount, preserves CORRUPT_STATE/P1, and sanitizes GMS-YYYYMMDD-XXXX everywhere', async () => {
      // #1: Real in-memory history store propagates corruptRecordCount via getOpenEvents + getLastReadCorruptCount
      const mem = new InMemorySystemHealthHistoryStore();
      mem.seedEventsForIsolatedUse([
        makeEvent({ eventId: 'EVT-OK-1', fingerprint: 'fp:ok-1' }),
        null as unknown as SystemHealthEventRecord,
      ]);
      await mem.getOpenEvents(EVAL_NOW_MS);
      const evResult = await mem.getEvents(
        { page: 1, limit: 20, status: 'ALL' },
        EVAL_NOW_MS,
      );
      expect(evResult.integrityState).toBe('INVALID_DATA');
      expect(mem.getIntegrityState()).toBe('INVALID_DATA');
      expect(mem.getLastReadCorruptCount()).toBe(1);
      expect(mem.getLastReadCorruptCount()).toBe(
        evResult.capacityInfo.corruptRecordCount,
      );

      // #2: CORRUPT_STATE must NOT reset to OK when a new INFO event is recorded, and corrupt state file stays intact
      const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'gms-sh-beeru-'));
      try {
        const statePath = path.join(dir, 'incidents-state.json');
        const journalPath = path.join(dir, 'events-journal.jsonl');
        fs.writeFileSync(statePath, '{corrupt-snapshot', 'utf8');
        fs.writeFileSync(
          journalPath,
          [
            JSON.stringify({
              op: 'RECORD',
              event: makeEvent({
                eventId: 'EVT-P1-KEEP',
                fingerprint: 'fp:p1-keep',
                priority: 'P1',
                state: 'OPEN',
                reason: 'Integritas backup gagal.',
                firstDetectedAtUtc: '2026-12-29T10:00:05.000Z',
                incidentStartedAtUtc: '2026-12-29T10:00:00.000Z',
                detectedAtUtc: '2026-12-29T10:00:05.000Z',
              }),
            }),
            // Newer P2/INFO with the SAME fingerprint must NOT downgrade P1 during journal replay
            JSON.stringify({
              op: 'REPEAT',
              event: makeEvent({
                eventId: 'EVT-P2-SAMEFP',
                fingerprint: 'fp:p1-keep',
                priority: 'P2',
                state: 'OPEN',
                reason: 'Peringatan sekunder.',
                firstDetectedAtUtc: '2026-12-29T10:00:12.000Z',
                incidentStartedAtUtc: '2026-12-29T10:00:00.000Z',
                detectedAtUtc: '2026-12-29T10:00:12.000Z',
                repeatCount: 2,
              }),
            }),
          ].join('\n') + '\n',
          'utf8',
        );

        const store = new FileSystemHealthHistoryStore(dir);
        expect(store.loadFromDisk(EVAL_NOW_MS)).toBe('CORRUPT_STATE');

        const infoRecord = store.recordEvent(
          makeEvent({
            eventId: 'EVT-INFO-NEW',
            fingerprint: 'fp:info-new',
            priority: 'INFO',
            state: 'OPEN',
            reason: 'Catatan informasi baru.',
            detectedAtUtc: '2026-12-29T12:15:00.000Z',
          }),
          EVAL_NOW_MS,
        );
        expect(infoRecord?.eventId).toBe('EVT-INFO-NEW');
        expect(store.getIntegrityState()).toBe('CORRUPT_STATE');
        expect(fs.readFileSync(statePath, 'utf8')).toBe('{corrupt-snapshot');

        const afterEvents = await store.getOpenEvents(EVAL_NOW_MS);
        const afterPaged = await store.getEvents(
          { page: 1, limit: 20, status: 'ALL' },
          EVAL_NOW_MS,
        );
        expect(store.getIntegrityState()).toBe('CORRUPT_STATE');
        expect(afterPaged.integrityState).toBe('CORRUPT_STATE');
        expect(
          afterPaged.capacityInfo.corruptRecordCount,
        ).toBeGreaterThanOrEqual(1);
        expect(store.getLastReadCorruptCount()).toBeGreaterThanOrEqual(1);
        const keptP1 = afterEvents.find((e) => e.fingerprint === 'fp:p1-keep');
        expect(keptP1?.priority).toBe('P1');
        expect(keptP1?.firstDetectedAtUtc).toBe('2026-12-29T10:00:05.000Z');
        expect(keptP1?.repeatCount).toBe(2);

        // Reload after restart must stay CORRUPT_STATE and still keep P1
        const reloaded = new FileSystemHealthHistoryStore(dir);
        expect(reloaded.loadFromDisk(EVAL_NOW_MS)).toBe('CORRUPT_STATE');
        const reloadedOpen = await reloaded.getOpenEvents(EVAL_NOW_MS);
        expect(
          reloadedOpen.find((e) => e.fingerprint === 'fp:p1-keep')?.priority,
        ).toBe('P1');

        // Same-timestamp OPEN P1 + OPEN P2 replay keeps P1 priority
        const tieDir = fs.mkdtempSync(path.join(os.tmpdir(), 'gms-sh-tie-'));
        try {
          fs.writeFileSync(
            path.join(tieDir, 'events-journal.jsonl'),
            [
              JSON.stringify({
                op: 'RECORD',
                event: makeEvent({
                  eventId: 'EVT-TIE-P1',
                  fingerprint: 'fp:tie-p1',
                  priority: 'P1',
                  state: 'OPEN',
                  detectedAtUtc: '2026-12-29T11:00:00.000Z',
                }),
              }),
              JSON.stringify({
                op: 'REPEAT',
                event: makeEvent({
                  eventId: 'EVT-TIE-P2',
                  fingerprint: 'fp:tie-p1',
                  priority: 'P2',
                  state: 'OPEN',
                  detectedAtUtc: '2026-12-29T11:00:00.000Z',
                }),
              }),
            ].join('\n') + '\n',
          );
          const tieStore = new FileSystemHealthHistoryStore(tieDir);
          expect(tieStore.loadFromDisk(EVAL_NOW_MS)).toBe('OK');
          const tieOpen = await tieStore.getOpenEvents(EVAL_NOW_MS);
          expect(tieOpen[0]?.priority).toBe('P1');
        } finally {
          fs.rmSync(tieDir, { recursive: true, force: true });
        }

        // Corrupt record dropped during recordEvent on previously OK store marks INVALID_DATA
        const dir2 = fs.mkdtempSync(path.join(os.tmpdir(), 'gms-sh-beeru2-'));
        try {
          const sInv = new FileSystemHealthHistoryStore(dir2);
          sInv.seedEventsForIsolatedUse([
            null as unknown as SystemHealthEventRecord,
          ]);
          sInv.recordEvent(
            makeEvent({
              eventId: 'EVT-AFTER-BAD',
              fingerprint: 'fp:after-bad',
              priority: 'INFO',
            }),
            EVAL_NOW_MS,
          );
          expect(sInv.getIntegrityState()).toBe('INVALID_DATA');
          await sInv.getOpenEvents(EVAL_NOW_MS);
          expect(sInv.getIntegrityState()).toBe('INVALID_DATA');
          expect(sInv.getLastReadCorruptCount()).toBeGreaterThanOrEqual(1);
        } finally {
          fs.rmSync(dir2, { recursive: true, force: true });
        }
      } finally {
        fs.rmSync(dir, { recursive: true, force: true });
      }

      // #3: Strict sanitization of GMS-YYYYMMDD-XXXX transaction format without false positives
      expect(isSensitiveText('Gagal transaksi GMS-20261229-0001')).toBe(true);
      expect(isSensitiveText('Kode GMS-20261229-A1B2 bermasalah')).toBe(true);
      expect(isSensitiveText('Ref gms_20261229_9999 gagal')).toBe(true);
      expect(isSensitiveText('GMS v6.1.0 berjalan normal')).toBe(false);
      expect(isSensitiveText('Arsip gms-backup-2026-12-29 tersedia')).toBe(
        false,
      );
      expect(sanitizeIdentifier('GMS-20261229-0001', null)).toBeNull();
      expect(sanitizeIdentifier('evt-GMS-20261229-0001', null)).toBeNull();
      expect(sanitizeIdentifier('fp:GMS-20261229-0001', null)).toBeNull();
      expect(sanitizeIdentifier('bkp_GMS-20261229-0001', null)).toBeNull();
      expect(sanitizeIdentifier('gms-backup-2026-12-29', null)).toBe(
        'gms-backup-2026-12-29',
      );

      const sanitizedEv = validateAndNormalizeEventRecord(
        makeEvent({
          eventId: 'EVT-SAFE-GMS',
          reason: 'Gagal memproses GMS-20261229-0001 pada API',
          firstAction: 'Periksa GMS-20261229-0002 segera',
        }),
        EVAL_NOW_MS,
      );
      expect(sanitizedEv).not.toBeNull();
      expect(JSON.stringify(sanitizedEv)).not.toContain('GMS-20261229-0001');
      expect(JSON.stringify(sanitizedEv)).not.toContain('GMS-20261229-0002');
      expect(
        validateAndNormalizeEventRecord(
          makeEvent({ eventId: 'evt-GMS-20261229-0003' }),
          EVAL_NOW_MS,
        ),
      ).toBeNull();

      const sanitizedSeries = validateAndNormalizeTrendSeries(
        {
          logicalId: 'api-latency-p95',
          label: 'Latensi GMS-20261229-0004',
          unit: 'ms',
          sourceId: 'app-telemetry',
          points: [
            {
              measuredAtUtc: '2026-12-29T12:10:00.000Z',
              value: 42,
              trafficState: 'ACTIVE',
              sampleCount: 10,
              note: 'Lonjakan karena GMS-20261229-0005',
            },
          ],
        },
        EVAL_NOW_MS,
      );
      expect(sanitizedSeries.series?.label).toBe('api-latency-p95');
      expect(JSON.stringify(sanitizedSeries.series)).not.toContain(
        'GMS-20261229-0004',
      );
      expect(JSON.stringify(sanitizedSeries.series)).not.toContain(
        'GMS-20261229-0005',
      );
      expect(
        validateAndNormalizeTrendSeries(
          {
            logicalId: 'srv-GMS-20261229-0006',
            label: 'Bad',
            unit: 'ms',
            sourceId: 'app-telemetry',
            points: [],
          },
          EVAL_NOW_MS,
        ).series,
      ).toBeNull();

      const bkpSan = sanitizeBackupArray(
        [
          {
            backupId: 'bkp-GMS-20261229-0007',
            backupType: 'AUTOMATIC_6HR',
            createdAt: '2026-12-29T11:00:00.000Z',
            localStatus: 'VERIFIED',
            checksumValid: true,
            hmacValid: true,
          },
          {
            backupId: 'gms-backup-2026-12-29',
            backupType: 'AUTOMATIC_6HR',
            createdAt: '2026-12-29T11:00:00.000Z',
            localStatus: 'VERIFIED',
            checksumValid: true,
            hmacValid: true,
            hmacScope: 'scope terkait GMS-20261229-0008',
          },
        ],
        EVAL_NOW_MS,
      );
      expect(bkpSan.invalidRecordCount).toBe(1);
      expect(JSON.stringify(bkpSan.backups)).not.toContain('GMS-20261229-0007');
      expect(JSON.stringify(bkpSan.backups)).not.toContain('GMS-20261229-0008');
    });
  });
});
