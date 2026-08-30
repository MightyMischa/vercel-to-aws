#!/usr/bin/env node
/**
 * run-cron-job — fires exactly one of the application's CRON_SECRET-gated cron
 * routes and turns its answer into an exit code.
 *
 * Why this exists at all
 * ---------------------
 * Off Vercel nothing triggers `/api/cron/*` any more: `vercel.json` lost its
 * `crons` array (commit ade1397c3) and the Inngest app that was meant to take
 * them over registers zero functions. On AWS the schedule comes from EventBridge
 * Scheduler, and the schedule's target is an ECS RunTask that runs this script.
 *
 * Why not an EventBridge API destination, which would need no container:
 * API destinations impose a hard **5 second** client-execution timeout on the
 * endpoint ("EventBridge requests to an API destination endpoint must have a
 * maximum client execution timeout of 5 seconds",
 * https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-api-destinations.html).
 * `run-daily` fans out to sixteen sub-jobs in one request and budgets 300 s
 * (`src/app/api/cron/run-daily/route.ts`), so every invocation would time out and
 * then be retried up to 185 times. A task that owns its own timeout is the only
 * shape that fits.
 *
 * Why it calls over HTTPS instead of importing the job modules
 * ----------------------------------------------------------
 * The work lives in `src/lib/cron/*.ts` behind `@/` path aliases and is compiled
 * only as part of the Next build; there is no plain-JS entrypoint to import. The
 * routes, on the other hand, are already deployed, already authenticated and
 * already the path production exercised on Vercel for a year.
 *
 * The silent-success trap this closes
 * -----------------------------------
 * `run-daily` answers **HTTP 200 even when sub-jobs failed** — it collects a
 * `results[]` array and reports `summary.failed`. Treating 200 as success would
 * make a night where all sixteen jobs failed look identical to a clean one. So a
 * non-zero `summary.failed` is an exit code here, not a log line.
 *
 * Usage (as an ECS task command override):
 *   node scripts/aws/run-cron-job.mjs run-daily
 *
 * Env:
 *   CRON_SECRET          required — the bearer token `authenticateCronRequest`
 *                        compares in constant time (`src/lib/cron-auth.ts`).
 *   APP_BASE_URL         required — origin without a trailing slash, e.g.
 *                        https://app.example.com. Falls back to
 *                        NEXT_PUBLIC_APP_URL so one task definition can carry
 *                        either name.
 *   CRON_HTTP_TIMEOUT_MS optional — default 340000, deliberately below the ALB's
 *                        350 s idle timeout so the client, not the load
 *                        balancer, is the thing that gives up first.
 *
 * Exit codes:
 *   0  the route answered 2xx and reported no failed sub-job
 *   1  the route answered non-2xx, timed out, or reported summary.failed > 0
 *   2  misconfiguration (bad argument, missing env) — nothing was invoked
 */

const LOG_PREFIX = '[run-cron-job]'

/**
 * One machine-readable line per run.
 *
 * The literal `OK` / `FAILED` token before the JSON is load-bearing, not
 * decoration: EventBridge Scheduler considers a schedule delivered the moment
 * RunTask accepts it, so a task that exits 1 is invisible to the scheduler's own
 * metrics. A CloudWatch Logs metric filter on "[run-cron-job] FAILED" is what
 * turns a failed job back into an alarm, and a filter pattern is a literal
 * substring match — it cannot reach into the JSON.
 */
function emit(payload) {
  console.log(`${LOG_PREFIX} ${payload.ok ? 'OK' : 'FAILED'} ${JSON.stringify(payload)}`)
}

/**
 * Stop with a code, without calling process.exit().
 *
 * process.exit() forces the process down "even if there are still asynchronous
 * operations pending", and writes to a pipe - which is exactly what container
 * logging is - are asynchronous. Exiting that way can truncate the very line the
 * CloudWatch alarm is built on, turning a failed job into a silent one. Setting
 * process.exitCode and returning lets the runtime flush first.
 */
function stop(code, message) {
  if (message) console.error(`${LOG_PREFIX} ${message}`)
  process.exitCode = code
}

