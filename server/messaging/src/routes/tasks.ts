// Tasks, the app's routes (decision 2026-12-12-one-task-door, docs/implementation/ERRANDS.md "Tasks API"). One call
// creates and queues a task; the rest read it, change it, stop it or say the user has had its result. A task is an
// errand row, so acknowledging and deleting one use the errand's own functions. Every body is strict.
import type { FastifyPluginAsync, FastifyReply } from "fastify";
import { z } from "zod";
import { parse, type Deps } from "../app.js";
import { principal, requireDevice } from "../auth.js";
import type { ErrandContext } from "../errands/context.js";
import {
  ackErrand, cancelErrand, createTask, deleteErrand, getTask, listTasks, markDelivered, reviseTask, type Refusal,
} from "../errands/service.js";

const idParam = z.strictObject({ id: z.uuid() });
const hex64 = z.string().regex(/^[0-9a-f]{64}$/);
const ackBody = z.strictObject({ resultDigest: hex64 });
const deliveredBody = z.strictObject({ how: z.enum(["spoken", "seen"]) });
const listQuery = z.strictObject({ delivery: z.literal("pending").optional() });
const empty = z.union([z.undefined(), z.null(), z.strictObject({})]);

export const taskRoutes = (deps: Deps, ctx: ErrandContext | undefined): FastifyPluginAsync => async (app) => {
  const auth = requireDevice(deps.db);
  const configured = (reply: FastifyReply): ErrandContext | undefined => {
    if (!ctx) void reply.code(503).send({ error: "errands_disabled" });
    return ctx;
  };
  const refusal = (reply: FastifyReply, r: Refusal) => {
    const { status, ...body } = r;
    return reply.code(status).send(body);
  };
  const noBody = (body: unknown, reply: FastifyReply) => {
    if (empty.safeParse(body).success) return true;
    void reply.code(400).send({ error: "invalid_request", fields: [] });
    return false;
  };
  const limit = (max: number) => ({ rateLimit: { max, timeWindow: "1 hour" } });

  // 201 for a new task; 200 with the open one when the same words are already being worked on (`duplicate: true`).
  app.post("/v1/tasks", { preHandler: auth, config: limit(120) }, async (req, reply) => {
    const c = configured(reply);
    if (!c) return;
    const r = await createTask(c, principal(req).accountId, req.body);
    if ("refusal" in r) return refusal(reply, r.refusal);
    return reply.code(r.started.duplicate ? 200 : 201).send(r.started);
  });

  app.post("/v1/tasks/:id/revise", { preHandler: auth, config: limit(120) }, async (req, reply) => {
    const c = configured(reply);
    const p = c && parse(idParam, req.params, reply);
    if (!c || !p) return;
    const r = await reviseTask(c, principal(req).accountId, p.id, req.body);
    if ("refusal" in r) return refusal(reply, r.refusal);
    return reply.code(r.started.duplicate ? 200 : 201).send(r.started);
  });

  // `?delivery=pending`: finished tasks nobody has had yet, each with its result (what the app voices or shows next).
  app.get("/v1/tasks", { preHandler: auth, config: limit(1200) }, async (req, reply) => {
    const c = configured(reply);
    const q = c && parse(listQuery, req.query, reply);
    if (!c || !q) return;
    return { tasks: await listTasks(c, principal(req).accountId, { pending: q.delivery === "pending" }) };
  });

  app.get("/v1/tasks/:id", { preHandler: auth, config: limit(1200) }, async (req, reply) => {
    const c = configured(reply);
    const p = c && parse(idParam, req.params, reply);
    if (!c || !p) return;
    const t = await getTask(c, principal(req).accountId, p.id);
    return t ?? reply.code(404).send({ error: "not_found" });
  });

  app.post("/v1/tasks/:id/cancel", { preHandler: auth, config: limit(240) }, async (req, reply) => {
    const c = configured(reply);
    const p = c && parse(idParam, req.params, reply);
    if (!c || !p || !noBody(req.body, reply)) return;
    // Only a task: an errand is cancelled on its own route.
    if (!(await getTask(c, principal(req).accountId, p.id))) return reply.code(404).send({ error: "not_found" });
    const r = await cancelErrand(c, principal(req).accountId, p.id);
    if ("refusal" in r) return refusal(reply, r.refusal);
    return reply.code(204).send();
  });

  // The app says the user has had the result, by voice or on screen. Idempotent; 409 stale_result once a newer revision replaced it.
  app.post("/v1/tasks/:id/delivered", { preHandler: auth, config: limit(600) }, async (req, reply) => {
    const c = configured(reply);
    const p = c && parse(idParam, req.params, reply);
    const body = p && parse(deliveredBody, req.body, reply);
    if (!c || !p || !body) return;
    const r = await markDelivered(c, principal(req).accountId, p.id, body.how);
    if ("refusal" in r) return refusal(reply, r.refusal);
    return r;
  });

  // The app saved the result on the iPhone: the server deletes its copy and says what it deleted.
  app.post("/v1/tasks/:id/ack", { preHandler: auth, config: limit(240) }, async (req, reply) => {
    const c = configured(reply);
    const p = c && parse(idParam, req.params, reply);
    const body = p && parse(ackBody, req.body, reply);
    if (!c || !p || !body) return;
    if (!(await getTask(c, principal(req).accountId, p.id))) return reply.code(404).send({ error: "not_found" });
    const r = await ackErrand(c, principal(req).accountId, p.id, body.resultDigest);
    if ("refusal" in r) return refusal(reply, r.refusal);
    return r;
  });

  app.delete("/v1/tasks/:id", { preHandler: auth, config: limit(240) }, async (req, reply) => {
    const c = configured(reply);
    const p = c && parse(idParam, req.params, reply);
    if (!c || !p) return;
    if (!(await getTask(c, principal(req).accountId, p.id))) return reply.code(404).send({ error: "not_found" });
    const r = await deleteErrand(c, principal(req).accountId, p.id);
    if ("refusal" in r) return refusal(reply, r.refusal);
    return reply.code(204).send();
  });
};
