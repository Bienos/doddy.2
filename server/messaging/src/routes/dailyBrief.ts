import type { FastifyPluginAsync } from "fastify";
import { z } from "zod";
import { parse, type Deps } from "../app.js";
import { principal, requireDevice } from "../auth.js";
import { briefSettings, briefTimeInQuietHours, saveBriefSettings, waitingList } from "../dailyBrief.js";
import { adjustable, lessLikeThisList, setLessLikeThis, showAllAgain } from "../proactiveGate.js";
import { formatClock, parseClock } from "../quietHours.js";
import { reachOutQuietHours } from "../reachOut.js";

// The daily brief's switch and time (src/dailyBrief.ts), and the app's "Waiting for you" list: what the gate held for
// the brief in the last two days, per kind and reason code. Codes and counts only, never an item's words. Also "Less
// like this" per kind and "Show these again" (proactiveGate.ts, migration 050).

const body = z.object({
  enabled: z.boolean().optional(),
  time: z.string().regex(/^\d{2}:\d{2}$/).optional(),
  language: z.enum(["pl", "en"]).optional(),
}).strict();

const feedbackBody = z.object({
  reason: z.string().regex(/^[a-z_]{1,40}$/),
  on: z.boolean(),
}).strict();

export const dailyBriefRoutes = (deps: Deps): FastifyPluginAsync => async (app) => {
  const { db } = deps;
  const auth = requireDevice(db);

  async function view(accountId: string) {
    const s = await briefSettings(db, accountId);
    return {
      enabled: s.enabled, time: formatClock(s.minute), language: s.language, waiting: await waitingList(db, accountId),
      lessLikeThis: await lessLikeThisList(db, accountId),
    };
  }

  // "Less like this" on one kind (on: true), or that kind back to its default (on: false). Only kinds Doddy tells on his
  // own initiative can be lowered; a result the person is waiting for is refused (`not_adjustable`). Never raises.
  app.put("/v1/brief/less-like-this", { preHandler: auth }, async (req, reply) => {
    const b = parse(feedbackBody, req.body, reply);
    if (!b) return;
    if (!adjustable(b.reason)) return reply.code(400).send({ error: "not_adjustable" });
    const { accountId } = principal(req);
    await setLessLikeThis(db, accountId, b.reason, b.on);
    return view(accountId);
  });

  // "Show these again": every kind back to its default.
  app.delete("/v1/brief/less-like-this", { preHandler: auth }, async (req) => {
    const { accountId } = principal(req);
    await showAllAgain(db, accountId);
    return view(accountId);
  });

  app.get("/v1/brief", { preHandler: auth }, async (req) => view(principal(req).accountId));

  app.put("/v1/brief", { preHandler: auth }, async (req, reply) => {
    const b = parse(body, req.body, reply);
    if (!b) return;
    const { accountId } = principal(req);
    const cur = await briefSettings(db, accountId);
    let minute = cur.minute;
    if (b.time !== undefined) {
      const m = parseClock(b.time);
      if (m === undefined) return reply.code(400).send({ error: "invalid_request", fields: ["time"] });
      // The brief never wakes anyone: a time inside quiet hours is refused, and the app says so.
      if (briefTimeInQuietHours(m, reachOutQuietHours())) return reply.code(400).send({ error: "brief_in_quiet_hours" });
      minute = m;
    }
    await saveBriefSettings(db, accountId, { enabled: b.enabled ?? cur.enabled, minute, language: b.language ?? cur.language });
    return view(accountId);
  });
};
