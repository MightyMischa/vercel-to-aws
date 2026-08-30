/**
 * Object storage for user uploads.
 *
 * Uploaded bytes must not land on the task's local filesystem. On Fargate the
 * container filesystem does not survive the request, and with two tasks behind
 * one load balancer the second task cannot serve what the first one wrote.
 *
 * Stored URLs stay RELATIVE — `/uploads/<key>`. CloudFront routes `/uploads/*`
 * to the S3 bucket and everything else to the app. That is what keeps this
 * change free of a new `NEXT_PUBLIC_*` (it would bake at build time and force a
 * rebuild per domain), free of a CSP change (`img-src 'self'` already covers
 * same-origin), and compatible with every relative URL already in the database.
 *
 * While `UPLOADS_BUCKET` is unset each caller keeps its pre-migration
 * behaviour, so this branch stays deployable on Vercel until the cutover.
 * Callers declare which one via `fallback`.
 */
import { mkdir, writeFile } from 'fs/promises'
import path from 'path'
import type { S3Client } from '@aws-sdk/client-s3'

/**
 * Public path prefix, and the S3 key prefix — CloudFront maps one onto the
 * other 1:1, so `/uploads/teams/x.png` is object `uploads/teams/x.png`.
 */
const PUBLIC_PREFIX = 'uploads'

/**
 * Every key carries a timestamp AND a uuid, so an object is immutable once
 * written and may be cached for as long as the CDN will hold it.
 *
 * The uuid is the load-bearing half: millisecond time alone collides, and a
 * collision under this Cache-Control means a year of CDN copies of the wrong
 * bytes behind a database row that points at them. Any new caller MUST include
 * one — this header is the only place that rule is written down, because a
 * key is built by the caller and nothing here can check it.
 */
const IMMUTABLE_CACHE_CONTROL = 'public, max-age=31536000, immutable'

/** What to do while `UPLOADS_BUCKET` is unset. One value per pre-migration caller. */
export type UploadFallback = 'local-fs' | 'vercel-blob'

export interface PutObjectArgs {
  /**
   * Server-derived key RELATIVE to the `uploads/` prefix — `teams/<file>` or
   * `drills/<clubId>/<drillId>/<file>`. Never built from `File.name`.
   */
  key: string
  body: Buffer
  /** The SNIFFED MIME type from `validateUploadContent`, never `File.type`. */
  contentType: string
  fallback: UploadFallback
}

/**
 * One path segment. Deliberately narrow: cuids, timestamps, uuids and the
 * canonical extensions all fit, and nothing that fits can carry a path
 * separator, a drive letter, or a `..`.
 */
const SAFE_SEGMENT = /^[A-Za-z0-9][A-Za-z0-9._-]*$/

/**
 * Split a key into segments, refusing anything that could resolve outside the
 * `uploads/` prefix. Every caller's key is already server-derived, so a
 * violation is a programming error, not user input — it throws rather than
 * returning a value the caller might ignore.
 */
function safeKeySegments(key: string): string[] {
  const segments = key.split('/')
  const rejected =
    key.length === 0 ||
    key.includes('\\') ||
    key.includes('\0') ||
    segments.some((segment) => segment === '..' || !SAFE_SEGMENT.test(segment))

  if (rejected) {
    throw new Error(`Unsafe object storage key: ${JSON.stringify(key)}`)
  }
  return segments
}

/**
 * Lazily-created shared S3 client. Constructing it at module load would build a
 * client in every environment that merely imports an upload route, including
 * the Vercel deployments that never reach the S3 branch — and the SDK is only
 * ever pulled into the module graph on the branch that uses it.
 *
 * No explicit credentials: on ECS the task role supplies them through the
 * default provider chain, which also rotates them.
 */
let s3Client: S3Client | null = null

async function putToS3(
  bucket: string,
  key: string,
  body: Buffer,
  contentType: string
): Promise<void> {
  // ONE import site on purpose: the client and the command must come from the
  // same module instance.
  const { S3Client: S3ClientCtor, PutObjectCommand } = await import('@aws-sdk/client-s3')

  if (!s3Client) {
    s3Client = new S3ClientCtor(
      process.env.AWS_REGION ? { region: process.env.AWS_REGION } : {}
    )
  }

  await s3Client.send(
    new PutObjectCommand({
      Bucket: bucket,
      Key: `${PUBLIC_PREFIX}/${key}`,
      Body: body,
      ContentType: contentType,
      CacheControl: IMMUTABLE_CACHE_CONTROL,
    })
  )
}

async function putToLocalFs(segments: string[], body: Buffer): Promise<void> {
  const filename = segments[segments.length - 1]
  if (!filename) {
    throw new Error('putToLocalFs: key has no filename segment')
  }
  const dir = path.join(
    process.cwd(),
    'public',
    PUBLIC_PREFIX,
    ...segments.slice(0, -1)
  )
  await mkdir(dir, { recursive: true })
  await writeFile(path.join(dir, filename), body)
}

async function putToVercelBlob(
  key: string,
  body: Buffer,
  contentType: string
): Promise<string> {
  const { put } = await import('@vercel/blob')
  // `access: 'public'` is the only value @vercel/blob v2 accepts; the
  // unguessable key is the access control. Content type comes from the sniffed
  // bytes, not the client.
  const blob = await put(key, body, {
    access: 'public',
    contentType,
    addRandomSuffix: false,
  })
  return blob.url
}

/**
 * Persist an upload and return the URL to store on the record.
 *
 * S3 and the local-filesystem fallback both return the relative `/uploads/…`
 * path. The Vercel Blob fallback returns the absolute blob URL it has always
 * returned, because rows written before the cutover hold absolute URLs and must
 * keep rendering.
 */
export async function putObject({
  key,
  body,
  contentType,
  fallback,
}: PutObjectArgs): Promise<string> {
  const segments = safeKeySegments(key)
  const safeKey = segments.join('/')
  const bucket = process.env.UPLOADS_BUCKET?.trim()

  if (bucket) {
    await putToS3(bucket, safeKey, body, contentType)
    return `/${PUBLIC_PREFIX}/${safeKey}`
  }

  if (fallback === 'vercel-blob') {
    return putToVercelBlob(safeKey, body, contentType)
  }

  await putToLocalFs(segments, body)
  return `/${PUBLIC_PREFIX}/${safeKey}`
}
