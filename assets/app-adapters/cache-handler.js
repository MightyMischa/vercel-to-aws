'use strict'

/**
 * Shared ISR / data cache handler for Next 14 (`cacheHandler` in next.config.js).
 *
 * WHY THIS EXISTS
 * ---------------
 * Next's built-in incremental cache is per-process. Once the app runs as more
 * than one ECS task, the same URL can answer from two different revalidation
 * states depending on which task the ALB picked, and a `revalidateTag()` /
 * `revalidatePath()` triggered by a mutation only invalidates the task that
 * happened to serve the mutation. This handler puts the entries in Valkey
 * (ElastiCache Serverless, RESP over TLS) so every task reads and writes the
 * same cache.
 *
 * IT MUST NEVER BE THE REASON A BUILD OR A REQUEST FAILS
 * -----------------------------------------------------
 * `next.config.js` names this file statically, so it is loaded during
 * `pnpm build`, in CI, in every unit test run and in local `next dev` — all
 * places where VALKEY_URL does not exist. With no VALKEY_URL (or during
 * `next build`, see NEXT_PHASE below) the handler degrades to a bounded,
 * TTL'd in-process Map that reproduces the single-process behaviour we have
 * today. A Valkey connection or command error degrades the SAME way for that
 * one call — logged (throttled), never rethrown.
 *
 * CONTRACT (Next 14.2): a class with `get(key, ctx)`, `set(key, data, ctx)`,
 * `revalidateTag(tags)` and `resetRequestCache()`. `revalidateTag` receives
 * `string | string[]` in 14.2 — both are handled.
 *
 * L1 — a seconds-long read cache in front of Valkey
 * -------------------------------------------------
 * Nothing else sits between Next and this handler, so without it every cached
 * read is a Valkey round trip (plus a second one for tag markers). The L1 is
 * bounded, filled only from successful Valkey reads, and its TTL is the
 * cross-task staleness bound it costs. Full rationale — including what it does
 * to a sibling task's `revalidateTag` — at its section header below.
 *
 * KEY NAMESPACE — why not NEXT_BUILD_ID
 * -------------------------------------
 * `process.env.NEXT_BUILD_ID` is not reliably set inside a cache handler, so
 * it is not used. The namespace is resolved, in order:
 *   1. `CACHE_KEY_PREFIX` — the honest source in production: the ECS task
 *      definition sets it to the image tag it is running (`staging-<sha>`),
 *      which is exactly "one value per deploy, identical across the tasks of
 *      that deploy".
 *   2. `<serverDistDir>/../BUILD_ID` — the build id Next writes at build time
 *      and ships inside the image. Same value on every task of one image,
 *      different on the next build. Used when (1) is absent.
 *   3. the literal `nobuildid` — dev/tests, where nothing is shared anyway.
 * Everything this handler writes is prefixed with that namespace, so a new
 * deploy can never read the previous build's payloads.
 *
 * TAG INVALIDATION — read-time check, not a reverse index
 * ------------------------------------------------------
 * Tags are stored WITH the entry, and `revalidateTag` only writes a
 * `tag -> revalidatedAt` marker; `get` discards an entry whose lastModified is
 * older than any of its tags' markers. This is the same shape as Next's own
 * on-disk `tags-manifest.json`.
 * Trade-off, stated deliberately: the alternative (a Valkey SET per tag
 * holding its keys, deleted on revalidate) frees the memory immediately and
 * costs one extra write per `set` plus its own GC for the tag sets, and it
 * cannot see the "soft tags" that only arrive on the `get` side. The marker
 * approach instead pays one extra read per tagged `get` and leaves the dead
 * payload in Valkey until its TTL runs out. We buy correctness (soft tags and
 * request-scoped `revalidatedTags` are honoured identically) and pay bounded
 * memory, which the TTL below caps.
 *
 * TTL — every entry expires
 * -------------------------
 * A page that stops being requested must not pin Valkey memory forever, and
 * Valkey has no filesystem to fall back on. `revalidate: N` becomes
 * `N + CACHE_STALE_GRACE_SECONDS` (the grace is what keeps stale-while-
 * revalidate working); `revalidate: false` / absent becomes
 * `CACHE_TTL_SECONDS`, which is also the hard cap.
 *
 * SERIALISATION
 * -------------
 * `CachedRouteValue.body` and `CachedImageValue.buffer` are Buffers, and plain
 * JSON turns those into `{type:'Buffer',data:[…]}` objects that never become
 * Buffers again. Buffers (and any other Uint8Array) are encoded as a marked
 * base64 object and revived on read.
 */