// The two dispatchers answer HTTP 200 with a per-job summary rather than an
// error status, so for THEM a 200 alone proves nothing. A body that cannot be
// read or parsed, or a summary without a numeric `failed`, is a failure here -
// not an unknown to be optimistically rounded down.
const DISPATCHERS = new Set(['run-daily', 'run-weekly'])

async function main() {
  const job = process.argv[2]

  // A schedule is infrastructure, not user input, but the job name still lands
  // in a URL path. Refusing anything but a bare slug keeps a mis-templated
  // schedule from turning into a request against some other route.
  if (!job || !/^[a-z0-9][a-z0-9-]*$/.test(job)) {
    return stop(2, `usage: node scripts/aws/run-cron-job.mjs <job-slug>   (got: ${JSON.stringify(job)})`)
  }

  const secret = process.env.CRON_SECRET
  if (!secret) return stop(2, 'CRON_SECRET is required')

  const baseUrl = (process.env.APP_BASE_URL || process.env.NEXT_PUBLIC_APP_URL || '').replace(/\/+$/, '')
  if (!baseUrl) return stop(2, 'APP_BASE_URL (or NEXT_PUBLIC_APP_URL) is required')

  const timeoutMs = Number(process.env.CRON_HTTP_TIMEOUT_MS || 340_000)
  if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
    return stop(2, `CRON_HTTP_TIMEOUT_MS is not a positive number: ${process.env.CRON_HTTP_TIMEOUT_MS}`)
  }

  const url = `${baseUrl}/api/cron/${job}`
  const startedAt = Date.now()

  let res
  try {
    res = await fetch(url, {
      method: 'GET',
      headers: { authorization: `Bearer ${secret}` },
      signal: AbortSignal.timeout(timeoutMs),
    })
  } catch (err) {
    // TimeoutError is what AbortSignal.timeout throws; anything else is a
    // network or DNS failure. Both are the same outcome for the scheduler: the
    // job did not run.
    emit({ job, url, ok: false, durationMs: Date.now() - startedAt, error: err?.name || 'FetchError', message: String(err?.message || err) })
    return stop(1)
  }

  // fetch() resolves as soon as the headers arrive, so the body is a second
  // place the request can fail - a timeout mid-stream, a truncated response, a
  // reset connection. Swallowing that and continuing with an empty string would
  // make a 2xx with no readable body look like a clean run.
  let bodyText
  try {
    bodyText = await res.text()
  } catch (err) {
    emit({ job, url, ok: false, httpStatus: res.status, durationMs: Date.now() - startedAt, error: err?.name || 'BodyReadError', message: String(err?.message || err) })
    return stop(1)
  }

  const durationMs = Date.now() - startedAt

  let body = null
  try {
    body = JSON.parse(bodyText)
  } catch {
    // Non-JSON is legitimate for an error page; the status still decides, except
    // for the dispatchers, which are handled below.
  }

  const summary = body && typeof body === 'object' ? body.summary : undefined
  const failedJobs = Array.isArray(body?.results)
    ? body.results.filter((r) => r && r.status === 'error').map((r) => `${r.job}: ${r.error ?? 'error'}`)
    : []

  let ok = res.ok
  let reason
  if (!res.ok) {
    reason = `HTTP ${res.status}`
  } else if (DISPATCHERS.has(job) && !Number.isFinite(summary?.failed)) {
    // A 200 from a dispatcher without a numeric summary.failed means the body
    // was truncated, or the route changed shape. Either way the per-job outcome
    // is unknown, and unknown is not success.
    ok = false
    reason = 'dispatcher answered 200 without a numeric summary.failed'
  } else if (Number.isFinite(summary?.failed) && summary.failed > 0) {
    ok = false
    reason = `${summary.failed} of ${summary.total ?? '?'} sub-jobs failed`
  }

  emit({
    job,
    url,
    ok,
    httpStatus: res.status,
    durationMs,
    ...(reason ? { reason } : {}),
    ...(summary ? { summary } : {}),
    ...(failedJobs.length ? { failedJobs } : {}),
    ...(res.ok ? {} : { body: bodyText.slice(0, 500) }),
  })

  return stop(ok ? 0 : 1)
}

await main()
