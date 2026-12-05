# Deploying the backend to Render

**Current state (2026-10-19):** the live `doddy` service runs the **ASK-01 server** (deploy of `5904c9c`, after
PR #87), not the older one. Gmail read and send were verified end to end on 19 Oct (below). The app build on the
owner's iPhone predates ASK-01 and doesn't send an approval, so the server refuses its cloud reads with 403 "Doddy
has to ask first" until a new build from the main branch is installed. Composio (Gmail) was verified after the
11 Oct note below was written; the app talking to this server is still **not verified**.

Status 2026-10-11: **deployed again on a new Render account** (owner request). Workspace **Patryk's workspace**
(`tea-db5kphqd0e5s73fqlpmg`), service **`doddy`** (`srv-db5kvu142hec739b9tu0`, https://doddy-yaci.onrender.com; the
name `doddy.onrender.com` was taken), free plan, Frankfurt, branch `claude/loving-dirac-uuxoux` (first live deploy at
commit `007de48`), auto-deploy **off**: deploy by hand after pushing. Environment set in the dashboard: Monid, the
Composio key with the Google Calendar pair and a Gmail pair, and a new session signing key (so tokens minted for the
old server do not work here: mint a new one, step 4). Verified on 2026-10-11 only that the server starts: the log shows
`"event":"listening","mode":"live","auth":"signed"` and `GET /v1/health` answered
`{"status":"ok","mode":"live","api":"v1","capabilities":["calendar.listEvents"]}`. **Not yet verified on this
server:** a web search, a Composio connection (Calendar or Gmail), and the app talking to it.
Created with the Render API, which cannot set a root directory or health check path, so the build and start commands
`cd backend` first; set the health check path to `/v1/health` in the dashboard if wanted.
Since ADR-193 the backend starts in live mode with **only a Monid key** (web search); Composio is optional.

**2026-10-18, first live Gmail attempt (owner asked the agent to do it end to end):**
* Render's logs from 2026-10-11 to 2026-10-18 show no app request to this server, only `/v1/health` and unmatched
  paths. The app has never used it. The old SLIYD service answers "This service has been suspended".
* The agent replaced `DODDY_SESSION_SIGNING_KEY` with a new key (the owner agreed the value would appear in that
  session's transcript; press **Generate** in the dashboard to replace it, then mint a new token). Deployed `754e5d6`.
* **Temporary:** `DODDY_APP_RETURN_URL` is `https://doddy-yaci.onrender.com/v1/health`, so a desktop browser lands on
  a real page with the connection ID in the address bar. **Set it back to `doddy-dev://connected-apps/return`** after
  the test, or the app's sign-in can't return.
* `GET /v1/tools`: Gmail and Google Drive set up (disconnected), Notion, Todoist and Outlook not set up, web search ready.
* `POST /v1/tools/gmail/connect` → **502 `provider_unavailable` in 583 ms**: Composio refused the link request. A
  local run of the same adapter with an invalid key gives the same answer (HTTP 401 underneath); an unknown auth
  config would give a 404 (`connection_expired`) instead. Most likely cause: `COMPOSIO_API_KEY` is not a valid
  project key (`ak_…` from platform.composio.dev; a `ck_…` key is for Composio's own apps and is refused). Unverified,
  because the server never logs Composio's answer.
* Every wake on the free plan is a new instance (a new instance ID in the logs), so the SQLite file, connections and
  switches are lost after about 15 minutes idle, not only on redeploy.
* Same day, after the owner put a new `ak_…` project key on Render and the agent set
  `COMPOSIO_GMAIL_AUTH_CONFIG_ID=ac_XUGmWDS79r-R` (deploy `dep-dba9h6nbtjjs73eaou70`), the live path worked up to
  the grant check:
  1. `POST /v1/tools/gmail/connect` → 200 with a `connect.composio.dev/link/…` link.
  2. The owner approved Google in a browser and landed on `/v1/health?attempt=…&status=success&connected_account_id=ca_…`.
  3. `POST /v1/tools/gmail/complete` (callback mode) → 200. The server re-read the connection: active, owned by this
     user, the right auth config. **Composio does report Gmail's granted scopes** (otherwise the verdict would have been
     `grant_unverifiable`). They were broader than `gmail.readonly` + `gmail.compose`: status
     `permission_insufficient`, reason `grant_too_broad`, receipt `blocked`, as designed.
  4. Switching `check_email` on → 403 `permission_insufficient`; running it → 403. No email was read.
  5. `POST /v1/tools/gmail/disconnect` → 200, revoked and deleted at Composio (`remoteCleanup: none`).
* Again after PR #87 (ASK-01, deploy of `5904c9c`; allowed Gmail grants are now `gmail.readonly`, `gmail.compose`,
  `gmail.send`, `gmail.modify` plus identity). Connect and complete worked; still `grant_too_broad`. The new
  `grant_checked` log line shows what auth config `ac_XUGmWDS79r-R` asks Google for: `https://mail.google.com/` (full
  mailbox, incl. permanent delete), `contacts.readonly`, `contacts.other.readonly`, `profile.emails.read`,
  `user.birthday.read`, `user.addresses.read`, `user.emails.read`, `user.phonenumbers.read`,
  `profile.language.read`, plus identity. Disconnected at once (revoked and deleted). No tool ran.
* A sign-in approved at 12:13 UTC was never completed (the 10-minute attempt expired, then the instance slept), so its
  Composio connection may still be live with the broad grant. Delete it in Composio (Connected Accounts, Gmail).
* Narrowing the managed config's scopes in Composio's dashboard changed nothing: two more connects granted the
  same list. Composio's managed Google app asks for its own fixed scopes.

**2026-10-19: Gmail works end to end on Render (read and send, with ASK-01).**
* The owner made Doddy's own Google OAuth client (Google Cloud project `doddy`, Web application client, redirect
  URI `https://backend.composio.dev/api/v1/auth-apps/add`, app in Testing with the owner as test user, Gmail API
  enabled in that project) and a Composio **custom** Gmail auth config, `ac_W0OsyA4HbILO`, with only the four
  Gmail scopes plus `openid email profile`. Render: `COMPOSIO_GMAIL_AUTH_CONFIG_ID=ac_W0OsyA4HbILO`,
  `DODDY_ATTEMPT_TTL_SECONDS=1800` (the 10-minute attempt expired twice while the owner was signing in; Composio's
  own `lk_…` link still expires after about 10 minutes).