const fs = require('fs')
const path = require('path')
// KEEP THIS A STATIC, TOP-LEVEL require — it is load-bearing beyond this file.
// next.config.js names this module as `cacheHandler`, and Next 14.2 pushes the
// configured cacheHandler into the traced server entries
// (next/dist/build/collect-build-traces.js). This line is therefore the ONLY
// reason `node_modules/ioredis` (plus its six transitive deps) lands in
// .next/standalone, which is all the Dockerfile's runtime stage copies.
// src/lib/rate-limit-store-valkey.ts cannot do it: it loads ioredis through a
// `webpackIgnore` dynamic import so the module stays out of the Edge
// middleware bundle, and an ignored specifier is invisible to tracing.
// Making this lazy/conditional would silently strip ioredis from the image and
// turn the first production rate-limit check into MODULE_NOT_FOUND. The
// Dockerfile asserts both facts (build stage + a real require() in the runtime
// stage) so a regression is a red build, never a 500.
const Redis = require('ioredis')

const NEXT_CACHE_TAGS_HEADER = 'x-next-cache-tags'
const BUFFER_MARKER = '__kzCacheBuffer'
const KEY_ROOT = 'kzisr'

const DEFAULT_TTL_SECONDS = 7 * 24 * 60 * 60
const DEFAULT_STALE_GRACE_SECONDS = 24 * 60 * 60
const DEFAULT_MEMORY_MAX_ENTRIES = 64
const MEMORY_MAX_TAG_MARKS = 1024
const DEFAULT_L1_TTL_MS = 3000
const DEFAULT_L1_MAX_ENTRIES = 256
const DEFAULT_COMMAND_TIMEOUT_MS = 500
const DEFAULT_CONNECT_TIMEOUT_MS = 2000
const FAILURE_LOG_INTERVAL_MS = 60_000

// ---------------------------------------------------------------------------
// env (read lazily on every call — the handler is constructed once per process
// but tests and the build read different values)
// ---------------------------------------------------------------------------

/** @param {string} name @param {number} fallback @returns {number} */
function intFromEnv(name, fallback) {
  const raw = process.env[name]
  if (raw === undefined || raw === '') return fallback
  const parsed = Number.parseInt(raw, 10)
  return Number.isFinite(parsed) && parsed >= 0 ? parsed : fallback
}

const maxTtlSeconds = () => Math.max(1, intFromEnv('CACHE_TTL_SECONDS', DEFAULT_TTL_SECONDS))
const staleGraceSeconds = () => intFromEnv('CACHE_STALE_GRACE_SECONDS', DEFAULT_STALE_GRACE_SECONDS)
const memoryMaxEntries = () => Math.max(1, intFromEnv('CACHE_MEMORY_MAX_ENTRIES', DEFAULT_MEMORY_MAX_ENTRIES))
/** 0 disables the L1 entirely (`intFromEnv` already refuses negatives). */
const l1TtlMs = () => intFromEnv('CACHE_L1_TTL_MS', DEFAULT_L1_TTL_MS)
const l1MaxEntries = () => Math.max(1, intFromEnv('CACHE_L1_MAX_ENTRIES', DEFAULT_L1_MAX_ENTRIES))

/**
 * TTL for one entry, in seconds. Never 0 and never unbounded.
 * @param {number | false | undefined} revalidate
 */
function ttlSecondsFor(revalidate) {
  const cap = maxTtlSeconds()
  if (typeof revalidate === 'number' && Number.isFinite(revalidate) && revalidate > 0) {
    return Math.max(1, Math.min(cap, Math.ceil(revalidate) + staleGraceSeconds()))
  }
  return cap
}

// ---------------------------------------------------------------------------
// serialisation
// ---------------------------------------------------------------------------

