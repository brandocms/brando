import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// What a note calls a field in a row (`assets/src/Notes/fieldPath.js`), loaded
// as the other hook tests load dependency-free source.
const source = await readFile(new URL('../../assets/src/Notes/fieldPath.js', import.meta.url), 'utf8')
const { fieldName, fieldPath } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)

// A form with these rows of `tour[stops]` in page order: `[number, key, name]`
const form = rows => ({
  querySelectorAll: () => rows.map(([number, rowKey, rowName = rowKey]) => ({
    name: `tour[stops][${number}][_persistent_id]`,
    closest: () => (rowKey ? { dataset: { rowKey, rowName } } : null),
  })),
})

const mine = form([['3', 'new-a'], ['0', 'id-7'], ['1', 'id-9', 'new-b']])
const theirs = form([['8', 'new-a'], ['0', 'id-7'], ['5', 'id-9']])

test('a field in a row goes by the row’s key, whatever number each page has for it', () => {
  for (const [name, path] of [
    ['tour[stops][3][label]', 'stops.new-a.label'],
    ['tour[stops][0][note][en]', 'stops.id-7.note.en'],
    ['tour[stops][1][label]', 'stops.id-9.label'],
  ]) {
    assert.equal(fieldPath(mine, name), path)
    assert.equal(fieldName(mine, 'tour', path), name)
  }
  assert.equal(fieldName(theirs, 'tour', 'stops.new-a.label'), 'tour[stops][8][label]')
  // Stored since, and still known by the name it had
  assert.equal(fieldName(mine, 'tour', 'stops.new-b.label'), 'tour[stops][1][label]')
  assert.equal(fieldName(theirs, 'tour', 'stops.id-404.label'), null)
})

test('a note from before the rows had names is on the row in its place', () => {
  assert.equal(fieldName(mine, 'tour', 'stops.0.label'), 'tour[stops][3][label]')
  assert.equal(fieldName(mine, 'tour', 'stops.4.label'), null)
})

test('a row without a key goes by its place', () => {
  const plain = form([['0'], ['1']])
  assert.equal(fieldPath(plain, 'tour[stops][1][label]'), 'stops.1.label')
  assert.equal(fieldName(plain, 'tour', 'stops.1.label'), 'tour[stops][1][label]')
})

test('a field that is in no row goes by its name', () => {
  for (const [name, path] of [['tour[title]', 'title'], ['tour[meta][description]', 'meta.description'], ['tour[guide][name]', 'guide.name']]) {
    assert.equal(fieldPath(mine, name), path)
    assert.equal(fieldName(mine, 'tour', path), name)
  }
  assert.equal(fieldPath(mine, 'tour'), null)
})