* Connect → complete: `connected`. `grant_checked` verdict `ok`: `gmail.readonly`, `gmail.compose`, `gmail.send`,
  `gmail.modify`, `openid`, `userinfo.email`, `userinfo.profile`.
* ASK-01 live: `check_email` without an approval → 403 "Doddy has to ask first"; nothing read.
* First read failed with 502 `provider_unavailable`: the Gmail API was enabled in another Google Cloud project
  than the OAuth client's. After enabling it in `doddy`: `check_email` (owner's yes, max 5) → 200, 5 messages,
  receipt `succeeded`. Only the count and times were shown in the session.
* `send_email` (owner's yes on the exact card: to the owner's own address, subject "Doddy test") → 200,
  "sent", Gmail message id returned, receipt `succeeded`.
* Then `gmail/disconnect` → revoked and deleted, and `DODDY_APP_RETURN_URL` set back to
  `doddy-dev://connected-apps/return`.
* **Still to do:** the iPhone app talking to this server (new build from the main branch, token minted with a new
  `DODDY_SESSION_SIGNING_KEY`); leftover Composio connections from expired attempts (delete in Composio); a paid
  plan with a disk or an external database so connections survive the free plan's sleep; Google verification of
  the OAuth app before anyone but test users can connect (tokens of a Testing app expire after 7 days).

