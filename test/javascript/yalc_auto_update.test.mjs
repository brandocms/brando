import { test } from 'node:test'
import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import { chmod, mkdir, mkdtemp, readFile, utimes, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import path from 'node:path'

import yalcAutoUpdate, { follows, installedFromYalc, storeState } from '../../assets/vite/yalcAutoUpdate.mjs'

// The plugin follows Yalc publishes only for a project whose package.json
// takes BrandoJS from .yalc. A yalc.lock left behind after switching to npm
// must not swap the npm copy for the store's.
async function project(packageJson) {
  const root = await mkdtemp(path.join(tmpdir(), 'yalc-auto-update-'))
  if (packageJson) await writeFile(path.join(root, 'package.json'), JSON.stringify(packageJson))
  return root
}

test('a file: or link: spec into .yalc follows the store', async () => {
  for (const spec of ['file:.yalc/@brandocms/brandojs', 'link:.yalc/@brandocms/brandojs']) {
    const root = await project({ dependencies: { '@brandocms/brandojs': spec } })
    assert.equal(installedFromYalc(root), true, spec)
  }
})

test('an npm version, a checkout link or no dependency does not', async () => {
  for (const spec of ['0.55.0-beta.0', 'link:../../brando/assets', undefined]) {
    const root = await project({ dependencies: spec ? { '@brandocms/brandojs': spec } : {} })
    assert.equal(installedFromYalc(root), false, String(spec))
  }
})

test('a devDependency counts, and a missing package.json does not', async () => {
  const dev = await project({ devDependencies: { '@brandocms/brandojs': 'file:.yalc/@brandocms/brandojs' } })
  assert.equal(installedFromYalc(dev), true)
  assert.equal(installedFromYalc(await project(null)), false)
})

// The store the dev server watches (~/.yalc) need not be the one the project
// last pulled from (`mix brando.assets.setup` uses one under _build). Only a
// publish made after the project's copy was pulled is an update; an older one,
// from another checkout, would downgrade the installed copy.
const day = 24 * 60 * 60 * 1000
const pkg = '@brandocms/brandojs'

async function stamp(file, contents, at) {
  await mkdir(path.dirname(file), { recursive: true })
  await writeFile(file, contents)
  await utimes(file, new Date(at), new Date(at))
}

// `publishes` in the store; `installed`, the project's .yalc copy; `lock`, the
// signature and time yalc.lock records (written by any package's update).
async function backend({ publishes, installed, lock }) {
  const dir = await mkdtemp(path.join(tmpdir(), 'yalc-store-'))
  const storeDir = path.join(dir, 'store/packages', pkg)
  const root = path.join(dir, 'backend')
  await mkdir(root, { recursive: true })

  for (const { version, signature, at } of publishes) {
    await stamp(path.join(storeDir, version, 'yalc.sig'), `${signature}\n`, at)
  }

  if (installed) await stamp(path.join(root, '.yalc', pkg, 'yalc.sig'), installed.signature, installed.at)

  if (lock) {
    const contents = JSON.stringify({ version: 'v1', packages: { [pkg]: { signature: lock.signature, pure: true } } })
    await stamp(path.join(root, 'yalc.lock'), contents, lock.at)
  }

  return { storeDir, root }
}

const now = Date.now()

test('a publish made after the copy was pulled is newer', async () => {
  const { storeDir, root } = await backend({
    publishes: [{ version: '0.55.0-dev', signature: 'b', at: now }],
    installed: { signature: 'a', at: now - day },
  })

  const state = storeState(storeDir, root)
  assert.equal(state.status, 'newer')
  assert.equal(state.publish.signature, 'b')
})

test('a publish made before the copy was pulled, from another store, is older and not pulled', async () => {
  const { storeDir, root } = await backend({
    publishes: [{ version: '0.55.0-dev', signature: 'old', at: now - 10 * day }],
    installed: { signature: 'setup', at: now },
  })

  const state = storeState(storeDir, root)
  assert.equal(state.status, 'older')
  assert.equal(state.publish.version, '0.55.0-dev')
  assert.equal(state.pulled, now)
})

test('the copy installed is current, and an old version left in the store is no news', async () => {
  const { storeDir, root } = await backend({
    publishes: [
      { version: '0.54.3', signature: 'months-old', at: now - 90 * day },
      { version: '0.55.0-dev', signature: 'pulled', at: now - 2 * day },
    ],
    installed: { signature: 'pulled', at: now - day },
  })

  assert.deepEqual(storeState(storeDir, root), { status: 'current' })
})

test('every version is read: a bumped version published later is newer', async () => {
  const { storeDir, root } = await backend({
    publishes: [
      { version: '0.55.0-dev', signature: 'pulled', at: now - 2 * day },
      { version: '0.55.0-beta.0', signature: 'bumped', at: now },
    ],
    installed: { signature: 'pulled', at: now - day },
  })

  const state = storeState(storeDir, root)
  assert.equal(state.status, 'newer')
  assert.equal(state.publish.version, '0.55.0-beta.0')
})

test('another package updating yalc.lock after a publish does not hide it', async () => {
  // Pulled A; B published while the server was down; then `yalc update other`.
  const { storeDir, root } = await backend({
    publishes: [{ version: '0.55.0-dev', signature: 'B', at: now - day }],
    installed: { signature: 'A', at: now - 2 * day },
    lock: { signature: 'A', at: now },
  })

  assert.equal(storeState(storeDir, root).status, 'newer')
})

test('a publish landing while a pull copies is newer than the copy that pull made', async () => {
  // The pull copied yalc.sig, then the next publish wrote the store's.
  const { storeDir, root } = await backend({
    publishes: [{ version: '0.55.0-dev', signature: 'second', at: now }],
    installed: { signature: 'first', at: now - 500 },
    lock: { signature: 'first', at: now + 500 },
  })

  assert.equal(storeState(storeDir, root).status, 'newer')
})

test("without a copied yalc.sig, the lock's signature counts; an empty store is current", async () => {
  const { storeDir, root } = await backend({
    publishes: [{ version: '0.55.0-dev', signature: 'a', at: now }],
    lock: { signature: 'a', at: now },
  })

  assert.deepEqual(storeState(storeDir, root), { status: 'current' })

  const empty = await mkdtemp(path.join(tmpdir(), 'yalc-store-'))
  assert.deepEqual(storeState(path.join(empty, 'none'), empty), { status: 'current' })
})

// The store is shared by every checkout on the machine, so the plugin follows
// it only when told to: Brando.Vite sets BRANDO_YALC_FOLLOW=1 for Brando as a
// path dependency, 0 otherwise, and a `pnpm dev` started by hand sets nothing.
test('follows only with BRANDO_YALC_FOLLOW set to 1 or true', () => {
  assert.equal(follows({}), false)
  for (const value of ['0', 'false', '', 'yes']) assert.equal(follows({ BRANDO_YALC_FOLLOW: value }), false, value)
  for (const value of ['1', 'true', ' TRUE ']) assert.equal(follows({ BRANDO_YALC_FOLLOW: value }), true, value)
})

// The plugin's start against a project taking BrandoJS from .yalc, with a
// stand-in `yalc` on PATH that records how it was called.
async function serve(state, follow) {
  const { storeDir, root } = await backend(state)
  await writeFile(path.join(root, 'package.json'), JSON.stringify({ dependencies: { [pkg]: `file:.yalc/${pkg}` } }))
  if (!state.lock) await writeFile(path.join(root, 'yalc.lock'), '{}')

  const bin = path.join(path.dirname(root), 'bin')
  await mkdir(bin)
  await writeFile(path.join(bin, 'yalc'), '#!/bin/sh\necho "$@" >> yalc-calls\n')
  await chmod(path.join(bin, 'yalc'), 0o755)

  const env = { PATH: process.env.PATH, YALC_STORE_FOLDER: process.env.YALC_STORE_FOLDER, follow: process.env.BRANDO_YALC_FOLLOW }
  process.env.PATH = `${bin}${path.delimiter}${env.PATH}`
  process.env.YALC_STORE_FOLDER = path.dirname(path.dirname(path.dirname(storeDir)))
  if (follow === undefined) delete process.env.BRANDO_YALC_FOLLOW
  else process.env.BRANDO_YALC_FOLLOW = follow

  const logs = []
  const log = (level) => (message) => logs.push([level, message])
  const httpServer = new EventEmitter()
  const server = {
    config: { root, logger: { info: log('info'), warn: log('warn') } },
    printUrls: () => {},
    restart: async () => {},
    httpServer,
  }

  try {
    yalcAutoUpdate().configureServer(server)
  } finally {
    process.env.PATH = env.PATH
    for (const [name, value] of [['YALC_STORE_FOLDER', env.YALC_STORE_FOLDER], ['BRANDO_YALC_FOLLOW', env.follow]]) {
      if (value === undefined) delete process.env[name]
      else process.env[name] = value
    }
  }

  server.printUrls()
  const polling = httpServer.listenerCount('close') > 0
  httpServer.emit('close')
  const calls = await readFile(path.join(root, 'yalc-calls'), 'utf8').catch(() => '')

  return { calls, logs, polling }
}

const newer = { publishes: [{ version: '0.55.0-dev', signature: 'b', at: now }], installed: { signature: 'a', at: now - day } }

test('without BRANDO_YALC_FOLLOW, a newer publish is not pulled or watched, and that is said once', async () => {
  for (const follow of [undefined, '0']) {
    const { calls, logs, polling } = await serve(newer, follow)

    assert.equal(calls, '', String(follow))
    assert.equal(polling, false, String(follow))
    assert.equal(logs.length, 1, String(follow))
    assert.equal(logs[0][0], 'info')
    assert.match(logs[0][1], /not following .*BRANDO_YALC_FOLLOW=1/)
  }
})

test('following, a newer publish is pulled on start and the store is watched', async () => {
  const { calls, logs, polling } = await serve(newer, '1')

  assert.equal(calls, `update ${pkg}\n`)
  assert.equal(polling, true)
  assert.match(logs[0][1], /pulled .* on start/)
})

test('following, an older publish from another store is still kept out', async () => {
  const older = {
    publishes: [{ version: '0.55.0-dev', signature: 'old', at: now - 10 * day }],
    installed: { signature: 'setup', at: now },
  }
  const { calls, logs } = await serve(older, '1')

  assert.equal(calls, '')
  assert.equal(logs[0][0], 'warn')
  assert.match(logs[0][1], /kept the installed/)
})
