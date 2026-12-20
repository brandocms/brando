import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFile } from 'node:fs/promises'

const source = await readFile(new URL('../../assets/src/hooks/ImpactVisual/inspect.js', import.meta.url), 'utf8')
const { compare } = await import(`data:text/javascript;base64,${Buffer.from(source).toString('base64')}`)

function frame({ currentSrc, poster, backgroundImage = 'none' }) {
  const node = {
    localName: poster ? 'video' : 'img',
    currentSrc,
    textContent: '',
    style: { backgroundImage },
    getAttribute: name => name === 'poster' ? poster : null,
    getBoundingClientRect: () => ({ width: 100, height: 100, left: 0, right: 100 }),
    matches(selectors) { return selectors.split(',').includes(this.localName) },
    checkVisibility: () => true
  }
  return { contentDocument: { documentElement: { clientWidth: 800 }, body: { querySelectorAll: () => [node] } } }
}

const photo = (id, scope) => `https://example.org/admin/config/publishing/review-image/d-${id}.SFMyNTY.${scope}.signature`
const sources = [
  ['selected srcset candidate', currentSrc => ({ currentSrc })],
  ['video poster', poster => ({ poster })],
  ['layered background', (url, scope) => ({ backgroundImage: `url("${photo(2, scope)}"), url("${url}")` })]
]

for (const [kind, media] of sources) {
  test(`compares the ${kind} independently of its environment token`, t => {
    const previous = globalThis.getComputedStyle
    t.after(() => { globalThis.getComputedStyle = previous })
    globalThis.getComputedStyle = node => node.style
    const before = frame(media(photo(1, 'live'), 'live'))
    const same = frame(media(photo(1, 'staging'), 'staging'))
    const changed = frame(media(photo(3, 'staging'), 'staging'))
    assert.equal(compare(before, same).changes.length, 0)
    assert.deepEqual(compare(before, changed).changes.map(change => change.kinds), [['assets']])
  })
}