Earlier (2026-10-10): service `doddy` (`srv-db559odckfvc7390v2i0`, https://doddy.onrender.com) in workspace **SLIYD**,
web search verified there. That account is no longer the one in use; delete the old service there if it still runs.

## Secrets come from 1Password (ADR-493)
The values for every secret below live in 1Password (`docs/security/SECRETS_1PASSWORD.md`). After the first setup, change them with the sync tool rather than by typing in the dashboard:
```
op run --env-file=secrets/deploy.env.op -- node tools/secrets/sync.mjs --target render:doddy
```
It prints the plan. Run it again with `--apply --confirm <code>` to write it, then deploy by hand, because auto-deploy is off.

Two Render facts to know:
- **Every Render API read returns values,** so the Render API key can read every secret. It lives only in the owner-only 1Password vault.
- **`sync: false` doesn't work inside an environment group:** Render ignores those keys. So `render.yaml` puts the messaging secrets on the web service and on the worker as service-level `sync: false` (ADR-495), and Render asks for them twice when the Blueprint is created.

On 18 Oct 2026 the workspace also runs copies of `doddy-voice-token` and `doddy-gateway` on a non-default branch. They aren't managed by the sync tool (owner decision pending).

## Web search only (fastest path)

1. Render dashboard → your workspace → **New → Web Service** → repo `Bienos/doddy.2`, the default branch
   (`main` since 7 Nov 2026; `claude/loving-dirac-uuxoux` before). On a new Render account, first connect GitHub and give Render
   access to `Bienos/doddy.2` (Account Settings → Git Providers), or the repo cannot be fetched. Do **not** use
   New → Blueprint: `render.yaml` also creates the paid messaging services and Postgres.
   * Name `doddy`, region Frankfurt, plan Free, root directory `backend`
   * Build `npm ci --ignore-scripts && npm run build`, start `node dist/src/server.js`, health check path `/v1/health` (`render.yaml` has the full build line, which also builds Doddy Web)
2. Environment (Render → service → Environment). Type the secrets **there**, never in chat or git:

   | Key | Value |
   |---|---|
   | `NODE_VERSION` | `22` |
   | `DODDY_MODE` | `live` |
   | `DODDY_ENV` | `development` today. A build with the start-up check refuses to start on a live public host unless it is `production` (see "Production rules") |
   | `DODDY_HOST` | `0.0.0.0` |
   | `DODDY_PORT` | `10000` |
   | `DODDY_AUTH_MODE` | `signed` |
   | `DATABASE_URL` | **secret**: the Postgres connection string (ADR-525; see "Database" below). Without it the data is lost on every sleep |
   | `DATABASE_CA_CERT` | the database's root CA as PEM (Supabase: `prod-ca-2021.crt` from the project's Database settings) |
   | `DODDY_PUBLIC_BASE_URL` | the service's origin, e.g. `https://doddy-yaci.onrender.com` (no path) |
   | `DODDY_SESSION_SIGNING_KEY` | **secret**: Render's "Generate" button, or `openssl rand -base64 32`. Must decode to at least 32 bytes: a typed password or a 32-character hex string is refused |
   | `DODDY_SESSION_SIGNING_KEY_PREVIOUS` | optional, **secret**: only while rotating (see "Rotating the signing key"). The key `DODDY_SESSION_SIGNING_KEY` had before; accepted for checking, never for signing. Leave it out otherwise |
   | `DODDY_IDENTIFIER_KEY` | optional, **secret**: makes each iPhone's user id. Unset it is `DODDY_SESSION_SIGNING_KEY` itself, as before. Set it to that key's value before the first rotation |
   | `MONID_API_KEY` | **secret**: app.monid.ai → Access → API keys (`monid_live_…`) |

   Leave every `COMPOSIO_*` variable out (all of them, or all three Calendar ones plus a toolkit pair later).
3. Deploy. `GET https://<service>/v1/health` should answer `{"status":"ok"}` (since 12 Nov 2026 it says nothing
   else), and the start log's `listening` line should say `"mode":"live"` and name the running `commit`. With a phone
   token, `GET /v1/server` answers `{"mode":"live"}`. If the server refuses to start, the log names the variable
   (never its value).
4. Mint a phone token with the **same** signing key, on your computer:
   `cd backend && npm ci && npm run build && DODDY_SESSION_SIGNING_KEY=… npm run session:mint -- [user-uuid] [ttl-days]`
   (default 7 days, max 30). It is printed once and is a bearer credential: put it only into the app.
