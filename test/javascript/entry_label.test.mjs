import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

// The entry field another editor is in (`entryLabel` in
// `assets/src/Presence/fieldPresence.js`), loaded as the other hook tests load
// dependency-free source.
const source = await readFile(new URL('../../assets/src/Presence/fieldPresence.js', import.meta.url), 'utf8')
const { entryLabel } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)

// A page with these elements by selector
const page = elements => {
  globalThis.CSS = { escape: value => value }
  globalThis.document = { querySelector: selector => elements[selector] || null }
}

test('an entry field goes by its input’s name', () => {
  const label = {}
  page({ '[data-field-presence="tour[title]"]': label })
  assert.equal(entryLabel('tour[title]'), label)
})

test('a field in a row is the one in the row of that name, whatever number it has here', () => {
  const label = {}
  page({
    '[data-row-name="id-7"] > input[name^="tour[stops]["][name$="[_persistent_id]"]': { value: '4' },
    '[data-field-presence="tour[stops][4][note][en]"]': label,
  })
  assert.equal(entryLabel('tour[stops][id-7][note][en]'), label)
})

test('a row this page doesn’t have has no field here', () => {
  page({ '[data-field-presence="tour[stops][7][note]"]': {} })
  assert.equal(entryLabel('tour[stops][new-7][note]'), null)
})
