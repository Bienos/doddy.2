import type { FastifyPluginAsync } from "fastify";
import { z } from "zod";
import { parse, type Deps } from "../app.js";
import { principal, requireDevice } from "../auth.js";
import { smsNumber } from "../outbox.js";
import { logSignal } from "../proactiveGate.js";
import { reachOutSettings, saveReachOutSettings, UNASKED_TEXTS_PER_DAY } from "../reachOut.js";

// The user's two switches for Doddy reaching them on his own (reachOut.ts, decision 2026-11-30-doddy-reaches-you):
// notifications, and texts when a notification can't reach them. Both start on; either can be turned off at any time.

const body = z.object({
  notifications: z.boolean().optional(),
  texts: z.boolean().optional(),
}).strict();

export const reachOutRoutes = (deps: Deps): FastifyPluginAsync => async (app) => {
  const { db } = deps;
  const auth = requireDevice(db);

  async function view(accountId: string) {
    const s = await reachOutSettings(db, accountId);
    return {
      notifications: s.push,
      texts: s.text,
      // A text also needs the user's verified number with Texts from Doddy consent and no STOP; the app says so.
      textsPossible: !!await smsNumber(db, accountId),
      unaskedTextsPerDay: UNASKED_TEXTS_PER_DAY,
    };
  }

  app.get("/v1/reach-out", { preHandler: auth }, async (req) => view(principal(req).accountId));

  app.put("/v1/reach-out", { preHandler: auth }, async (req, reply) => {
    const b = parse(body, req.body, reply);
    if (!b) return;
    const { accountId } = principal(req);
    const cur = await reachOutSettings(db, accountId);
    await saveReachOutSettings(db, accountId, { push: b.notifications ?? cur.push, text: b.texts ?? cur.text });
    // The owner's count of the switch turned off (and on again): codes and the time only (proactive:digest).
    if (b.notifications !== undefined && b.notifications !== cur.push) {
      await logSignal(db, accountId, b.notifications ? "notifications_on" : "notifications_off", null);
    }
    return view(accountId);
  });
};
