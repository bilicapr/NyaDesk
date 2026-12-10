/**
 * Re-arms one Durable Object alarm without losing a sooner target.
 *
 * `getAlarm()`/`setAlarm()` are awaited storage calls, so two request paths can
 * interleave between the read and the write: both may see the old (or no)
 * alarm, and the later, larger target then overwrites the earlier, sooner one.
 * Every scheduling call for a DO goes through one instance of this class, so
 * targets are compared in memory and the runtime calls are serialized on one
 * promise chain. Re-arming is idempotent: a target already covered by an
 * equal-or-earlier wake-up is never written again.
 */
export class AlarmScheduler {
  /** Earliest target this instance has asked the runtime to wake at. */
  private scheduled: number | null = null;
  /** Serializes `getAlarm`/`setAlarm` pairs so they cannot interleave. */
  private chain: Promise<void> = Promise.resolve();

  constructor(private readonly storage: DurableObjectStorage) {}

  schedule(at: number): Promise<void> {
    if (!Number.isFinite(at)) return this.chain;
    if (this.scheduled !== null && this.scheduled <= at) return this.chain;
    this.scheduled = at;
    const run = this.chain.then(async () => {
      const current = await this.storage.getAlarm();
      // An alarm that fires sooner than `at` is left in place; replacing it
      // with a later target would delay the cleanup it was armed for.
      if (current === null || at < current) {
        // Never arm in the past; a zero-delay alarm can fire before the caller
        // finishes rescheduling and spin the object.
        await this.storage.setAlarm(Math.max(at, Date.now() + 100));
      }
    });
    this.chain = run.catch(() => {
      // A failed write must not poison the chain; the next caller retries.
      if (this.scheduled === at) this.scheduled = null;
    });
    return run;
  }

  /**
   * Called at the top of the DO's `alarm()` handler so the next `schedule()`
   * call writes a fresh target instead of assuming the fired one still covers.
   */
  fired(): void {
    this.scheduled = null;
  }
}