/**
 * `this[key]` is the RAW value: JSON.stringify calls `toJSON()` before handing
 * the value to a replacer, so a Buffer would already have collapsed into
 * `{type:'Buffer',data:[…]}` by the time `value` is seen.
 */
function bufferReplacer(key, value) {
  const raw = this[key]
  if (Buffer.isBuffer(raw)) return { [BUFFER_MARKER]: raw.toString('base64') }
  if (raw instanceof Uint8Array) return { [BUFFER_MARKER]: Buffer.from(raw).toString('base64') }
  return value
}

function bufferReviver(_key, value) {
  if (value && typeof value === 'object' && typeof value[BUFFER_MARKER] === 'string') {
    return Buffer.from(value[BUFFER_MARKER], 'base64')
  }
  return value
}

const serialize = (entry) => JSON.stringify(entry, bufferReplacer)
const deserialize = (raw) => JSON.parse(raw, bufferReviver)

// ---------------------------------------------------------------------------
// in-process fallback store (also the degraded mode when Valkey errors)
// ---------------------------------------------------------------------------

/** @type {Map<string, { entry: object, expiresAt: number }>} */
const memoryEntries = new Map()
/** @type {Map<string, number>} */
const memoryTagMarks = new Map()

/** Map preserves insertion order — delete+set on touch makes it an LRU. */
function trim(map, max) {
  while (map.size > max) {
    const oldest = map.keys().next().value
    if (oldest === undefined) return
    map.delete(oldest)
  }
}

function memoryGet(key) {
  const hit = memoryEntries.get(key)
  if (!hit) return null
  if (hit.expiresAt <= Date.now()) {
    memoryEntries.delete(key)
    return null
  }
  memoryEntries.delete(key)
  memoryEntries.set(key, hit)
  return hit.entry
}

function memorySet(key, entry, ttlSeconds) {
  memoryEntries.delete(key)
  memoryEntries.set(key, { entry, expiresAt: Date.now() + ttlSeconds * 1000 })
  trim(memoryEntries, memoryMaxEntries())
}

function memoryTagMark(key, at) {
  memoryTagMarks.delete(key)
  memoryTagMarks.set(key, at)
  trim(memoryTagMarks, MEMORY_MAX_TAG_MARKS)
}

// ---------------------------------------------------------------------------
// L1 — a very short-lived read cache in FRONT of Valkey
// ---------------------------------------------------------------------------
// WHAT IT BUYS
// ------------
// Nothing sits between Next's IncrementalCache and this handler. `cacheHandler`
// being set means FileSystemCache — which is where Next 14.2's own in-process
// LRU lives — is never constructed at all (`cacheMaxMemorySize: 0` in
// next.config.js is therefore inert, and says so). So every `unstable_cache`
// read is a network round trip: one Valkey `GET`, plus an `MGET` for the tag
// markers when the entry carries tags. That is the shape of `getSystemSettings`
// (60s revalidate, read on the maintenance path) and of every other
// `unstable_cache` wrapper in src/lib/cache.ts. Two round trips per cached read
// on a hot path is worth collapsing.
//
// THE STALENESS BOUND IS THE TTL, AND THAT IS WHY IT IS SECONDS
// -------------------------------------------------------------
// An L1 is by definition private to one task, i.e. exactly the thing the shared
// handler exists to remove. Its TTL is therefore not a tuning knob but the
// staleness bound this deployment accepts: within `CACHE_L1_TTL_MS` two tasks
// may answer the same key differently. Default 3000 ms — single-digit seconds,
// short enough that "the same page returns the same ISR state on both tasks"
// remains true for any check that is not a burst of requests inside one window.
// Set `CACHE_L1_TTL_MS=0` to turn it off and get the strictly-shared behaviour
// back.
//
// WHAT revalidateTag DOES TO THE OTHER TASK — the honest answer
// -------------------------------------------------------------
// An L1 HIT deliberately skips the shared tag `MGET`; skipping it is most of the
// saving. So a `revalidateTag` executed on task A is NOT observed by task B for
// any key B already holds in L1: B keeps serving the pre-invalidation entry for
// up to `CACHE_L1_TTL_MS`, then re-reads Valkey, sees the marker and drops it.
// Tag invalidation stays correct, it is delayed by at most the L1 TTL. Two
// things keep that from being worse than it sounds:
//   * On the task that CALLS `revalidateTag`, the whole L1 is cleared, so the
//     request that triggered the mutation never reads its own stale copy.
//   * An L1 hit still runs the LOCAL checks — the request-scoped
//     `revalidatedTags` Next hands the constructor, and this task's own
//     `memoryTagMarks`. Only the shared marker read is skipped.
//
// ONLY EVER FILLED FROM A VALKEY READ THAT PASSED THE TAG CHECK
// -------------------------------------------------------------
// Never from `set`. Caching the object we are about to write would let a task
// serve a value that never survived the JSON round trip (Buffers, Dates, Maps),
// i.e. a value no OTHER task could ever produce — a cross-task divergence that
// would not even be visible in Valkey. `set` DELETES the key from L1 instead,
// so the writing task re-reads the canonical bytes.
//
// And never before the tag check: an entry stored on the way past a check it
// just FAILED would be served again by the next read inside the TTL, turning a
// null into a value. The L1 is allowed to be late; it is not allowed to
// resurrect. Filling after the check makes staleness monotonic.
//
// NOT REQUEST-SCOPED: `resetRequestCache()` does not clear it. Clearing per
// request would make it useless, since a single request rarely reads the same
// cache key twice.
/** @type {Map<string, { entry: object, expiresAt: number }>} */
const l1Entries = new Map()

