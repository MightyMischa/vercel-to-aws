import { NextResponse } from 'next/server'
import { prisma } from '@/lib/prisma'
import { withAuthFlowContext } from '@/lib/rls-context'
import { probeValkey } from '@/lib/rate-limit-store-valkey'

/**
 * Healthcheck endpoint for uptime monitors, the ALB target group and the
 * Capacitor mobile app.
 *
 * Probes the two stateful dependencies (Postgres + the shared rate-limit
 * backend) and reports a structured status. Postgres failure is treated as
 * fatal (returns 503) because every meaningful request path needs it. The
 * rate-limit backend is degraded-but-OK because the limiter falls back to its
 * per-task in-memory store when the remote backend is unset or unreachable —
 * and because the ALB kills tasks on this endpoint, so a shared-cache outage
 * must never become a rolling task restart.
 *
 * LATENCY IS THE OTHER HALF OF THAT ARGUMENT
 * ------------------------------------------
 * Reporting `rateLimitStore: 'fail'` with a 200 only protects the task if the
 * handler ANSWERS. A probe that hangs is indistinguishable from a dead task:
 * the target group times the request out, counts a failure, and after
 * `UnhealthyThresholdCount` consecutive failures ECS replaces the task — the
 * exact rolling restart the status contract above exists to prevent.
 *
 * The numbers this endpoint is designed against:
 *   - `terraform/modules/ecs-express-service` configures the PATH only
 *     (`health_check_path`, main.tf:70). `aws_ecs_express_gateway_service` has
 *     no interval/timeout/threshold attribute, so Express Mode's managed target
 *     group runs on the ALB defaults: 30 s interval, **5 s timeout**, 2
 *     consecutive failures ⇒ unhealthy. That 5 s is the number to beat, and it
 *     is a default rather than a value we set — so the margin has to be wide.
 *   - Worst case here is budgeted at **2 s**: every probe is bounded by
 *     `PROBE_BUDGET_MS` (2000) AND they run concurrently, so the total is one
 *     budget, not their sum. 2 s against a 5 s timeout leaves 3 s for TLS, the
 *     event loop, and a tighter managed default than the documented ALB one.
 *
 * Before this, only the Upstash branch was bounded: `prisma.$queryRaw` had no
 * ceiling at all (a saturated Prisma pool waits `pool_timeout` — 10 s by
 * default, twice the health-check timeout) and the Valkey branch relied
 * entirely on budgets owned by another module. A slow dependency, not a dead
 * one, was enough to take healthy tasks out of service.
 *
 * WHICH BACKEND IS PROBED
 * -----------------------
 * `resolveRateLimitBackend()` mirrors `createRateLimitStore()`
 * (src/lib/rate-limit.ts) exactly, including its fallbacks: a backend named in
 * `RATE_LIMIT_BACKEND` whose credentials are missing resolves to `memory`,
 * because that is what the limiter actually ends up using. Before this, the
 * probe hard-coded Upstash — so an ECS deployment running
 * `RATE_LIMIT_BACKEND=valkey` reported `redis: "disabled"` whether ElastiCache
 * was healthy, dead, or misconfigured. A shared limiter that has silently
 * degraded to per-task counters is exactly the thing this endpoint exists to
 * surface (`adminLoginRateLimiter` becomes `limit × taskCount`).
 *
 * WHICH TASK ANSWERED
 * -------------------
 * `taskId` is the last segment of this task's ARN, read once from the ECS task
 * metadata endpoint and cached for the life of the process. It exists because
 * two of phase 5's success criteria — "the same page returns the same ISR
 * state on both tasks" and "a rate limit is shared across both" — are claims
 * about more than one task, and behind a single ALB endpoint nothing in any
 * response said which task served it. With this field a `curl` loop against
 * the public endpoint enumerates the tasks actually taking traffic.
 *
 * What it does NOT do, so nobody over-reads it: the id is emitted by THIS
 * route only. No other response carries it, so an ISR page render or a 429
 * still cannot be attributed to a task — a loop interleaving /api/health with
 * another path proves both tasks are in rotation, not which of them served
 * that other path. Closing that gap means an `X-Acme-Task` on every
 * response, which is src/middleware.ts plus a shared resolver module (the App
 * Router type-checks route.ts exports, so it cannot be exported from here).
 * Related and separate: as of this commit the app has no ISR surface to
 * measure at all — the tree's only `export const revalidate` sits in
 * src/app/api/announcements/public/active/route.ts NEXT TO
 * `dynamic = 'force-dynamic'`, which disables the route cache outright, and
 * every other shared-cache user is an `unstable_cache` behind auth. So phase
 * 5's criterion as literally worded ("the same page returns the same ISR
 * state on both") has no subject. The executable replacement — what can and
 * what cannot be demonstrated with the two fields below — is written out in
 * docs/operations/aws-staging-db-runbook.md, "Verifying the two-task
 * criteria". Do not satisfy the old wording by adding a `revalidate` page.
 *
 * Disclosure, deliberately: the field is public, like the rest of this
 * payload. A reader learns that we run on ECS, roughly how many tasks are in
 * rotation, and when one is replaced. An ECS task id is an opaque
 * cluster-local identifier, not a credential — it addresses nothing without
 * IAM, and it is no more revealing than `version` and `rateLimitBackend`,
 * which this endpoint has always published. It is omitted entirely off ECS and
 * reads `'unknown'` when the metadata endpoint exists but cannot be read, so
 * it never claims an identity it did not actually resolve.
 *
 * Contract (stable, do not break — uptime monitors parse this):
 *   200 OK  — { status: 'ok', db: 'ok',
 *              redis: 'ok' | 'disabled' | 'fail',
 *              rateLimitBackend: 'memory' | 'redis' | 'valkey',
 *              rateLimitStore: 'ok' | 'disabled' | 'fail',
 *              version, timestamp, taskId? }
 *   503     — { status: 'degraded', db: 'fail', …same fields…, reason }
 *
 * `redis` is kept as a permanent alias of `rateLimitStore`: external monitors
 * already parse that key, so the field is ADDED next to it rather than
 * renamed. Its meaning widened (it now answers for whichever remote backend is
 * configured, not only Upstash) but its value domain did not. `taskId` is
 * additive in the same way, and mirrored into an `X-Acme-Task` response
 * header so a verification loop can read it with `curl -sI`.
 *
 * Public route — no auth, no CSRF (GET is automatically CSRF-exempt). The
 * middleware allowlist (`API_PUBLIC_ROUTES`) covers `/api/health` so an
 * unauthenticated probe does not get redirected to login.
 *
 * Cache-Control: no-store — uptime monitors expect the live status, not a
 * cached one. The route runs on the Node.js runtime (required by Prisma, and
 * by the `ioredis` load behind the Valkey probe).
 */