5. App: Settings → Connected Apps server → the https address and the token. Then Settings → Online accounts →
   Web search shows "Ready, no sign-in"; switch it on and ask Doddy something current.

Checks after a search: Render logs show `POST /v1/tools/run` with status 200; app.monid.ai shows the run and its cost.

## Production rules (the start-up check)
Decision `2026-11-14-production-rules` (part a of `2026-11-12-account-and-device-tokens`). Where the server runs decides, not `DODDY_ENV`: when `DODDY_MODE=live` and `DODDY_HOST` is not loopback (`127.0.0.1`, `::1`, `localhost`), the backend refuses to start, whatever `DODDY_ENV` says, while any of these is true. The log has one line for each, `Not starting. <setting> must be …`, naming the setting and never a value; the process exits with code 78 before it opens the database or a port.

| Setting | Has to be |
|---|---|
| `DODDY_ENV` | `production` |
| `DODDY_AUTH_MODE` | `supabase` (not `signed`) |
| `DODDY_SESSION_SIGNING_KEY` with `DODDY_ENV` other than `production` | owner-minted tokens beside Supabase sign-in are refused; with `DODDY_ENV=production` the key does not turn them on |
| `DODDY_DEVICE_SIGNUP` | `off` (`first-device` and `open`, guest sessions included, are refused) |
| `DODDY_DEVICE_INVITE_CODES` | unset |
| `DODDY_OWNER_CLAIM` | `closed` or unset (not `open`) |
| `COMPOSIO_COMPLETION_MODE` | `verifier` (not `callback`) |

A mock server or a loopback host is never refused by it. A server that started says `"productionRules":true` in its `listening` line.

Under `DODDY_ENV=production` with `DODDY_AUTH_MODE=supabase`, `DODDY_SESSION_SIGNING_KEY` (and, while rotating, `_PREVIOUS` and `DODDY_IDENTIFIER_KEY`) is read for three jobs only: the backend's session for a Doddy account on an iPhone (`POST /v1/session/account`), links to files Doddy made, and the proof of an iPhone's earlier data (`POST /v1/account/link-device/start`, `/undo`). Owner-minted tokens, device sessions and guest sessions are not accepted at any route and `POST /v1/session/device` is not served. Without the key, none of the three is set up. The signing key is still a secret in production; rotate it as below.

**This build refuses to start with the settings the live service has today** (`DODDY_ENV=development`, device sign-in `open`, `callback`). Deploying it and changing the settings go together, on the owner's yes, in the order of `docs/OWNER_QUEUE.md` 113. `render.yaml` keeps the live service's values on purpose: a Blueprint sync would apply new ones before that decision.

## Rotating the signing key
Decision `2026-11-14-backend-keys-per-purpose` (step b of `2026-11-12-account-and-device-tokens`). The server derives one key per job from `DODDY_SESSION_SIGNING_KEY` (device and owner sessions, links to files Doddy made; `backend/src/signingKeys.ts`) and puts a key id on everything it signs. Each iPhone's user id and the invite codes' counter ids come from a separate **identifier key** that is not rotated with the signing keys. A deploy of this change needs no new setting: tokens and links made before it keep working, and `DODDY_IDENTIFIER_KEY` unset means the signing key itself, as before.

To replace the signing key without signing anyone out, in this order (each step is a Render settings change and a deploy, so it waits for the owner's word):
1. **Pin the identifier key** (first rotation only): set `DODDY_IDENTIFIER_KEY` to the value `DODDY_SESSION_SIGNING_KEY` has now. The log should show the same sign-ins afterwards. Skip this step and every iPhone gets a new user id on the next key change.
2. **Move the key**: set `DODDY_SESSION_SIGNING_KEY_PREVIOUS` to the current `DODDY_SESSION_SIGNING_KEY`, and set `DODDY_SESSION_SIGNING_KEY` to a new `openssl rand -base64 32`. Deploy. New tokens and links carry the new key's id; everything made with the old key still checks. The `listening` line in the log says `"signingKeyPrevious":true` while the previous key is held. The server refuses to start, naming the settings and never a value, if either key is too short, if the two are the same key, or if `DODDY_SESSION_SIGNING_KEY_PREVIOUS` is set while `DODDY_IDENTIFIER_KEY` is not (so a rotation can't move identifiers by mistake; the voice token server follows the same rule with the same two settings).
3. **Remove the previous key** once the longest token has run out: 30 days after step 2 (a session lasts 30 days; a file link lasts a day, `DOCUMENT_LINK_TTL_SECONDS`). Delete `DODDY_SESSION_SIGNING_KEY_PREVIOUS` and deploy. A token still signed with the old key then stops working: an iPhone on a device session signs in again by itself with its device id; a token made with `npm run session:mint` has to be made again with the new key.

