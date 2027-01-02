const { test, expect } = require('../../../e2e/playwright/node_modules/@playwright/test')

// An editor that only joins a shared text changes nothing in it: not as it gets the text, not
// with the cursor in it, and not as it gets it again once the line is back. What it changed
// counted as typed by its editor.
const kinds = {
  'a space at the end': '<p>Harbour </p>',
  'a space at the start': '<p> Harbour</p>',
  'two spaces together': '<p>Har  bour</p>',
  'a space that does not break': '<p>Harbour\u00a0</p>',
  'a new line in the markup': '<p>Har\nbour</p>',
  'a space beside bold': '<p><strong>Har</strong> bour <strong>at</strong> </p>',
  'a space in bold': '<p>Har <strong> bour </strong></p>',
  'a space beside a link': '<p><a href="/quay">Harbour</a> </p>',
  'a space in a link': '<p><a href="/quay">Harbour </a></p>',
  'a space in a button': '<p><a href="/quay" class="action-button">Harbour </a></p>',
  'an address': '<p>See www.example.com </p>',
  'an anchor that is there twice': '<p><span data-type="jump-anchor" id="a">Har</span> bour <span data-type="jump-anchor" id="a">at</span></p>',
  'a heading last': '<h2>Harbour </h2>',
  'a list last': '<ul><li><p>Harbour </p></li></ul>',
  'a numbered list last': '<ol start="3"><li><p>Harbour </p></li></ol>',
  'a quote last': '<blockquote><p>Harbour </p></blockquote>',
  'a line across last': '<p>Harbour</p><hr>',
  'code last': '<pre><code>a  b \n c </code></pre>',
  'an empty paragraph last': '<p>Harbour</p><p></p>',
  'a line break last': '<p>Harbour<br></p>',
  'nothing': '',
}

for (const [what, content] of Object.entries(kinds)) {
  test(`joining changes nothing: ${what}`, async ({ page }) => {
    await page.goto('/tiptap.html')
    await page.waitForFunction(() => !!window.harness)
    const changed = await page.evaluate(async content => {
      const shared = await harness.share(content)
      const input = []
      shared.input.addEventListener('input', () => input.push(shared.input.value))
      for (const is of [true, false, true]) {
        await shared.connected(is)
        shared.editor.commands.focus()
      }
      return { changes: shared.changes, input }
    }, content)
    expect(changed).toEqual({ changes: [], input: [] })
  })
}

test('what is typed in a shared text is put in order with it', async ({ page }) => {
  await page.goto('/tiptap.html')
  await page.waitForFunction(() => !!window.harness)
  const text = await page.evaluate(async () => {
    const shared = await harness.share('<h2>Harbour</h2>')
    await shared.connected(true)
    shared.editor.commands.focus('end')
    shared.editor.commands.insertContent('!')
    return [shared.editor.getHTML(), shared.changes.length > 0]
  })
  expect(text).toEqual(['<h2>Harbour!</h2><p></p>', true])
})
