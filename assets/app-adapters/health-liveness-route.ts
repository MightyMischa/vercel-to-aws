import { NextResponse } from 'next/server'

/**
 * Liveness probe — "is this process up and answering HTTP?"
 *
 * Touches nothing on purpose: no database, no Redis, no auth, no RLS context.
 * Readiness ("can this task serve real traffic?") stays with GET /api/health,
 * which probes Postgres. The two must never be merged — a liveness check that
 * depends on the database would make the orchestrator restart healthy tasks
 * during a database incident and turn an outage into a restart storm.
 *
 * Public route: covered by the `/api/health` prefix in the middleware
 * allowlist (API_PUBLIC_ROUTES). GET is CSRF-exempt. `force-dynamic` so the
 * handler actually runs per request instead of being prerendered — a static
 * 200 would say nothing about the event loop.
 */

export const runtime = 'nodejs'
export const dynamic = 'force-dynamic'

interface LiveResponse {
  status: 'ok'
}

export function GET(): NextResponse<LiveResponse> {
  return NextResponse.json(
    { status: 'ok' },
    { headers: { 'Cache-Control': 'no-store, max-age=0' } },
  )
}
