import { test } from 'node:test'
import assert from 'node:assert/strict'

import {
  countTests, missingTimings, shardTimingFiles, splitArgs, summarize, unusableShards, weigh,
} from '../../e2e/playwright/scripts/shards.mjs'

const recorded = {
  'tests/blocks/a.spec.js': { seconds: 40, tests: 4 },
  'tests/blocks/b.spec.js': { seconds: 20, tests: 1 },
  'tests/users/c.spec.js': { seconds: 3, tests: 3 },
}

test('a recorded file weighs its recorded duration', () => {
  assert.deepEqual(weigh(['tests/users/c.spec.js'], recorded, () => 99), [{ file: 'tests/users/c.spec.js', seconds: 3 }])
})

test("a new file weighs its folder's seconds per test times its tests", () => {
  // tests/blocks: 60 s over 5 tests
  assert.deepEqual(weigh(['tests/blocks/new.spec.js'], recorded, () => 2), [{ file: 'tests/blocks/new.spec.js', seconds: 24 }])
})

test("a new file with no tests counted weighs its folder's average file", () => {
  assert.deepEqual(weigh(['tests/blocks/new.spec.js'], recorded, () => 0), [{ file: 'tests/blocks/new.spec.js', seconds: 30 }])
})

test('a new file in a folder with no recorded files takes the nearest folder above', () => {
  // tests: 63 s over 8 tests
  assert.deepEqual(weigh(['tests/media/new.spec.js'], recorded, () => 8), [{ file: 'tests/media/new.spec.js', seconds: 63 }])
  assert.deepEqual(weigh(['tests/blocks/deep/new.spec.js'], recorded, () => 1), [
    { file: 'tests/blocks/deep/new.spec.js', seconds: 12 },
  ])
})

test("an option's value stays with the option and is not a file filter", () => {
  assert.deepEqual(splitArgs(['--shuffle', '42', 'tests/pages', '--retries', '0']), {
    options: ['--shuffle', '42', '--retries', '0'],
    filters: ['tests/pages'],
  })
})

test('an option whose value is optional takes none from the option after it', () => {
  assert.deepEqual(splitArgs(['--shuffle', '--grep', 'hover']), {
    options: ['--shuffle', '--grep', 'hover'],
    filters: [],
  })
})

test('tests are counted where a line declares one', () => {
  const source = [
    "test.describe('group', () => {",
    "  test('one', async () => {",
    "    test.skip(isMobile, 'desktop only')",
    "    if (/draft/.test(title)) return",
    '  })',
    "  test.only('two', async () => {})",
    '})',
    "const helper = () => test.step('not a test', () => {})",
  ].join('\n')
  assert.equal(countTests(source), 2)
})

test('a summary averages first attempts per test and leaves out deleted files', () => {
  const line = (file, title, duration, retry = 0) => JSON.stringify({ event: 'test', file, title, duration, retry })
  const lines = [
    JSON.stringify({ event: 'begin', tests: 4 }),
    line('tests/a.spec.js', 'one', 1000),
    line('tests/a.spec.js', 'one', 3000),
    line('tests/a.spec.js', 'one', 9000, 1),
    line('tests/a.spec.js', 'two', 500),
    line('tests/gone.spec.js', 'old', 7000),
    '',
  ]
  assert.deepEqual(summarize(lines, new Set(['tests/a.spec.js'])), { 'tests/a.spec.js': { seconds: 2.5, tests: 2 } })
})

test('timings are too stale when more than a tenth of the files have none', () => {
  const files = Array.from({ length: 20 }, (_, i) => `tests/${i}.spec.js`)
  const timings = files => Object.fromEntries(files.map(file => [file, { seconds: 1, tests: 1 }]))

  assert.equal(missingTimings(files, timings(files.slice(2))).tooMany, false)
  assert.deepEqual(missingTimings(files, timings(files.slice(3))), { missing: files.slice(0, 3), tooMany: true })
  // An entry for a deleted file neither counts nor fails the check.
  assert.equal(missingTimings(files, { ...timings(files), 'tests/gone.spec.js': { seconds: 1, tests: 1 } }).tooMany, false)
})

test('an entry without numeric seconds and tests counts as missing', () => {
  const malformed = { ...recorded, 'tests/blocks/null.spec.js': null, 'tests/blocks/empty.spec.js': {} }
  // tests/blocks: still 60 s over 5 tests
  assert.deepEqual(weigh(['tests/blocks/null.spec.js', 'tests/blocks/new.spec.js'], malformed, () => 1), [
    { file: 'tests/blocks/null.spec.js', seconds: 12 },
    { file: 'tests/blocks/new.spec.js', seconds: 12 },
  ])
  assert.deepEqual(missingTimings(['tests/blocks/null.spec.js', 'tests/blocks/empty.spec.js'], malformed).missing, [
    'tests/blocks/null.spec.js',
    'tests/blocks/empty.spec.js',
  ])
})

test('a run counts for a refresh when its legacy shards all passed and left their artifacts, however many it had', () => {
  const shards = count => Array.from({ length: count }, (_, i) => ({ shard: `legacy-${i + 1}`, conclusion: 'success' }))
  const names = jobs => jobs.map(job => job.shard)
  assert.equal(unusableShards(shards(4), names(shards(4))), null)
  assert.equal(unusableShards(shards(8), names(shards(8))), null)
  assert.match(unusableShards([], []), /no legacy E2E shards/)
})

test('a refresh names the legacy shard that did not pass or left no artifact', () => {
  const jobs = [
    { shard: 'legacy-1', conclusion: 'success' },
    { shard: 'legacy-2', conclusion: 'failure' },
    { shard: 'legacy-3', conclusion: 'success' },
  ]
  // CI uploads a failed shard's artifact too.
  assert.match(unusableShards(jobs, ['legacy-1', 'legacy-2', 'legacy-3']), /legacy-2 concluded failure/)
  assert.match(unusableShards([jobs[0], jobs[2]], ['legacy-1', 'legacy-2']), /legacy-3 left no artifact/)
})

test("a run's timings are missing when any shard's artifact holds no timings file", () => {
  const present = new Set(['/runs/1/e2e-artifacts-legacy-1/test-results/timings.jsonl'])
  assert.deepEqual(shardTimingFiles('/runs/1', ['legacy-1', 'legacy-2'], file => present.has(file)), {
    files: ['/runs/1/e2e-artifacts-legacy-1/test-results/timings.jsonl'],
    missing: ['legacy-2'],
  })
})