Mint tokens with the **current** key (`DODDY_SESSION_SIGNING_KEY`); the previous key never signs, here or in the server. Changing `DODDY_IDENTIFIER_KEY` is a different and much larger step: it gives every iPhone a new user id, so the stored owner and every stored row stops belonging to anyone. Don't, unless the data is meant to start over.

**Rolling the deploy back.** Reverting this change leaves every token and link made before it valid. Tokens and links made after it carry a key id, which the earlier code does not accept, so while the earlier build runs they stop working: a device session until the iPhone signs in again (the app does so by itself when the server answers 401), a minted token until it is made again, a file link until the app asks for a fresh one. That lasts until those tokens would have expired anyway (sessions up to 30 days, links a day), so roll back soon after the deploy or accept that those iPhones sign in again once. If no rotation has happened, nothing else changes: a rollback needs no settings change.

## iPhones of the account, and how long a join lasts
Decision `2026-11-14-stored-devices` (part c of `2026-11-12-account-and-device-tokens`). The backend stores each iPhone that signs in with its device id, so an account can list its iPhones and revoke one (`GET /v1/web/devices`, `DELETE /v1/web/devices/:id`; the screens are later changes), and an iPhone's join to another account (ADR-819) ends after **`DODDY_DEVICE_JOIN_DAYS`** days, 90 unless set, unless that iPhone signs in again with the same Apple or Google. The setting is a plain number from 1 to 3650, not a secret, and **needs no setting at deploy**: leave it unset for 90. Changing it later applies to every join from the next request on, because the end of a join is worked out from when it was last made.

What a deploy does: the first start over an existing database adds two small tables and two columns (additive, in the same start-up step as the other tables), gives every iPhone that already joined an account its row, and counts every earlier join's 90 days from that start, so no one is signed out. Tokens made before the change keep working. The log gets one content-free line, `device_revoked`, each time an iPhone is revoked, and rarely a warning, `device_seen_failed`, if the last-seen note can't be written; neither names an iPhone, an account or a token.

**Rolling the deploy back.** The tables and columns are ignored by the earlier code, so a rollback needs no settings change and loses nothing. While the earlier build runs it does not know about revokes or ended joins: a revoked iPhone's tokens work again and it can sign in again, joins don't expire, and unlinking a sign-in doesn't end its joins. The revokes already made are kept and apply again when the new build runs; joins made in between count their 90 days from that next start. Roll back only for as long as a revoke isn't needed.

## Adding the accounts later (Composio)

2026-10-11: on the new service the owner entered a Composio key, the Google Calendar pair and a Gmail pair, and the
server accepted them at startup (`COMPOSIO_COMPLETION_MODE=callback`, single-owner development). That checks only the
configuration's shape: no account has been connected or used through this server yet. For more toolkits (Drive,
Notion, Todoist), run `npm run setup:tools -- --create` (`ONLINE_ACCOUNTS.md`; it does not cover Calendar) and add
the printed `COMPOSIO_<TOOLKIT>_*` pairs, both values of a pair or neither. The three base values (`COMPOSIO_API_KEY`
and the `COMPOSIO_GOOGLECALENDAR_*` pair) are all or none: half a setup stops the server.

## Database (ADR-525)

Since 19 Oct 2026 the server keeps its data in Postgres, so a sleep, restart or deploy no longer loses connections,
switches, approvals or receipts. For testing it is the free Supabase project `doddy-gateway` (ref
`sliondswemhneuzehpoq`, Frankfurt):