export const runtime = 'nodejs'
export const dynamic = 'force-dynamic'

type CheckStatus = 'ok' | 'fail' | 'disabled'
type RateLimitBackend = 'memory' | 'redis' | 'valkey'

interface HealthResponse {
  status: 'ok' | 'degraded'
  db: CheckStatus
  /** Alias of `rateLimitStore` — kept for uptime monitors that parse this key. */
  redis: CheckStatus
  rateLimitBackend: RateLimitBackend
  rateLimitStore: CheckStatus
  version: string
  timestamp: string
  /** Absent off ECS; `'unknown'` when the metadata endpoint could not be read. */
  taskId?: string
  reason?: string
}

/**
 * Per-probe ceiling, and — because the probes run concurrently — the whole
 * handler's ceiling too. Sized against the 5 s ALB health-check timeout
 * documented in the header. Raising it eats that margin; halving it would
 * start failing a healthy-but-cold Postgres connection.
 */
const PROBE_BUDGET_MS = 2000

/**
 * The task-metadata lookup is not a dependency probe and must never be the
 * reason a health check is slow: 300 ms against a link-local endpoint
 * (169.254.170.2) that normally answers in single-digit milliseconds. It runs
 * concurrently with the real probes, so it adds nothing to the worst case, and
 * it is skipped outright where the endpoint does not exist.
 */
const TASK_METADATA_BUDGET_MS = 300

/** Reported on ECS when the metadata endpoint could not be read. */
const UNKNOWN_TASK = 'unknown'

/** First non-blank value, trimmed. `CACHE_KEY_PREFIX=""` is a real config. */
function firstNonEmpty(...values: Array<string | undefined>): string | undefined {
  for (const value of values) {
    const trimmed = value?.trim()
    if (trimmed) return trimmed
  }
  return undefined
}

