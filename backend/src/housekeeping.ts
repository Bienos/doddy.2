/** One step of the hourly housekeeping: its name for the log, and the work. A number (or a record of numbers) it returns is the rows it changed. */
export type HousekeepingStep = readonly [step: string, run: () => Promise<unknown>];

/**
 * Runs every step in order, each even when an earlier one failed (a timeout in one prune never skips the rest). A failure is
 * logged with the step's name, the error's class and its SQLSTATE code: never its message, which can quote a row. Ends with
 * one summary line: the steps that failed and the rows each step changed. `stopped` ends the run quietly between steps (the
 * store closed with the server).
 */
export async function runHousekeeping(
  steps: readonly HousekeepingStep[],
  log: (line: Record<string, unknown>) => void,
  stopped: () => boolean = () => false,
): Promise<{ failed: string[]; rows: Record<string, number> }> {
  const failed: string[] = [];
  const rows: Record<string, number> = {};
  for (const [step, run] of steps) {
    if (stopped()) return { failed, rows };
    try {
      const changed = rowsOf(await run());
      if (changed > 0) rows[step] = changed;
    } catch (error) {
      if (stopped()) return { failed, rows };
      failed.push(step);
      const code = (error as { code?: unknown } | null)?.code;
      log({
        level: "warn",
        event: "housekeeping_step_failed",
        step,
        kind: error instanceof Error ? error.name : typeof error,
        ...(typeof code === "string" && /^[0-9A-Z]{5}$/.test(code) ? { code } : {}),
      });
    }
  }
  log({ level: failed.length > 0 ? "warn" : "info", event: "housekeeping", steps: steps.length, failed, rows });
  return { failed, rows };
}

function rowsOf(result: unknown): number {
  if (typeof result === "number") return result;
  if (result && typeof result === "object") return Object.values(result).reduce<number>((sum, v) => sum + (typeof v === "number" ? v : 0), 0);
  return 0;
}
