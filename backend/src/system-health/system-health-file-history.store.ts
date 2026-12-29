import * as fs from 'fs';
import * as path from 'path';
import {
  InMemorySystemHealthHistoryStore,
  PRIORITY_RANK,
  deduplicateAndCapEvents,
} from './system-health-history.store';
import {
  isPlainObject,
  validateAndNormalizeEventRecord,
} from './system-health-sanitizer.util';
import type {
  HistoryStoreState,
  SystemHealthEventRecord,
} from './system-health.types';

const STATE_FILENAME = 'incidents-state.json';
const JOURNAL_FILENAME = 'events-journal.jsonl';

interface PersistedStateFile {
  schemaVersion: '1.0.0';
  savedAtUtc: string;
  events: SystemHealthEventRecord[];
}

/**
 * Isolated file-backed history store outside the business PostgreSQL database.
 * - Uses atomic snapshot writes (`*.tmp` -> `fsyncSync` -> `renameSync`) for `incidents-state.json`.
 * - Appends every incident transition to `events-journal.jsonl` (`append-only`).
 * - `loadFromDisk()` runs ONLY at startup/recovery (NEVER called from GET endpoints!).
 * - Missing or corrupt state marks `integrityState` honestly (`MISSING_STATE` / `CORRUPT_STATE`)
 *   so monitoring never assumes the system is healthy after storage corruption.
 */
export class FileSystemHealthHistoryStore extends InMemorySystemHealthHistoryStore {
  private readonly statePath: string;
  private readonly journalPath: string;

  constructor(private readonly storageDir: string) {
    super();
    this.statePath = path.join(storageDir, STATE_FILENAME);
    this.journalPath = path.join(storageDir, JOURNAL_FILENAME);
  }

  getIntegrityState(): HistoryStoreState {
    return this.integrityState;
  }

  private ensureDir(): void {
    fs.mkdirSync(this.storageDir, { recursive: true });
  }

  private writeAtomicSnapshot(
    events: SystemHealthEventRecord[],
    evaluationNowMs: number,
  ): void {
    this.ensureDir();
    const payload: PersistedStateFile = {
      schemaVersion: '1.0.0',
      savedAtUtc: new Date(evaluationNowMs).toISOString(),
      events,
    };
    const tmpPath = `${this.statePath}.tmp.${process.pid}.${Date.now()}.${Math.random()
      .toString(36)
      .slice(2, 8)}`;
    const fd = fs.openSync(tmpPath, 'w', 0o600);
    try {
      fs.writeFileSync(fd, JSON.stringify(payload, null, 2) + '\n', 'utf8');
      fs.fsyncSync(fd);
    } finally {
      fs.closeSync(fd);
    }
    fs.renameSync(tmpPath, this.statePath);
  }

  private appendJournalEntry(entry: Record<string, unknown>): void {
    this.ensureDir();
    fs.appendFileSync(this.journalPath, JSON.stringify(entry) + '\n', {
      encoding: 'utf8',
      mode: 0o600,
    });
  }

