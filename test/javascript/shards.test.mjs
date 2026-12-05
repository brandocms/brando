import { test } from 'node:test'
import assert from 'node:assert/strict'

import { countTests, fullyPassed, missingTimings, summarize, weigh } from '../../e2e/playwright/scripts/shards.mjs'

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

test("a run counts for a refresh when its legacy shards all passed and left their artifacts, however many it had", () => {
  const passed = count => Array(count).fill('success')
  assert.equal(fullyPassed(passed(4), 4), true)
  assert.equal(fullyPassed(passed(8), 8), true)
  assert.equal(fullyPassed(passed(8), 7), false)
  assert.equal(fullyPassed([...passed(7), 'failure'], 8), false)
  assert.equal(fullyPassed([], 0), false)
})
