#!/usr/bin/env node
// Splits the suite's spec files into shards of about equal running time.
//
// Playwright's own --shard balances by test count, keeping each file whole
// (fullyParallel is off), so a shard of slow block-editor files took twice as
// long as a shard of quick layout checks. This assigns whole files by their
// recorded durations instead, slowest first, each to the shard with the least
// time so far. Every spec file lands in exactly one shard; stale or missing
// timings only make the shards less even.
//
//   node scripts/shards.mjs args 2/4 [playwright args...]
//     Prints the Playwright arguments for shard 2 of 4, one per line: the
//     shard's spec files, then the options as given. File filters (paths or
//     regular expressions, as Playwright matches them) narrow the files to
//     split. Prints nothing when the shard gets no files, and fails when the
//     filters match none.
//
//   node scripts/shards.mjs refresh [run-id ...]
//     Rewrites shard-timings.json from the legacy shards of CI runs: the
//     given ones, or the latest five pull request runs whose legacy shards
//     all passed. Needs gh, signed in.
//
//   node scripts/shards.mjs record <timings.jsonl ...>
//     Rewrites shard-timings.json from timingReporter.js output: the mean
//     first-attempt duration of each test, summed per file, and each file's
//     number of tests. Files that no longer exist are left out.
//
//   node scripts/shards.mjs check
//     Fails when more than a tenth of the spec files have no recorded
//     duration. scripts/check runs it; it reads no network.
import { execFileSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..')
const timingsFile = path.join(root, 'shard-timings.json')
// Playwright's default testMatch; playwright.config.js does not override it.
const specPattern = /\.(spec|test)\.[cm]?[jt]sx?$/
// playwright.config.js ignores these unless the server is multi-site, and
// the legacy shards' server is not.
const multiSite = /^tests\/multi-site\//
const maxMissingShare = 0.1
const refreshCommand = 'cd e2e/playwright && node scripts/shards.mjs refresh'

function specFiles(dir) {
  return fs.readdirSync(path.join(root, dir), { withFileTypes: true }).flatMap(entry => {
    const rel = `${dir}/${entry.name}`
    if (entry.isDirectory()) return specFiles(rel)
    return specPattern.test(entry.name) ? [rel] : []
  })
}

function suiteFiles() {
  const all = specFiles('tests')
  return process.env.BRANDO_E2E_MULTI_SITE === '1' ? all : all.filter(file => !multiSite.test(file))
}

function readTimings() {
  return fs.existsSync(timingsFile) ? JSON.parse(fs.readFileSync(timingsFile, 'utf8')).files : {}
}

// Counts the tests a spec declares at the start of a line. Tests a loop
// declares count once; a file with none counts as an average file instead.
export function countTests(source) {
  return (source.match(/^\s*test(\.only|\.fail)?\(/gm) || []).length
}

// An entry that a hand edit or merge left without numbers counts as missing.
const isRecorded = entry => Number.isFinite(entry?.seconds) && Number.isFinite(entry?.tests)

// The seconds each file is expected to take. A file without a recorded
// duration (a new spec) takes the per-test average of the recorded files in
// its folder, or the nearest folder above it that has some, times its number
// of tests; with no tests counted, that folder's average file.
export function weigh(files, recorded, testsIn) {
  const known = Object.entries(recorded).filter(([, entry]) => isRecorded(entry))
  const folderCache = new Map()
  const folderAverages = folder => {
    if (!folderCache.has(folder)) {
      const inside = known.filter(([file]) => file.startsWith(`${folder}/`)).map(([, entry]) => entry)
      const seconds = inside.reduce((sum, entry) => sum + entry.seconds, 0)
      const tests = inside.reduce((sum, entry) => sum + entry.tests, 0)
      folderCache.set(
        folder,
        inside.length ? { perFile: seconds / inside.length, perTest: tests ? seconds / tests : null } : null
      )
    }
    return folderCache.get(folder)
  }

  return files.map(file => {
    if (isRecorded(recorded[file])) return { file, seconds: recorded[file].seconds }

    let folder = path.posix.dirname(file)
    while (folder !== '.' && !folderAverages(folder)) folder = path.posix.dirname(folder)
    const averages = folder === '.' ? null : folderAverages(folder)
    if (!averages) return { file, seconds: 1 }

    const tests = testsIn(file)
    const seconds = tests && averages.perTest !== null ? averages.perTest * tests : averages.perFile
    return { file, seconds }
  })
}

// Playwright test options that take a value, from `playwright test --help`
// (1.65). Commander gives the next argument to a required value, and to an
// optional one unless it starts with "-". `--project` takes several values,
// but this config has one project.
const requiredValue = new Set([
  '--add-reporter', '--browser', '-c', '--config', '--global-timeout', '-g', '--grep',
  '-G', '--grep-invert', '--last-failed-file', '--max-failures', '--output', '--project',
  '--repeat-each', '--reporter', '--retries', '--run-agents', '--shard', '--test-list',
  '--test-list-invert', '--timeout', '--trace', '--tsconfig', '--ui-host', '--ui-port',
  '--update-source-method', '-j', '--workers',
])
const optionalValue = new Set(['--debug', '--only-changed', '--shuffle', '-u', '--update-snapshots'])

// Separates Playwright's options (kept as given) from its file filters.
export function splitArgs(args) {
  const options = []
  const filters = []
  for (let i = 0; i < args.length; i++) {
    const arg = args[i]
    if (arg.includes('\n')) throw new Error(`Arguments cannot contain newlines: ${JSON.stringify(arg)}`)
    if (arg === '--') {
      filters.push(...args.slice(i + 1))
      break
    }
    if (!arg.startsWith('-')) {
      filters.push(arg)
      continue
    }
    options.push(arg)
    const next = args[i + 1]
    if (arg.includes('=') || next === undefined) continue
    if (requiredValue.has(arg) || (optionalValue.has(arg) && !next.startsWith('-'))) {
      options.push(next)
      i++
    }
  }
  return { options, filters }
}

// Matches file filters as Playwright does: each is a case-insensitive regular
// expression (or /re/flags) tested against the spec's absolute path.
function selectedFiles(filters) {
  const all = suiteFiles()
  if (filters.length === 0) return all

  const patterns = filters.map(filter => {
    if (/:\d+(:\d+)?$/.test(filter)) {
      throw new Error(`A shard runs whole files; run ${filter} without --shard`)
    }
    const literal = filter.match(/^\/(.*)\/([gi]*)$/)
    return literal ? new RegExp(literal[1], literal[2].replace('g', '')) : new RegExp(filter, 'i')
  })
  return all.filter(file => patterns.some(pattern => pattern.test(path.join(root, file))))
}

function shardArgs(shardArg, args) {
  const match = /^(\d+)\/(\d+)$/.exec(shardArg || '')
  const [current, total] = match ? [Number(match[1]), Number(match[2])] : []
  if (!match || total < 1 || current < 1 || current > total) {
    throw new Error(`Expected a shard as <current>/<total>, got ${shardArg}`)
  }

  const { options, filters } = splitArgs(args)
  const selected = selectedFiles(filters)
  if (selected.length === 0) throw new Error(`No spec files match ${filters.join(' ')}`)

  // Entries for deleted files would skew the folder averages.
  const existing = new Set(suiteFiles())
  const recorded = Object.fromEntries(Object.entries(readTimings()).filter(([file]) => existing.has(file)))
  const testsIn = file => countTests(fs.readFileSync(path.join(root, file), 'utf8'))
  const weighted = weigh(selected, recorded, testsIn).sort(
    (a, b) => b.seconds - a.seconds || a.file.localeCompare(b.file)
  )

  const shards = Array.from({ length: total }, () => ({ seconds: 0, files: [] }))
  for (const { file, seconds } of weighted) {
    const lightest = shards.reduce((min, shard) => (shard.seconds < min.seconds ? shard : min))
    lightest.seconds += seconds
    lightest.files.push(file)
  }

  const mine = shards[current - 1]
  console.error(
    `shard ${current}/${total}: ${mine.files.length} files, ~${Math.round(mine.seconds)} s ` +
      `(shards ${shards.map(shard => Math.round(shard.seconds)).join(' / ')} s)`
  )
  if (mine.files.length === 0) return
  // Files first: an option with an optional or repeated value (-u, --project)
  // would take a file that followed it as its value.
  for (const arg of [...mine.files.sort(), ...options]) console.log(arg)
}

// { file: { seconds, tests } } from timingReporter.js lines, for the files
// in `existing` only.
export function summarize(lines, existing) {
  const durations = new Map()
  for (const line of lines) {
    if (!line.trim()) continue
    const entry = JSON.parse(line)
    if (entry.event !== 'test' || entry.retry !== 0 || !existing.has(entry.file)) continue
    const key = `${entry.file}\n${entry.title}`
    durations.set(key, [...(durations.get(key) || []), entry.duration])
  }

  const perFile = {}
  for (const [key, runs] of durations) {
    const file = key.split('\n')[0]
    const entry = (perFile[file] ||= { seconds: 0, tests: 0 })
    entry.seconds += runs.reduce((sum, ms) => sum + ms, 0) / runs.length / 1000
    entry.tests += 1
  }

  return Object.fromEntries(
    Object.keys(perFile)
      .sort()
      .map(file => [file, { seconds: Math.round(perFile[file].seconds * 10) / 10, tests: perFile[file].tests }])
  )
}

function record(inputs) {
  if (inputs.length === 0) throw new Error('Expected one or more timings.jsonl files')

  const lines = inputs.flatMap(input => fs.readFileSync(input, 'utf8').split('\n'))
  const files = summarize(lines, new Set(suiteFiles()))
  // One line per file keeps a refresh's diff readable.
  const entries = Object.entries(files).map(([file, entry]) => `    ${JSON.stringify(file)}: ${JSON.stringify(entry)}`)
  fs.writeFileSync(timingsFile, `{\n  "files": {\n${entries.join(',\n')}\n  }\n}\n`)
  console.error(`Wrote ${Object.keys(files).length} files to ${path.relative(process.cwd(), timingsFile)}`)
}

function gh(args) {
  return execFileSync('gh', args, { cwd: root, encoding: 'utf8', stdio: ['ignore', 'pipe', 'inherit'] })
}

// Why a run's legacy shards cannot give timings, or null when every shard's
// job passed and left its artifact (a run that needed no E2E suite has none;
// CI uploads a failed shard's artifact too). The shard count is the run's
// own: it changes with the workflow.
export function unusableShards(jobs, artifacts) {
  if (jobs.length === 0) return 'it has no legacy E2E shards'
  const failed = jobs.find(job => job.conclusion !== 'success')
  if (failed) return `${failed.shard} concluded ${failed.conclusion || 'without a conclusion'}`
  const bare = jobs.find(job => !artifacts.includes(job.shard))
  return bare ? `${bare.shard} left no artifact` : null
}

// A run's legacy shards ({ shard, conclusion }, shard as in legacy-3) and the
// shards whose artifacts have not expired.
function legacyShards(run) {
  const jobs = JSON.parse(gh(['api', `repos/{owner}/{repo}/actions/runs/${run}/jobs?per_page=100`,
    '--jq', '[.jobs[] | select(.name | startswith("E2E (legacy-")) | ' +
      '{shard: (.name | ltrimstr("E2E (") | rtrimstr(")")), conclusion}]']))
  const artifacts = JSON.parse(gh(['api', `repos/{owner}/{repo}/actions/runs/${run}/artifacts?per_page=100`,
    '--jq', '[.artifacts[] | select((.name | startswith("e2e-artifacts-legacy-")) and (.expired | not)) | ' +
      '.name | ltrimstr("e2e-artifacts-")]']))
  return { jobs, artifacts }
}

// The latest pull request runs of ci.yml whose legacy shards all passed and
// still have their artifacts, as { run, shards }.
function passedRuns(wanted) {
  const runs = JSON.parse(
    gh(['run', 'list', '--workflow', 'ci.yml', '--event', 'pull_request', '--status', 'success',
      '--limit', '40', '--json', 'databaseId'])
  )
  const passed = []
  for (const { databaseId } of runs) {
    const run = String(databaseId)
    const { jobs, artifacts } = legacyShards(run)
    if (!unusableShards(jobs, artifacts)) passed.push({ run, shards: jobs.map(job => job.shard) })
    if (passed.length === wanted) break
  }
  return passed
}

function givenRuns(runIds) {
  return runIds.map(run => {
    const { jobs, artifacts } = legacyShards(run)
    const problem = unusableShards(jobs, artifacts)
    if (problem) throw new Error(`Run ${run} cannot give timings: ${problem}`)
    return { run, shards: jobs.map(job => job.shard) }
  })
}

// Each shard's timings file in a run's downloaded artifacts, and the shards
// whose artifact holds none.
export function shardTimingFiles(dir, shards, exists = fs.existsSync) {
  const files = []
  const missing = []
  for (const shard of shards) {
    const file = path.join(dir, `e2e-artifacts-${shard}`, 'test-results', 'timings.jsonl')
    if (exists(file)) files.push(file)
    else missing.push(shard)
  }
  return { files, missing }
}

function refresh(runIds) {
  const runs = runIds.length ? givenRuns(runIds) : passedRuns(5)
  if (runs.length === 0) throw new Error('No pull request run whose legacy shards all passed')

  const downloads = fs.mkdtempSync(path.join(os.tmpdir(), 'e2e-timings-'))
  try {
    const inputs = runs.flatMap(({ run, shards }) => {
      const dir = path.join(downloads, run)
      gh(['run', 'download', run, '-p', 'e2e-artifacts-legacy-*', '-D', dir])
      const { files, missing } = shardTimingFiles(dir, shards)
      if (missing.length) throw new Error(`Run ${run} has no timings for ${missing.join(', ')}; nothing was recorded`)
      return files
    })
    console.error(`Recording ${inputs.length} shard timings from runs ${runs.map(({ run }) => run).join(', ')}`)
    record(inputs)
  } finally {
    fs.rmSync(downloads, { recursive: true, force: true })
  }
}

// The spec files without a recorded duration, and whether there are too
// many of them. Entries for deleted files do not count: other branches
// delete specs, and the next refresh drops them.
export function missingTimings(files, recorded) {
  const missing = files.filter(file => !isRecorded(recorded[file]))
  return { missing, tooMany: missing.length > files.length * maxMissingShare }
}

function check() {
  const files = suiteFiles()
  const { missing, tooMany } = missingTimings(files, readTimings())
  if (!tooMany) {
    console.log(`${files.length - missing.length} of ${files.length} spec files have a recorded duration`)
    return
  }
  console.error(
    `${missing.length} of ${files.length} spec files have no recorded duration in ` +
      `e2e/playwright/shard-timings.json (more than ${maxMissingShare * 100}%), so the E2E shards ` +
      `drift apart. Refresh it from CI with:\n  ${refreshCommand}`
  )
  process.exitCode = 1
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const [command, ...args] = process.argv.slice(2)
  try {
    if (command === 'args') shardArgs(args[0], args.slice(1))
    else if (command === 'refresh') refresh(args)
    else if (command === 'record') record(args)
    else if (command === 'check') check()
    else throw new Error('Usage: shards.mjs args <current>/<total> [playwright args...] | refresh [run-id...] | record <timings.jsonl...> | check')
  } catch (error) {
    console.error(error.message)
    process.exit(1)
  }
}
