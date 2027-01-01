import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// Exercise ownership and insertion order separately from the browser's
// measured animation tests. The only animation dependency records its row.
const source = (await readFile(new URL('../../assets/src/hooks/TableRows/index.js', import.meta.url), 'utf8'))
  .replace("import revealRow from '../../rowMotion'", 'const revealRow = (row, removing = false) => { row.revealed++; row.removing = removing }')
const { default: tableRows } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)

test('a row that is added in a list inside a row is that list\'s', t => {
  const previous = globalThis.MutationObserver
  globalThis.MutationObserver = class {
    observe() {}
    disconnect() {}
  }
  t.after(() => { globalThis.MutationObserver = previous })
  const outer = { dataset: {}, addEventListener() {} }
  const row = list => ({ parentElement: { closest: () => list }, revealed: 0 })
  let rows = [row(outer), row(outer)]
  outer.querySelectorAll = () => rows
  const hook = { ...tableRows(), el: outer }
  hook.mounted()

  const [inside, added] = [row({}), row(outer)]
  rows = [rows[0], inside, rows[1], added]
  hook.reveal()
  assert.deepEqual(rows.map(row => row.revealed), [0, 0, 0, 1])
})

test('every row in a batch addition reveals instead of leaving', () => {
  const rows = [{ revealed: 0 }, { revealed: 0 }, { revealed: 0 }]
  const hook = { ...tableRows(), drawn: new Set(), rows: () => rows }
  hook.reveal()
  assert.ok(rows.every(row => row.revealed === 1 && row.removing === false))
})

test('a row a colleague puts in above is the one that reveals', () => {
  const [mine, theirs] = [{ revealed: 0 }, { revealed: 0 }]
  const hook = { ...tableRows(), drawn: new Set([mine]), rows: () => [theirs, mine] }
  hook.reveal()
  assert.deepEqual([theirs.revealed, mine.revealed], [1, 0])
})