  /**
   * Records or updates an incident durably (atomic snapshot + append-only journal).
   * Intended for collector/offline ingestion — NEVER called from GET dashboard endpoints.
   */
  recordEvent(
    rawEvent: SystemHealthEventRecord,
    evaluationNowMs: number,
  ): SystemHealthEventRecord | null {
    const normalized = validateAndNormalizeEventRecord(
      rawEvent,
      evaluationNowMs,
    );
    if (!normalized) return null;

    const existingOpen = this.events.find(
      (e) =>
        e && e.state === 'OPEN' && e.fingerprint === normalized.fingerprint,
    );
    const priorIntegrityState = this.integrityState;
    const wasCorrupt =
      priorIntegrityState === 'CORRUPT_STATE' ||
      priorIntegrityState === 'INVALID_DATA' ||
      this.diskCorruptRecordCount > 0;

    const { events, capacityInfo } = deduplicateAndCapEvents(
      [...this.events, normalized],
      evaluationNowMs,
      this.retentionDays,
    );
    this.events = events;

    const persisted = this.events.find(
      (e) =>
        e.fingerprint === normalized.fingerprint &&
        e.state === normalized.state,
    );

    const op =
      normalized.state === 'RESOLVED'
        ? 'RESOLVE'
        : existingOpen
          ? 'REPEAT'
          : 'RECORD';

    this.appendJournalEntry({
      op,
      recordedAtUtc: new Date(evaluationNowMs).toISOString(),
      event: persisted ?? normalized,
    });

    if (capacityInfo.corruptRecordCount > 0) {
      this.diskCorruptRecordCount += capacityInfo.corruptRecordCount;
    }

    // Never allow a new event to silently declare history corruption recovered
    // or overwrite corrupt on-disk snapshot evidence.
    if (priorIntegrityState === 'CORRUPT_STATE') {
      this.integrityState = 'CORRUPT_STATE';
    } else if (wasCorrupt || capacityInfo.corruptRecordCount > 0) {
      this.writeAtomicSnapshot(this.events, evaluationNowMs);
      this.integrityState = 'INVALID_DATA';
    } else {
      this.writeAtomicSnapshot(this.events, evaluationNowMs);
      this.integrityState = 'OK';
    }
    return persisted ?? normalized;
  }

