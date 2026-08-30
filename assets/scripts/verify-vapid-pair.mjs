// Does the LOCAL VAPID private key belong to the PRODUCTION public key?
// A VAPID keypair is P-256: the public point is derived from the private
// scalar, so this is a complete proof and needs nothing from the database.
// Neither key is ever printed.
import { createECDH } from 'node:crypto'
import { readFileSync } from 'node:fs'

const read = (file, name) => {
  for (const line of readFileSync(file, 'utf8').split(/\r?\n/)) {
    const i = line.indexOf('=')
    if (i < 0 || line.trimStart().startsWith('#')) continue
    if (line.slice(0, i).trim() !== name) continue
    let v = line.slice(i + 1).trim()
    if (v.length >= 2 && ((v[0] === '"' && v.at(-1) === '"') || (v[0] === "'" && v.at(-1) === "'"))) v = v.slice(1, -1)
    return v || null
  }
  return null
}

const priv = read(process.argv[2], 'VAPID_PRIVATE_KEY')
const expectedPub = process.argv[3]
if (!priv) { console.error('no VAPID_PRIVATE_KEY in ' + process.argv[2]); process.exit(2) }
if (!expectedPub) { console.error('pass the production public key as argv[3]'); process.exit(2) }

const ecdh = createECDH('prime256v1')
ecdh.setPrivateKey(Buffer.from(priv, 'base64url'))
const derived = ecdh.getPublicKey().toString('base64url')

const match = derived === expectedPub
console.log('derived public key length:', derived.length)
console.log('production public key len:', expectedPub.length)
console.log(match ? 'MATCH - the local private key IS the production key'
                  : 'NO MATCH - the local private key belongs to a different pair')
process.exit(match ? 0 : 1)
