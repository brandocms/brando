import test from 'node:test'
import assert from 'node:assert/strict'
import { Schema } from '../../assets/node_modules/@tiptap/pm/dist/model/index.js'
import { Transform } from '../../assets/node_modules/@tiptap/pm/dist/transform/index.js'
import { carryOver } from '../../assets/src/components/TipTap/carryOver.js'

// An editor goes on writing in one document while the one they share is on its way
// (`components/TipTap/carryOver.js`). A paragraph for each string.
const schema = new Schema({ nodes: { doc: { content: 'paragraph+' }, paragraph: { content: 'text*' }, text: {} } })
const doc = text => schema.node('doc', null, text.split('|').map(line => schema.node('paragraph', null, line ? [schema.text(line)] : [])))
const textOf = ({ content }) => content.content.map(({ textContent }) => textContent).join('|')

const cases = [
  // what both had, what was typed, what the shared one has, both, or nothing where theirs stays
  ['nothing typed', 'one', 'one', 'one', 'one'],
  ['nothing typed, and a colleague has', 'one', 'one', 'one by Bo', 'one by Bo'],
  ['typed at the end', 'one', 'one more', 'one', 'one more'],
  ['a space at the end', 'one', 'one ', 'one', 'one '],
  ['a new paragraph', 'one', 'one|two', 'one', 'one|two'],
  ['a colleague before it', 'one two', 'one two more', 'Bo one two', 'Bo one two more'],
  ['a colleague after it', 'one two', 'my one two', 'one two Bo', 'my one two Bo'],
  ['a colleague in another paragraph', 'one|two', 'one more|two', 'one|two Bo', 'one more|two Bo'],
  ['a new paragraph by each', 'one|two', 'one|mine|two', 'one|two|Bo', 'one|mine|two|Bo'],
  ['taken out, and a colleague after it', 'one two', 'one', 'one two Bo', 'one Bo'],
  ['both at the same place', 'one', 'one mine', 'one Bo', 'one mine Bo'],
  ['a colleague in what was taken out', 'one two six', 'one six', 'one twBBo six', null],
  ['both wrote over the same', 'one two six', 'one mine six', 'one BB six', null],
  ['typed within what a colleague wrote over', 'abc', 'aXc', 'YabcZ', null],
]

for (const [what, before, typed, shared, both] of cases) {
  test(what, () => {
    const tr = new Transform(doc(shared))
    const { at, carried } = carryOver(doc(before), doc(typed), tr)
    assert.equal(textOf(tr.doc), both ?? shared)
    assert.equal(carried, both !== null)
    tr.doc.check()
    if (what === 'typed at the end' || what === 'a colleague before it') {
      assert.equal(at(doc(typed).content.size - 1), tr.doc.content.size - 1, 'the cursor is after what was typed')
    }
  })
}
