import * as fs from 'fs';
import * as path from 'path';
import {
  InMemorySystemHealthHistoryStore,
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
      (e) => e.state === 'OPEN' && e.fingerprint === normalized.fingerprint,
    );

    const { events } = deduplicateAndCapEvents(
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

    this.appendJournalEntry({
      op: existingOpen ? 'REPEAT' : 'RECORD',
      recordedAtUtc: new Date(evaluationNowMs).toISOString(),
      event: persisted ?? normalized,
    });
    this.writeAtomicSnapshot(this.events, evaluationNowMs);
    this.integrityState = 'OK';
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
      this.integrityState = 'MISSING_STATE';
      return this.integrityState;
    }

    let stateCorrupt = false;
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
        } else {
          for (const rawItem of parsed.events) {
            const valid = validateAndNormalizeEventRecord(
              rawItem,
              evaluationNowMs,
            );
            if (!valid) {
              stateCorrupt = true;
            } else {
              recovered.push(valid);
            }
          }
        }
      } catch {
        stateCorrupt = true;
      }
    }

    // Replay journal entries (append-only) to recover any events not yet flushed in snapshot.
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
                const existingIdx = recovered.findIndex(
                  (e) =>
                    e.fingerprint === valid.fingerprint &&
                    e.state === valid.state,
                );
                if (existingIdx >= 0) {
                  // Replace with journal version keeping earliest firstDetectedAtUtc & max repeatCount
                  const prev = recovered[existingIdx];
                  recovered[existingIdx] = {
                    ...valid,
                    firstDetectedAtUtc:
                      (prev.firstDetectedAtUtc ?? prev.detectedAtUtc) <=
                      (valid.firstDetectedAtUtc ?? valid.detectedAtUtc)
                        ? (prev.firstDetectedAtUtc ?? prev.detectedAtUtc)
                        : (valid.firstDetectedAtUtc ?? valid.detectedAtUtc),
                    repeatCount: Math.max(prev.repeatCount, valid.repeatCount),
                  };
                } else {
                  recovered.push(valid);
                }
              } else {
                stateCorrupt = true;
              }
            } else {
              stateCorrupt = true;
            }
          } catch {
            stateCorrupt = true;
          }
        }
      } catch {
        stateCorrupt = true;
      }
    }

    const { events } = deduplicateAndCapEvents(
      recovered,
      evaluationNowMs,
      this.retentionDays,
    );
    this.events = events;
    this.integrityState = stateCorrupt ? 'CORRUPT_STATE' : 'OK';
    return this.integrityState;
  }
}