function l1Get(key) {
  const ttl = l1TtlMs()
  if (ttl <= 0) return null
  const hit = l1Entries.get(key)
  if (!hit) return null
  if (hit.expiresAt <= Date.now()) {
    l1Entries.delete(key)
    return null
  }
  l1Entries.delete(key)
  l1Entries.set(key, hit)
  return hit.entry
}

function l1Set(key, entry) {
  const ttl = l1TtlMs()
  if (ttl <= 0) return
  l1Entries.delete(key)
  l1Entries.set(key, { entry, expiresAt: Date.now() + ttl })
  trim(l1Entries, l1MaxEntries())
}

// ---------------------------------------------------------------------------
// Valkey client (module-level singleton, shared by every handler instance)
// ---------------------------------------------------------------------------

let cachedClient = null
let cachedUrl = null
let clientOverride = null
let lastFailureLoggedAt = 0

function noteFailure(err) {
  const now = Date.now()
  if (now - lastFailureLoggedAt < FAILURE_LOG_INTERVAL_MS) return
  lastFailureLoggedAt = now
  console.warn(
    `[cache-handler] Valkey unavailable, serving from the in-process fallback: ${
      err && err.message ? err.message : err
    }`
  )
}

/**
 * @returns {import('ioredis').Redis | null} null means "use the in-process
 * fallback" — no VALKEY_URL, a build, or a client that could not be created.
 */
function getClient() {
  if (clientOverride) return clientOverride

  const url = process.env.VALKEY_URL
  if (!url) return null

  // `next build` renders pages through this handler too. Opening a socket there
  // would keep the build process alive after the last page and pollute a shared
  // cache with build-time renders — the build uses the in-process store.
  if (process.env.NEXT_PHASE === 'phase-production-build') return null

  if (cachedClient && cachedUrl === url) return cachedClient
  if (cachedClient) {
    try {
      cachedClient.disconnect()
    } catch {
      /* nothing useful to do */
    }
    cachedClient = null
    cachedUrl = null
  }

  try {
    cachedClient = new Redis(url, {
      // Fail fast instead of queueing: a Valkey outage must cost one rejected
      // promise (swallowed below), never a hanging render.
      enableOfflineQueue: false,
      maxRetriesPerRequest: 1,
      connectTimeout: intFromEnv('VALKEY_CONNECT_TIMEOUT_MS', DEFAULT_CONNECT_TIMEOUT_MS),
      commandTimeout: intFromEnv('VALKEY_COMMAND_TIMEOUT_MS', DEFAULT_COMMAND_TIMEOUT_MS),
      retryStrategy: (attempt) => Math.min(attempt * 500, 5000),
    })
    // Without a listener ioredis' 'error' event is an unhandled emitter error
    // and takes the whole task down.
    cachedClient.on('error', noteFailure)
    cachedUrl = url
  } catch (err) {
    noteFailure(err)
    cachedClient = null
    cachedUrl = null
  }
  return cachedClient
}