/**
 * Platform-neutral build identifier.
 *
 * `VERCEL_GIT_COMMIT_SHA` is undefined on ECS, so `version` read `unknown` on
 * exactly the deployment this migration is about. The honest identifier there
 * is the image tag (`staging-<sha>`). `NEXT_PUBLIC_APP_VERSION` is the single
 * name for it across server and browser — the client Sentry release needs the
 * `NEXT_PUBLIC_` prefix to be inlined at all — and `CACHE_KEY_PREFIX` is kept
 * as a second rung because cache-handler.js already uses that same value as
 * its key namespace, so wherever it is set the two agree by construction.
 *
 * STATUS ON ECS TODAY, verified against the tree rather than assumed:
 *   - `CACHE_KEY_PREFIX` IS set. `terraform/staging/env/main.tf` puts
 *     `var.web_image_tag` into the web service's `extra_environment` — the
 *     same string it interpolates into the container `image` — so `version`
 *     reads `staging-<sha>` on the running tasks and cannot drift from the
 *     artefact they run. cache-handler.js uses that same value as its Valkey
 *     key namespace, so the two agree by construction, which is what lets
 *     "both tasks report the same version" stand as evidence that both are on
 *     one cache namespace.
 *   - `NEXT_PUBLIC_APP_VERSION` is set NOWHERE, and it is not a drop-in for
 *     the rung below it. Only a Dockerfile `ARG`+`ENV` before `next build`
 *     plus a `--build-arg` in .github/workflows/ecr-publish-staging.yml
 *     inlines it into the CLIENT bundle, which is the one thing that fixes
 *     the browser Sentry release. Putting it in `extra_environment` instead
 *     would change this server-side field, outrank CACHE_KEY_PREFIX, and
 *     leave the client release exactly as unset as it is today.
 *   - `VERCEL_GIT_COMMIT_SHA` does not exist off Vercel, and
 *     `npm_package_version` is unset because the image runs `node server.js`
 *     directly rather than through a package script (Dockerfile CMD).
 * So on ECS the second rung is the one that answers, and off ECS (local dev,
 * CI, tests) the chain still ends at `'unknown'`.
 *
 * Resolved per request rather than at module load so a task-definition change
 * does not need a new image to show up.
 */
function resolveVersion(): string {
  return (
    firstNonEmpty(
      process.env.NEXT_PUBLIC_APP_VERSION,
      process.env.CACHE_KEY_PREFIX,
      process.env.VERCEL_GIT_COMMIT_SHA?.slice(0, 7),
      process.env.npm_package_version,
    ) ?? 'unknown'
  )
}

/**
 * Bound a probe. Resolves to `onTimeout` instead of rejecting, so one slow
 * dependency degrades its own field and nothing else.
 *
 * The underlying work is NOT cancelled — Prisma has no per-query abort — but
 * it is a `SELECT 1`, and its pool slot is released when it eventually
 * settles. What this guarantees is that the RESPONSE stops waiting for it.
 *
 * Requirement on callers: `work` must resolve, never reject. Every probe below
 * catches its own errors and answers with a status, so a rejection arriving
 * after the guard already won would have no handler left. No blanket `.catch`
 * here on purpose — that would turn a genuine bug into a silent `'ok'`.
 */
function withBudget<T>(work: Promise<T>, ms: number, label: string, onTimeout: T): Promise<T> {
  let timer: ReturnType<typeof setTimeout> | undefined
  const guard = new Promise<T>((resolve) => {
    const handle = setTimeout(() => {
      console.error(`[health] ${label} probe exceeded its ${ms}ms budget`)
      resolve(onTimeout)
    }, ms)
    // A guard on a request path must never hold the process open.
    ;(handle as unknown as { unref?: () => void }).unref?.()
    timer = handle
  })
  return Promise.race([work, guard]).finally(() => {
    if (timer) clearTimeout(timer)
  })
}

async function checkDb(): Promise<CheckStatus> {
  try {
    await prisma.$queryRaw`SELECT 1`
    return 'ok'
  } catch (err) {
    console.error('[health] db probe failed:', err)
    return 'fail'
  }
}