  /**
   * Loads persisted incidents from disk (call once on service startup/recovery, NOT per GET).
   * Never treats missing or corrupt files as healthy.
   */
  loadFromDisk(evaluationNowMs: number): HistoryStoreState {
    const hasState = fs.existsSync(this.statePath);
    const hasJournal = fs.existsSync(this.journalPath);

    if (!hasState && !hasJournal) {
      this.events = [];
      this.diskCorruptRecordCount = 0;
      this.integrityState = 'MISSING_STATE';
      return this.integrityState;
    }

    let stateCorrupt = false;
    let corruptCount = 0;
    const recovered: SystemHealthEventRecord[] = [];

    if (hasState) {
      try {
        const parsed: unknown = JSON.parse(
          fs.readFileSync(this.statePath, 'utf8'),
        );
        if (
          !isPlainObject(parsed) ||
          parsed.schemaVersion !== '1.0.0' ||
          !Array.isArray(parsed.events)
        ) {
          stateCorrupt = true;
          corruptCount += 1;
        } else {
          for (const rawItem of parsed.events) {
            const valid = validateAndNormalizeEventRecord(
              rawItem,
              evaluationNowMs,
            );
            if (!valid) {
              stateCorrupt = true;
              corruptCount += 1;
            } else {
              recovered.push(valid);
            }
          }
        }
      } catch {
        stateCorrupt = true;
        corruptCount += 1;
      }
    }

    // Replay journal entries (append-only) idempotently so OPEN -> RESOLVED stays CLOSED
    // and never re-opens after restart or repeated loadFromDisk() calls.
    const latestByFingerprint = new Map<string, SystemHealthEventRecord>();
    const mergeOpenRecords = (
      prev: SystemHealthEventRecord,
      next: SystemHealthEventRecord,
      keepFirst: string,
    ): SystemHealthEventRecord => {
      const prevWinsPriority =
        PRIORITY_RANK[prev.priority] < PRIORITY_RANK[next.priority];
      const winning = prevWinsPriority ? prev : next;
      const latestMeasured =
        (next.measuredAtUtc ?? '') >= (prev.measuredAtUtc ?? '') ? next : prev;
      const latestDetected =
        next.detectedAtUtc >= prev.detectedAtUtc
          ? next.detectedAtUtc
          : prev.detectedAtUtc;
      return {
        ...winning,
        firstDetectedAtUtc: keepFirst,
        incidentStartedAtUtc:
          prev.incidentStartedAtUtc ?? next.incidentStartedAtUtc,
        detectedAtUtc: latestDetected,
        measuredAtUtc: latestMeasured.measuredAtUtc,
        receivedAtUtc: latestMeasured.receivedAtUtc,
        validUntilUtc: latestMeasured.validUntilUtc,
        metricValue: latestMeasured.metricValue,
        repeatCount: Math.max(prev.repeatCount, next.repeatCount),
      };
    };

    const applyTransition = (next: SystemHealthEventRecord): void => {
      const fp = next.fingerprint;
      const prev = latestByFingerprint.get(fp);
      if (!prev) {
        latestByFingerprint.set(fp, next);
        return;
      }
      const prevFirst = prev.firstDetectedAtUtc ?? prev.detectedAtUtc;
      const nextFirst = next.firstDetectedAtUtc ?? next.detectedAtUtc;
      const keepFirst = prevFirst <= nextFirst ? prevFirst : nextFirst;

      const bothOpen = prev.state === 'OPEN' && next.state === 'OPEN';
      if (next.detectedAtUtc > prev.detectedAtUtc) {
        if (prev.state === 'RESOLVED' && next.state === 'OPEN') {
          // New incident occurrence after a prior RESOLVED starts its own detection window.
          latestByFingerprint.set(fp, next);
        } else if (bothOpen) {
          // Preserve highest priority (e.g. P1 never downgraded by later P2/INFO).
          latestByFingerprint.set(fp, mergeOpenRecords(prev, next, keepFirst));
        } else {
          latestByFingerprint.set(fp, {
            ...next,
            firstDetectedAtUtc: keepFirst,
            incidentStartedAtUtc:
              prev.incidentStartedAtUtc ?? next.incidentStartedAtUtc,
            repeatCount: Math.max(prev.repeatCount, next.repeatCount),
          });
        }
      } else if (next.detectedAtUtc === prev.detectedAtUtc) {
        // Same timestamp tie-break: RESOLVED wins over OPEN; OPEN+OPEN keeps higher priority.
        if (bothOpen) {
          latestByFingerprint.set(fp, mergeOpenRecords(prev, next, keepFirst));
        } else if (next.state === 'RESOLVED' || prev.state === 'OPEN') {
          latestByFingerprint.set(fp, {
            ...next,
            firstDetectedAtUtc: keepFirst,
            incidentStartedAtUtc:
              prev.incidentStartedAtUtc ?? next.incidentStartedAtUtc,
            repeatCount: Math.max(prev.repeatCount, next.repeatCount),
          });
        }
      }
    };

    for (const item of recovered) {
      applyTransition(item);
    }

    if (hasJournal) {
      try {
        const lines = fs
          .readFileSync(this.journalPath, 'utf8')
          .split('\n')
          .filter((l) => l.trim().length > 0);
        for (const line of lines) {
          try {
            const entry: unknown = JSON.parse(line);
            if (isPlainObject(entry) && isPlainObject(entry.event)) {
              const valid = validateAndNormalizeEventRecord(
                entry.event,
                evaluationNowMs,
              );
              if (valid) {
                applyTransition(valid);
              } else {
                stateCorrupt = true;
                corruptCount += 1;
              }
            } else {
              stateCorrupt = true;
              corruptCount += 1;
            }
          } catch {
            stateCorrupt = true;
            corruptCount += 1;
          }
        }
      } catch {
        stateCorrupt = true;
        corruptCount += 1;
      }
    }

    const { events, capacityInfo } = deduplicateAndCapEvents(
      Array.from(latestByFingerprint.values()),
      evaluationNowMs,
      this.retentionDays,
    );
    this.events = events;
    this.diskCorruptRecordCount =
      corruptCount + capacityInfo.corruptRecordCount;
    this.integrityState = stateCorrupt ? 'CORRUPT_STATE' : 'OK';
    return this.integrityState;
  }
}