// ---------------------------------------------------------------------------
// keys + tags
// ---------------------------------------------------------------------------

let resolvedNamespace = null

function resolveNamespace(ctx) {
  const explicit = process.env.CACHE_KEY_PREFIX
  if (explicit) return explicit
  if (resolvedNamespace) return resolvedNamespace

  const serverDistDir = ctx && ctx.serverDistDir
  if (serverDistDir) {
    try {
      const buildId = fs.readFileSync(path.join(serverDistDir, '..', 'BUILD_ID'), 'utf8').trim()
      if (buildId) {
        resolvedNamespace = buildId
        return resolvedNamespace
      }
    } catch {
      /* no BUILD_ID on disk (dev, tests) — fall through */
    }
  }
  resolvedNamespace = 'nobuildid'
  return resolvedNamespace
}

const entryKey = (namespace, key) => `${KEY_ROOT}:${namespace}:e:${key}`
const tagKey = (namespace, tag) => `${KEY_ROOT}:${namespace}:t:${tag}`

function collectTags(data, ctx) {
  const out = new Set()
  const add = (tag) => {
    if (typeof tag === 'string' && tag.length > 0) out.add(tag)
  }

  if (ctx && Array.isArray(ctx.tags)) ctx.tags.forEach(add)
  // CachedFetchValue carries its own tags.
  if (data && Array.isArray(data.tags)) data.tags.forEach(add)
  // A PAGE entry carries its tags in a response header, exactly as Next's own
  // FileSystemCache reads them back.
  const header = data && data.headers ? data.headers[NEXT_CACHE_TAGS_HEADER] : undefined
  if (typeof header === 'string') header.split(',').forEach(add)
  else if (Array.isArray(header)) header.forEach((h) => String(h).split(',').forEach(add))

  return Array.from(out)
}

// ---------------------------------------------------------------------------

class AcmeCacheHandler {
  /** @param {import('next/dist/server/lib/incremental-cache').CacheHandlerContext} [ctx] */
  constructor(ctx = {}) {
    this.namespace = resolveNamespace(ctx)
    // Tags revalidated within THIS request, handed over by Next.
    this.revalidatedTags = Array.isArray(ctx.revalidatedTags) ? ctx.revalidatedTags : []
  }

  /**
   * Part of the contract; this handler holds no per-request state.
   * Deliberately does NOT clear the L1 — see its section header.
   */
  resetRequestCache() {}