/**
 * The backend the limiter will ACTUALLY use, not the one the env var asks for.
 * Mirrors `createRateLimitStore()` including its "requested but unconfigured
 * ⇒ memory" fallbacks; an unknown value is memory there too.
 */
function resolveRateLimitBackend(): RateLimitBackend {
  const requested = (process.env.RATE_LIMIT_BACKEND || 'memory').toLowerCase()

  if (requested === 'valkey') {
    return process.env.VALKEY_URL ? 'valkey' : 'memory'
  }
  if (requested === 'redis') {
    return process.env.UPSTASH_REDIS_REST_URL && process.env.UPSTASH_REDIS_REST_TOKEN
      ? 'redis'
      : 'memory'
  }
  return 'memory'
}

async function checkUpstash(): Promise<CheckStatus> {
  const url = process.env.UPSTASH_REDIS_REST_URL
  const token = process.env.UPSTASH_REDIS_REST_TOKEN
  if (!url || !token) return 'disabled'

  try {
    const res = await fetch(`${url}/ping`, {
      headers: { Authorization: `Bearer ${token}` },
      signal: AbortSignal.timeout(PROBE_BUDGET_MS),
    })
    if (!res.ok) return 'fail'
    return 'ok'
  } catch (err) {
    console.error('[health] redis probe failed:', err)
    return 'fail'
  }
}

/**
 * CAPABILITY probe over the connection the limiters already hold — no extra
 * socket per health check, and no throw: `probeValkey` swallows everything and
 * answers with a boolean.
 *
 * It runs the limiter's own `EVAL`, NOT a `PING`, and the distinction is the
 * whole point of this field. `PING` proves a reachable socket; the limiter runs
 * on `EVAL`. An endpoint can answer `PONG` and still refuse `EVAL` — a
 * restrictive ACL, a Valkey without scripting, or the cluster-mode endpoint
 * this deployment is documented as ASSUMING it is not (see the "Cluster mode"
 * section in src/lib/rate-limit-store-valkey.ts: the store constructs the
 * standalone client on an unproven guess, and a cluster-mode server answers
 * every EVAL with MOVED). In each of those cases a PING probe reports
 * `rateLimitStore: "ok"` while `adminLoginRateLimiter` is silently per-task —
 * precisely the failure this endpoint exists to make visible.
 *
 * The timeouts are deliberately left at the store's own defaults (1000 ms
 * connect + 1000 ms command = the same 2 s ceiling the Upstash probe uses).
 * Passing wider ones here would leak into the PROCESS-WIDE `ioredis` client
 * whenever the probe happens to be what constructs it, and the rate limiters
 * would inherit a connect budget they never asked for. The probe's cleanup DEL
 * is fire-and-forget inside the store for the same reason — it must not add a
 * third command budget to a 2 s ceiling.
 *
 * Those budgets belong to another module, and one step of this call — the
 * dynamic `ioredis` import — is covered by neither of them. `withBudget` in
 * the caller is what actually holds the 2 s ceiling for this route; the
 * `.catch` keeps a future throwing `probeValkey` from becoming a 500 on the
 * readiness path.
 */
async function checkValkey(): Promise<CheckStatus> {
  const url = process.env.VALKEY_URL
  if (!url) return 'disabled'

  const usable = await probeValkey({ url }).catch(() => false)
  if (!usable) {
    // Visible in CloudWatch: the rate limiter is per-task until this recovers.
    console.error(
      '[health] valkey probe failed: the rate-limit script did not run within the probe budget',
    )
  }
  return usable ? 'ok' : 'fail'
}

function checkRateLimitStore(backend: RateLimitBackend): Promise<CheckStatus> {
  if (backend === 'valkey') return checkValkey()
  if (backend === 'redis') return checkUpstash()
  // Per-task in-memory counters — nothing remote to probe. Same value this
  // endpoint has always reported for "no shared backend configured".
  return Promise.resolve('disabled')
}

/**
 * Cached task identity, keyed by the metadata URI so it is resolved exactly
 * once per container. The URI is injected per task and never changes at
 * runtime; keying on it (rather than a bare flag) also keeps the cache honest
 * when a test drives two different endpoints through the same module.
 */
let taskIdCache: { uri: string; promise: Promise<string> } | null = null

