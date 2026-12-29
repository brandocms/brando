import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

const source = await readFile(new URL('../../assets/src/hooks/shared/sorted.js', import.meta.url), 'utf8')
const { sorted } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)

// A sort input in the list `list`, which counts the events it sends
const sortInput = list => {
  const input = Object.assign(new EventTarget(), { sent: 0, closest: () => list })
  input.addEventListener('input', () => { input.sent += 1 })
  return input
}
const row = inputs => ({ querySelectorAll: () => inputs })

test('a new order goes out on the sort input of the row that moved', () => {
  const list = {}
  const input = sortInput(list)
  assert.equal(sorted(row([input]), list), true)
  assert.equal(input.sent, 1)
})

test('a list inside the row keeps its sort inputs to itself', () => {
  const list = {}
  const [inner, outer] = [sortInput({}), sortInput(list)]
  assert.equal(sorted(row([inner, outer]), list), true)
  assert.deepEqual([inner.sent, outer.sent], [0, 1])
  assert.equal(sorted(row([inner]), list), false)
  assert.equal(inner.sent, 0)
})
