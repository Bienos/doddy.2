// Fare watches, the app's routes (owner, 1 Dec 2026). Bearer: the account's device token. Bodies are strict. Off unless
// FARE_WATCHES_ENABLED=1 and MEMORY_ENCRYPTION_KEY is set: making or listing a watch then answers 503
// fare_watches_disabled. DELETE always works, so a watch can be removed whatever the switch says. Nothing here asks
// Kiwi.com: the worker does, on its schedule.
import type { FastifyPluginAsync, FastifyReply } from "fastify";
import { z } from "zod";
import { parse, type Deps } from "../app.js";
import { principal, requireDevice } from "../auth.js";
import { createFareWatch, deleteFareWatch, listFareWatches, type FareWatchContext, type Refusal } from "../fares/fareWatches.js";

const idParam = z.strictObject({ id: z.uuid() });

export const fareWatchRoutes = (deps: Deps, ctx: FareWatchContext | undefined): FastifyPluginAsync => async (app) => {
  const auth = requireDevice(deps.db);
  const configured = (reply: FastifyReply): FareWatchContext | undefined => {
    if (!ctx?.enabled) void reply.code(503).send({ error: "fare_watches_disabled" });
    return ctx?.enabled ? ctx : undefined;
  };
  const refusal = (reply: FastifyReply, r: Refusal) => {
    const { status, ...body } = r;
    return reply.code(status).send(body);
  };
  const limit = (max: number) => ({ rateLimit: { max, timeWindow: "1 hour" } });

  app.post("/v1/fare-watches", { preHandler: auth, config: limit(30) }, async (req, reply) => {
    const c = configured(reply);
    if (!c) return;
    const r = await createFareWatch(c, principal(req).accountId, req.body);
    if ("refusal" in r) return refusal(reply, r.refusal);
    return reply.code(201).send(r);
  });

  app.get("/v1/fare-watches", { preHandler: auth, config: limit(600) }, async (req, reply) => {
    const c = configured(reply);
    if (!c) return;
    return { watches: await listFareWatches(c, principal(req).accountId) };
  });

  app.delete("/v1/fare-watches/:id", { preHandler: auth, config: limit(240) }, async (req, reply) => {
    const p = parse(idParam, req.params, reply);
    if (!p) return;
    if (!ctx) return reply.code(503).send({ error: "fare_watches_disabled" });
    const r = await deleteFareWatch(ctx, principal(req).accountId, p.id);
    if ("refusal" in r) return refusal(reply, r.refusal);
    return reply.code(204).send();
  });
};