* Schema `doddy_backend`, created by the migration `doddy_backend_schema`. The server creates its tables there at
  startup, from the numbered files in `backend/migrations/` (decision `2026-12-05-backend-migrations`): each file runs
  once and is recorded in `doddy_backend.schema_migrations`. The first start of that version over this database
  applies `001_initial_schema.sql`, which is the schema every earlier start created, so it changes nothing and is only
  recorded: the start log shows `{"event":"db_migrations_applied","applied":["001_initial_schema.sql"]}` once, and later
  starts log nothing about it. A start that can't get a table lock within 10 s fails and the next one tries again. The public API roles (`anon`, `authenticated`) have no access and the schema is not exposed by the Data API.
  Since decision `2026-11-12-backend-schema-not-exposed` every start also turns on row level security (no policies,
  not forced) on each of its tables and takes back anything `anon` or `authenticated` hold on them
  (`SCHEMA_GUARDS` in `backend/src/store.ts`). This works because the role `doddy_backend` owns the tables (read on
  12 Nov 2026): an owner isn't held to row level security unless it is forced. Keep it the owner; any other role
  without `BYPASSRLS` sees no rows.
* Login role `doddy_backend` (no other rights, 10 connections at most), through the **session pooler**:
  `postgresql://doddy_backend.sliondswemhneuzehpoq:<password>@aws-1-eu-central-1.pooler.supabase.com:5432/postgres`.
  The direct host `db.<ref>.supabase.co` is IPv6 only on the free plan, which Render can't reach.
* `DATABASE_CA_CERT` is Supabase's root CA (Dashboard → Database → Settings → SSL certificate, `prod-ca-2021.crt`).
* **New password:** Supabase → SQL editor: `alter role doddy_backend password '<new>';`, then change
  `DATABASE_URL` on Render. The 19 Oct password was generated in a Claude session and appears in its log: change it
  before real users arrive.
* **Free plan limits:** 500 MB, and the project pauses after a week without any use (Dashboard → Restore). Supabase
  Pro ($25 a month) removes the pause. Moving to another Postgres (Render Postgres, Neon) needs only a new
  `DATABASE_URL`.
* Checked on Render on 19 Oct: the log line `"store":"postgres"`, and all nine tables present in `doddy_backend`.

## Sign-in with Apple or Google (Supabase Auth, ADR-526)

The server can accept Doddy accounts from Supabase Auth: `DODDY_AUTH_MODE=supabase` and
`SUPABASE_URL=https://sliondswemhneuzehpoq.supabase.co`. It checks each access token against the project's public
keys; no Supabase secret is needed. In development, when `DODDY_SESSION_SIGNING_KEY` is also set, the owner's minted
token keeps working next to it; production accepts Supabase sign-ins only.

Before people can sign in (owner):
1. Supabase → Authentication → Sign In / Providers → **Apple**: on; Client IDs: the app's bundle ID. Needs the paid
   Apple Developer team and the Sign in with Apple capability on the App ID (go-live checklist A5).
2. Google Cloud → APIs & Services → Credentials → Create OAuth client ID → **iOS**, with the app's bundle ID. Then
   Supabase → Providers → **Google**: on; Client IDs: that iOS client ID.
3. The app's sign-in screens (not built yet, see ADR-526).

## Google and Apple on the web (ADR-818)

Doddy Web can sign in with Google or Apple: into the person's own account once they have linked one to it (from the
iPhone, or from a browser signed in with a code), and, for someone new, into a new account made on the web after they
press "Create my Doddy account" (only with `DODDY_WEB_SIGNUP=open`, which the owner asked for on 3 Nov 2026; since decision `2026-11-12-voice-token-fair-share` the default is `off`, and a new person is asked to make the account in the iPhone app first). This is separate from `DODDY_AUTH_MODE`: the iPhone keeps its own session,
and the auth mode stays `signed`. Checked on 3 Nov 2026: in the project `doddy-gateway` (`sliondswemhneuzehpoq`),
Google and Apple are **off** and email is on; no one has signed in through it.

Owner steps, in this order (each is in your own account; nothing here is a secret except the Apple key in step 2):