  async get(key, ctx = {}) {
    const storeKey = entryKey(this.namespace, key)
    let entry = null
    // An L1 hit skips the shared tag markers as well as the payload read; the
    // local markers below still apply. Only ever true on the Valkey path.
    let fromL1 = false

    // Set only for an entry that came fresh out of Valkey and is therefore a
    // candidate for the L1 — it is stored below, AFTER the tag check.
    let fillL1 = false

    const client = getClient()
    if (client) {
      entry = l1Get(storeKey)
      if (entry) {
        fromL1 = true
      } else {
        try {
          const raw = await client.get(storeKey)
          if (raw) {
            entry = deserialize(raw)
            // Positive entries only. Caching a miss would hide a `set` another
            // task just made for the length of the TTL.
            fillL1 = true
          }
        } catch (err) {
          noteFailure(err)
          entry = memoryGet(storeKey)
        }
      }
    } else {
      entry = memoryGet(storeKey)
    }

    if (!entry) return null

    const tags = new Set(Array.isArray(entry.tags) ? entry.tags : [])
    if (ctx && Array.isArray(ctx.tags)) ctx.tags.forEach((t) => tags.add(t))
    if (ctx && Array.isArray(ctx.softTags)) ctx.softTags.forEach((t) => tags.add(t))

    if (
      tags.size > 0 &&
      (await this.#isRevalidated(Array.from(tags), entry.lastModified, fromL1))
    ) {
      return null
    }

    // AFTER the tag check, never before. Storing an entry that just failed it
    // would let the next read inside the TTL serve it again — a null -> value
    // resurrection, which is strictly worse than the delay the L1 is allowed to
    // have. Filling here keeps the L1 monotonic: an entry can go stale, it can
    // never come back.
    if (fillL1) l1Set(storeKey, entry)

    return { lastModified: entry.lastModified, value: entry.value ?? null }
  }

  async set(key, data, ctx = {}) {
    const storeKey = entryKey(this.namespace, key)
    const entry = {
      lastModified: Date.now(),
      value: data ?? null,
      tags: collectTags(data, ctx),
    }
    const ttl = ttlSecondsFor(ctx ? ctx.revalidate : undefined)

    // The in-process copy is written unconditionally: it is what keeps the task
    // serving cached pages through a Valkey outage. It is only ever READ when
    // Valkey is unavailable, so a healthy cluster never answers from it — that
    // is what makes two tasks agree.
    memorySet(storeKey, entry, ttl)
    // Drop, never fill: the L1 must only ever hold bytes that came back OUT of
    // Valkey, so this task cannot serve a value the round trip would change.
    l1Entries.delete(storeKey)

    const client = getClient()
    if (!client) return

    try {
      await client.set(storeKey, serialize(entry), 'EX', ttl)
    } catch (err) {
      noteFailure(err)
    }
  }

  /** @param {string | string[]} tags Next 14.2 sends either shape. */
  async revalidateTag(tags) {
    const list = (Array.isArray(tags) ? tags : [tags]).filter(
      (tag) => typeof tag === 'string' && tag.length > 0
    )
    if (list.length === 0) return

    const now = Date.now()
    const ttl = maxTtlSeconds()
    for (const tag of list) memoryTagMark(tagKey(this.namespace, tag), now)
    // The L1 does not know which of its entries carry which tags (tags travel
    // with the entry, there is no reverse index — see the TAG INVALIDATION note
    // at the top of the file). Clearing it wholesale is cheap and is what keeps
    // the task that served the mutation from reading back its own stale copy.
    l1Entries.clear()

    const client = getClient()
    if (!client) return

    try {
      await Promise.all(
        list.map((tag) => client.set(tagKey(this.namespace, tag), String(now), 'EX', ttl))
      )
    } catch (err) {
      noteFailure(err)
    }
  }

  /**
   * @param {string[]} tags
   * @param {number} lastModified
   * @param {boolean} [fromL1] the entry came from the L1, so the shared marker
   *   `MGET` is skipped — that skip IS the saving, and it is what delays a
   *   sibling task's `revalidateTag` by up to the L1 TTL. The local checks below
   *   (request-scoped `revalidatedTags`, this task's own markers) always run.
   */
  async #isRevalidated(tags, lastModified, fromL1 = false) {
    const stamp = typeof lastModified === 'number' ? lastModified : Date.now()
    if (tags.some((tag) => this.revalidatedTags.includes(tag))) return true

    const keys = tags.map((tag) => tagKey(this.namespace, tag))
    const client = getClient()

    if (client && !fromL1) {
      try {
        const marks = await client.mget(keys)
        return keys.some((_key, i) => {
          const at = Number.parseInt(marks[i], 10)
          return Number.isFinite(at) && at >= stamp
        })
      } catch (err) {
        noteFailure(err)
        // fall through to the in-process markers
      }
    }

    return keys.some((k) => {
      const at = memoryTagMarks.get(k)
      return typeof at === 'number' && at >= stamp
    })
  }
}

module.exports = AcmeCacheHandler

// --- test seams (not used by Next) -----------------------------------------
// Exported so the unit suite can drive the Valkey branch without a server.
module.exports.__setClientForTests = (client) => {
  clientOverride = client
}
module.exports.__resetForTests = () => {
  clientOverride = null
  cachedClient = null
  cachedUrl = null
  resolvedNamespace = null
  lastFailureLoggedAt = 0
  memoryEntries.clear()
  memoryTagMarks.clear()
  l1Entries.clear()
}