async function fetchTaskId(uri: string): Promise<string> {
  try {
    const res = await fetch(`${uri}/task`, {
      signal: AbortSignal.timeout(TASK_METADATA_BUDGET_MS),
      cache: 'no-store',
    })
    if (!res.ok) return UNKNOWN_TASK
    const payload = (await res.json()) as { TaskARN?: unknown } | null
    const arn = typeof payload?.TaskARN === 'string' ? payload.TaskARN : ''
    // arn:aws:ecs:<region>:<account>:task/<cluster>/<taskId>
    const taskId = arn.split('/').pop()?.trim()
    return taskId || UNKNOWN_TASK
  } catch (err) {
    console.error('[health] task metadata lookup failed:', err)
    return UNKNOWN_TASK
  }
}

/**
 * `null` off ECS — local dev, CI and Vercel have no metadata endpoint, so
 * `ECS_CONTAINER_METADATA_URI_V4` is simply absent and nothing is fetched at
 * all. That is what keeps this from making the route slower or flakier
 * anywhere but Fargate, and why the field is omitted rather than faked there.
 *
 * A failed lookup is NOT cached (`'unknown'` drops the entry), so a transient
 * metadata blip is retried on the next probe instead of pinning the task to
 * `'unknown'` for its whole life. A successful one is cached forever: the id
 * cannot change without the process being replaced. Concurrent probes share
 * the in-flight promise, so a burst of health checks is still one lookup.
 *
 * The budget is enforced HERE as well as by the `AbortSignal` inside
 * `fetchTaskId`: an abort signal only bounds a fetch implementation that
 * honours it, and this must never be the reason readiness misses its ceiling.
 * Identity is a convenience; the health check is not allowed to wait for it.
 */
function resolveTaskIdentity(): Promise<string | null> {
  const uri = process.env.ECS_CONTAINER_METADATA_URI_V4
  if (!uri) return Promise.resolve(null)

  if (taskIdCache?.uri === uri) return taskIdCache.promise

  // Annotated: the callback below refers to `promise` itself, and an explicit
  // type keeps that out of inference.
  const promise: Promise<string> = withBudget(
    fetchTaskId(uri),
    TASK_METADATA_BUDGET_MS,
    'task-metadata',
    UNKNOWN_TASK,
  ).then((taskId) => {
    if (taskId === UNKNOWN_TASK && taskIdCache?.promise === promise) taskIdCache = null
    return taskId
  })
  taskIdCache = { uri, promise }
  return promise
}

export async function GET(): Promise<NextResponse<HealthResponse>> {
  return withAuthFlowContext(async () => {
  const rateLimitBackend = resolveRateLimitBackend()
  // Concurrent AND individually bounded: the handler's worst case is ONE
  // budget (2 s), not the sum of them — the property the 5 s health-check
  // timeout is judged against.
  const [db, rateLimitStore, taskId] = await Promise.all([
    withBudget(checkDb(), PROBE_BUDGET_MS, 'db', 'fail' as CheckStatus),
    withBudget(
      checkRateLimitStore(rateLimitBackend),
      PROBE_BUDGET_MS,
      'rate-limit-store',
      'fail' as CheckStatus,
    ),
    resolveTaskIdentity(),
  ])

  const body: HealthResponse = {
    status: db === 'ok' ? 'ok' : 'degraded',
    db,
    // A failing shared rate-limit backend never fails the health check: the
    // ALB kills tasks on this route, and losing cross-task counters is a
    // degradation, not an inability to serve. Same contract Upstash always had.
    redis: rateLimitStore,
    rateLimitBackend,
    rateLimitStore,
    version: resolveVersion(),
    timestamp: new Date().toISOString(),
    ...(taskId ? { taskId } : {}),
  }
  // A timed-out db probe is a failed one: the task cannot serve, and answering
  // 503 in 2 s is strictly better than letting the target group time out at 5 s
  // and reach the same verdict with the request still hanging.
  if (body.status === 'degraded') body.reason = 'database probe failed'

  const headers = new Headers({ 'Cache-Control': 'no-store, max-age=0' })
  // Same value as the payload field, for verification loops that would rather
  // read a header than parse JSON. Present on the 503 too.
  if (taskId) headers.set('X-Acme-Task', taskId)

  return NextResponse.json(body, {
    status: body.status === 'ok' ? 200 : 503,
    headers,
  })
  }) // end withAuthFlowContext
}