1. **Google.** Google Cloud console → APIs & Services → OAuth consent screen (External, app name Doddy, your support
   email). Then Credentials → Create credentials → OAuth client ID → **Web application**. Authorised redirect URI:
   `https://sliondswemhneuzehpoq.supabase.co/auth/v1/callback`. Copy the client ID and secret into Supabase →
   Authentication → Sign In / Providers → **Google** → on → Save.
2. **Apple** (needs the paid team, which you have since 2 Nov). Apple Developer → Certificates, Identifiers & Profiles:
   the App ID `com.bienos.doddy2.dev` with Sign in with Apple on; a **Services ID** (e.g. `com.bienos.doddy2.web`) with
   Sign in with Apple on, domain `sliondswemhneuzehpoq.supabase.co`, return URL
   `https://sliondswemhneuzehpoq.supabase.co/auth/v1/callback`; a **Key** with Sign in with Apple (download the `.p8`
   once). Then Supabase → Providers → **Apple** → on: Client IDs = the Services ID (and the bundle ID, for a later iPhone
   sign-in), Secret Key = the one Supabase's Apple page generates from the `.p8`, Key ID and Team ID. Apple's secret
   expires after six months at most: put a reminder in the calendar.
3. **Supabase → Authentication → URL Configuration → Redirect URLs:** add
   `https://doddy-yaci.onrender.com/v1/web/oauth/callback` (and the custom domain's, once `app.doddy.lol` is used).
   Without it Supabase sends people to its Site URL instead and the sign-in fails.
4. **Supabase → Providers → Email: off** (recommended). The server refuses email sessions anyway, but nobody needs them.
5. **Render → `doddy` → Environment:** `SUPABASE_URL=https://sliondswemhneuzehpoq.supabase.co` and
   `SUPABASE_PUBLISHABLE_KEY=` the project's publishable key (Supabase → Project Settings → API keys, `sb_publishable_…`;
   never the `sb_secret_…` one: the server refuses to start with it). Optional: `DODDY_WEB_SIGNIN_PROVIDERS=google` to
   offer Google alone until Apple is set up; `DODDY_WEB_SIGNUP=open` to let new accounts be made on the web (unset or
   `off`: Google and Apple open an existing account only, and a new person is told to make theirs in the iPhone app first).
   **Recommended:** `SUPABASE_SECRET_KEY` (the `sb_secret_…` key, from 1Password item `supabase-secret-key`). With it,
   deleting a Doddy account also deletes the person's Supabase sign-in (their name and email); without it the deletion
   says that part is still owed, and it stays in Supabase until you remove it there (Authentication, Users).
6. Deploy a build that has ADR-818 (Render's Branch must be the default branch, see STATUS.md).

**Check after deploying:** `GET https://doddy-yaci.onrender.com/v1/web/sign-in-options` answers
`{"providers":["google","apple"]}`; the sign-in page shows "Continue with Google"; an unlinked Google account comes
back to "Make a Doddy account with Google?", and Create my Doddy account opens an empty workspace; after Link Google on
the iPhone, Continue with Google opens that iPhone's account.

**Rollback:** unset `SUPABASE_PUBLISHABLE_KEY` and redeploy. The buttons disappear and the code works as before; linked
sign-ins stay in `web_identities` until an account is deleted. Accounts made on the web (`web_accounts`) can't sign in
while the buttons are off: turn them back on, or delete those accounts. To end every Google or Apple link at once:
`DELETE FROM doddy_backend.web_identities;`.

## Free plan caveats

* Sleeps after idle time, so the first request (and an OAuth return) can be slow.
* Without `DATABASE_URL` a live server on a public host refuses to start (ADR-671): PGlite on the instance disk
  **resets on restart and redeploy**, which would hand the server to its next caller. With it (ADR-525), nothing
  is lost. PGlite is for loopback development and mock mode only.
* Free plan is fine for one owner testing; it is not a production setup.

## Still not production

Live + production needs `DODDY_AUTH_MODE=supabase` (ADR-526) and `DATABASE_URL`, and the server refuses to start
without them. Until the app has its sign-in screens, the owner uses a minted bearer token in development.
