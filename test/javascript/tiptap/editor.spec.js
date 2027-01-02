const { test, expect } = require('../../../e2e/playwright/node_modules/@playwright/test')

async function setup(page, options = {}) {
  await page.goto('/tiptap.html')
  await page.waitForFunction(() => !!window.harness)
  await page.evaluate(options => harness.create(options), options)
  if (options.activate !== false) await page.getByRole('button', { name: 'Edit text: Introduction', exact: true }).click()
  await expect(page.locator('.ProseMirror')).toBeVisible()
}
const html = page => page.evaluate(() => harness.current.editor.getHTML())
const command = (page, name, ...args) => page.evaluate(({ name, args }) => harness.current.editor.commands[name](...args), { name, args })

test('ordinary rich text mounts immediately while a block-owned HTML variable stays dormant', async ({ page }) => {
  await setup(page, { type: 'rich_text', activate: false })
  await expect(page.locator('.tiptap[contenteditable=true]')).toBeVisible()
  await expect(page.locator('.tiptap-activate')).toHaveCount(0)
  await page.locator('.tiptap').click()
  await page.keyboard.type('Ready to edit. ')
  await expect(page.locator('.tiptap-text')).toHaveValue(/Ready to edit/)
  await setup(page, { type: 'rich_text', inBlockField: true, activate: false })
  await expect(page.locator('.tiptap-preview')).toBeVisible()
  await expect(page.locator('.tiptap-editor-shell')).toHaveCount(0)
})

test('dormant preview keeps the exact form value until keyboard activation', async ({ page }) => {
  const content = '<p class="legacy">Our <strong>rooms</strong> &amp; gardens.</p>'
  await setup(page, { content, activate: false })
  await expect(page.locator('.tiptap-editor-shell')).toHaveCount(0)
  await expect(page.locator('.tiptap-preview')).toContainText('Our rooms & gardens.')
  expect(await page.evaluate(() => new FormData(harness.current.form).get('page[body]'))).toBe(content)
  const button = page.getByRole('button', { name: 'Edit text: Introduction', exact: true })
  await button.focus()
  await page.keyboard.press('Enter')
  await expect(page.locator('.tiptap[contenteditable=true]')).toBeFocused()
  await expect(page.locator('.tiptap-preview')).toHaveCount(0)
  await page.keyboard.type('Welcome. ')
  await expect(page.locator('.tiptap-text')).toHaveValue(/Welcome/)
  await page.getByRole('button', { name: 'After editor', exact: true }).click()
  await expect(page.locator('.tiptap-editor-shell')).toHaveCount(1)
  expect(await page.evaluate(() => harness.current.editor.can().undo())).toBe(true)
})

// As in any editor. Who opens a text to add a sentence isn't to begin before its first word
test('the cursor is where the text was clicked, and after its last word otherwise', async ({ page }) => {
  const content = '<p>Harbour</p><p>Open at night</p>'
  const preview = page.locator('.tiptap-preview-content')
  const open = async click => {
    await setup(page, { content, activate: false })
    await click()
    await expect(page.locator('.tiptap[contenteditable=true]')).toBeFocused()
    await page.keyboard.type('!')
    return html(page)
  }
  const last = '<p>Harbour</p><p>Open at night!</p>'
  expect(await open(() => page.locator('.tiptap-activate').click())).toBe(last)
  expect(await open(async () => {
    const line = await preview.locator('p').last().boundingBox()
    await page.mouse.click(line.x + 4, line.y + line.height + 4)
  })).toBe(last)
  expect(await open(async () => {
    const line = await preview.locator('p').first().boundingBox()
    await page.mouse.click(line.x + line.width - 4, line.y + line.height / 2)
  })).toBe('<p>Harbour!</p><p>Open at night</p>')
})

test('dormant replacements, patches and configuration changes reach the eventual editor', async ({ page }) => {
  await setup(page, { activate: false })
  await page.evaluate(() => {
    const { hook } = harness.current
    hook.replaceContent({ html: '<p>Remote revision</p>', revision: 5, epoch: 'first' })
    hook.replaceContent({ html: '<p>Stale</p>', revision: 4, epoch: 'first' })
    hook.el.dataset.tiptapExtensions = 'p|bold'
    hook.updated()
  })
  await expect(page.locator('.tiptap-preview-content')).toHaveText('Remote revision')
  await expect(page.locator('.tiptap-text')).toHaveValue('<p>Remote revision</p>')
  expect(await page.evaluate(() => !!harness.current.editor)).toBe(false)
  await page.evaluate(() => {
    harness.current.input.value = '<p>Recovered value</p>'
    harness.current.hook.updated()
    harness.current.hook.remount()
  })
  await expect(page.locator('.tiptap-preview-content')).toHaveText('Recovered value')
  await page.locator('.tiptap-preview-content').click()
  await expect(page.locator('.tiptap[contenteditable=true]')).toHaveText('Recovered value')
  await expect(page.locator('.tiptap[contenteditable=true]')).toBeFocused()
  await expect(page.getByRole('button', { name: 'Bold', exact: true })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Italic', exact: true })).toHaveCount(0)
})

test('an editor that is drawn again with its own text keeps the space at the end, and takes another text', async ({ page }) => {
  await setup(page, { content: '<p>Harbour</p>' })
  await page.locator('.ProseMirror').click()
  await page.keyboard.press(process.platform === 'darwin' ? 'Meta+ArrowDown' : 'Control+End')
  await page.keyboard.type(' at ')
  await page.evaluate(() => harness.current.hook.remount())
  await page.keyboard.type('night')
  await expect(page.locator('.tiptap-text')).toHaveValue('<p>Harbour at night</p>')

  await page.evaluate(() => {
    harness.current.input.value = '<p>Quay</p>'
    harness.current.hook.remount()
  })
  await expect(page.locator('.ProseMirror')).toHaveText('Quay')
})

// A form without drafts, as Globals. LiveView sends all of it again, and the hooks hear
// that the page is back once that has been answered
test('a text typed in without a connection takes what a colleague has made of it since', async ({ page }) => {
  await setup(page, { type: 'rich_text', content: '<p>Harbour</p>', activate: false })
  const drawn = value => page.evaluate(value => {
    const { current: { input }, pending } = harness
    const to = Object.assign(document.createElement('input'), { type: 'hidden', name: input.name, value })
    pending.patching(input, to)
    return to.value
  }, value)
  await page.evaluate(() => {
    const { current: { form, hook }, pending } = harness
    form.setAttribute('phx-change', 'validate')
    hook.el.setAttribute('phx-hook', 'Brando.TipTap')
    document.addEventListener('input', ({ target }) => pending.typed(target))
  })
  await page.locator('.ProseMirror').click()
  await page.evaluate(() => harness.current.hook.disconnected())
  await page.keyboard.type('My')
  expect(await drawn('<p>Harbour</p>')).toContain('My')
  await page.evaluate(() => harness.current.hook.reconnected())
  expect(await drawn('<p>Quay</p>')).toBe('<p>Quay</p>')
})

test('dormant previews respect locks, can clear without mounting and clean up', async ({ page }) => {
  await setup(page, { activate: false })
  await page.evaluate(() => harness.current.form.classList.add('field-locked'))
  await expect(page.locator('.tiptap-activate')).toBeDisabled()
  await page.evaluate(() => harness.current.hook.activate())
  expect(await page.evaluate(() => !!harness.current.editor)).toBe(false)
  await page.evaluate(() => harness.current.form.classList.remove('field-locked'))
  await expect(page.locator('.tiptap-activate')).toBeEnabled()
  await page.evaluate(() => harness.current.hook.el.dispatchEvent(new Event('brando:tiptap:clear')))
  await expect(page.locator('.tiptap-text')).toHaveValue('')
  await expect(page.locator('.tiptap-preview')).toContainText('Write something…')
  expect(await page.evaluate(() => !!harness.current.editor)).toBe(false)
  await page.evaluate(() => harness.current.hook.destroyed())
  expect(await page.evaluate(() => harness.app.components.length)).toBe(0)
  expect(await page.evaluate(() => harness.errors)).toEqual([])
})

test('dormant footnotes open without activation and renumber after a remote removal', async ({ page }) => {
  await page.goto('/tiptap.html')
  await page.waitForFunction(() => !!window.harness)
  await page.evaluate(async () => {
    document.getElementById('fixture').classList.add('blocks-wrapper')
    await harness.create({ content: '<p>First<sup data-footnote-uid="first">•</sup></p>' })
    await harness.create({ content: '<p>Second<sup data-footnote-uid="second">•</sup></p>', formTarget: '42' })
  })
  await expect(page.getByRole('button', { name: 'Edit footnote 2', exact: true })).toBeVisible()
  await page.evaluate(() => harness.app.components[0].replaceContent({ html: '<p>First</p>', revision: 1 }))
  await expect(page.getByRole('button', { name: 'Edit footnote 2', exact: true })).toHaveCount(0)
  await page.getByRole('button', { name: 'Edit footnote 1', exact: true }).click()
  await expect(page.locator('.tiptap-editor-shell')).toHaveCount(0)
  expect(await page.evaluate(() => harness.current.sent.find(event => event.name === 'open_footnote'))).toMatchObject({
    target: '42', payload: { uid: 'second', number: '1' },
  })
  await expect(page.locator('.tiptap-text').last()).toHaveValue('<p>Second<sup data-footnote-uid="second">•</sup></p>')
})

test('155 rich text fields start dormant and only the selected field creates an editor', async ({ page }) => {
  await page.goto('/tiptap.html')
  await page.waitForFunction(() => !!window.harness)
  const preview = await page.evaluate(async () => {
    const start = performance.now()
    for (let i = 0; i < 155; i++) await harness.create({ content: `<p>Field ${i}: <strong>formatted content</strong> with a <a href="/rooms">link</a>.</p>` })
    document.body.getBoundingClientRect()
    return { ms: performance.now() - start, nodes: document.querySelectorAll('#fixture *').length }
  })
  await expect(page.locator('.tiptap-preview')).toHaveCount(155)
  await expect(page.locator('.tiptap-editor-shell')).toHaveCount(0)
  const activation = await page.evaluate(async () => {
    const start = performance.now()
    await harness.activate()
    document.body.getBoundingClientRect()
    return performance.now() - start
  })
  await expect(page.locator('.tiptap-editor-shell')).toHaveCount(1)
  await expect(page.locator('.tiptap-preview')).toHaveCount(154)
  await expect(page.locator('.tiptap[contenteditable=true]')).toBeFocused()
  await page.keyboard.type('Updated ')
  await expect(page.locator('.tiptap-text').last()).toHaveValue(/Updated/)
  await expect(page.locator('.tiptap-text').first()).toHaveValue('<p>Field 0: <strong>formatted content</strong> with a <a href="/rooms">link</a>.</p>')
  expect(await page.evaluate(() => harness.errors)).toEqual([])
  console.log('Tiptap 155 dormant fields:', JSON.stringify({ preview, activationMs: activation }))
})

test('preview HTML is inert and never replaces the original input', async ({ page }) => {
  const content = '<p onclick="window.previewExecuted=true" style="position:fixed;color:red">Safe <strong>text</strong></p><img src=x onerror="window.previewExecuted=true"><script>window.previewExecuted=true</script>'
  await setup(page, { activate: false, content })
  await expect(page.locator('.tiptap-preview-content')).toHaveText('Safe text')
  await expect(page.locator('.tiptap-preview-content script, .tiptap-preview-content img, .tiptap-preview-content [onclick]')).toHaveCount(0)
  expect(await page.evaluate(() => window.previewExecuted)).toBeUndefined()
  expect(await page.locator('.tiptap-preview-content p').evaluate(el => el.style.position)).toBe('')
  await expect(page.locator('.tiptap-text')).toHaveValue(content)
})

for (const [name, options, target] of [
  ['block form', { formTarget: '42' }, '42'],
  ['explicit editor target', { formTarget: '42', editorTarget: '43' }, '43'],
  ['LiveView form', {}, null],
]) {
  test(`nested editor routes link requests and replies to its ${name}`, async ({ page }) => {
    await setup(page, { ...options, nestedComponent: '99', content: '<p>Oslo</p>' })
    await page.locator('.ProseMirror').click()
    await command(page, 'selectAll')
    await page.getByRole('button', { name: 'Link', exact: true }).click()
    expect(await page.evaluate(() => harness.current.sent.find(e => e.name === 'tiptap_link_dialog').target)).toBe(target)
    await page.evaluate(() => {
      const c = harness.current, request = c.sent.find(e => e.name === 'tiptap_link_dialog').payload
      c.emit('set_link', { request_id: request.request_id, href: '/oslo', mark_type: 'link', link_text: 'Oslo' })
    })
    expect(await page.evaluate(() => harness.current.sent.find(e => e.name === 'tiptap_link_result'))).toMatchObject({ target, payload: { applied: true } })
    expect(await html(page)).toContain('href="/oslo"')
  })
}

// An entry's own fields are in one form, and its blocks after it in forms of
// their own. Both are in the entry's form component.
test('the link dialog of an entry field gets the anchors of its text and of the blocks', async ({ page }) => {
  await setup(page, { content: '<p><span data-type="jump-anchor" id="getting-here">Arrival</span></p>' })
  await page.evaluate(() => {
    const root = document.getElementById('fixture')
    root.classList.add('brando-form')
    root.insertAdjacentHTML('beforeend', '<div class="blocks-wrapper"><div data-block-anchor="rooms"></div><div data-block-type="module"></div></div>')
  })
  await command(page, 'selectAll')
  await page.getByRole('button', { name: 'Link', exact: true }).click()
  const { anchors } = await page.evaluate(() => harness.current.sent.find(e => e.name === 'tiptap_link_dialog').payload)
  expect(anchors).toEqual(['getting-here', 'rooms'])
})

test('nested editor routes footnotes, commits and AI to its current form owner', async ({ page }) => {
  await setup(page, { nestedComponent: '99', formTarget: '42', content: '<p>Oslo</p>' })
  await page.locator('.ProseMirror').click()
  await command(page, 'setTextSelection', 5)
  await page.getByRole('button', { name: 'Add footnote', exact: true }).click()
  await page.evaluate(() => harness.current.emit('insert_footnote', { uid: 'oslo-note' }))
  await page.getByRole('button', { name: 'Edit footnote 1', exact: true }).click()
  const sent = await page.evaluate(() => harness.current.sent)
  for (const name of ['focus', 'create_footnote', 'commit_tiptap', 'open_footnote']) {
    expect(sent.find(e => e.name === name)).toMatchObject({ target: '42' })
  }
  expect(sent.findLast(e => e.name === 'commit_tiptap').payload.form).toContain('oslo-note')

  // The next event must use the patched form target, not a CID cached at mount.
  await page.evaluate(() => harness.current.form.setAttribute('phx-target', '44'))
  await page.getByRole('button', { name: 'Write with AI', exact: true }).click()
  await page.getByRole('button', { name: 'Generate suggestion', exact: true }).click()
  await page.getByRole('button', { name: 'Cancel', exact: true }).click()
  expect(await page.evaluate(() => harness.current.sent.find(e => e.name === 'tiptap_ai_generate'))).toMatchObject({ target: '44' })
  expect(await page.evaluate(() => harness.current.sent.find(e => e.name === 'tiptap_ai_cancel'))).toMatchObject({ target: '44' })
})

test('link dialog acknowledges success only after the owning form commits the HTML', async ({ page }) => {
  await setup(page, { formTarget: '42', nestedComponent: '99', footnotes: false, deferCommits: true, content: '<p>Oslo</p>' })
  await command(page, 'selectAll')
  await page.getByRole('button', { name: 'Link', exact: true }).click()
  await page.evaluate(() => {
    const c = harness.current, request = c.sent.find(e => e.name === 'tiptap_link_dialog').payload
    c.emit('set_link', { request_id: request.request_id, href: '/oslo', mark_type: 'link', link_text: 'Oslo' })
  })
  const pending = await page.evaluate(() => harness.current.sent)
  const commit = pending.find(e => e.name === 'commit_tiptap')
  expect(commit.target).toBe('42')
  expect(new URLSearchParams(commit.payload.form).get('page[body]')).toContain('href="/oslo"')
  expect(pending.some(e => e.name === 'tiptap_link_result')).toBe(false)
  await page.evaluate(() => harness.current.commitReplies.shift()({}))
  expect(await page.evaluate(() => harness.current.sent.at(-1))).toMatchObject({
    name: 'tiptap_link_result', target: '42', payload: { applied: true },
  })
})

test('writing focus uses the editor frame and toolbar keyboard focus stays visible', async ({ page }) => {
  await setup(page)
  const editor = page.locator('.ProseMirror'), shell = page.locator('.tiptap-editor-shell')
  await editor.click()
  await expect(editor).toBeFocused()
  await expect(editor).toHaveCSS('outline-style', 'none')
  // cd07cfdbf dropped the shell's focus ring deliberately — it boxed in every
  // editor on the page, and the caret plus the active toolbar carry the signal
  // instead. Assert its absence so the ring cannot creep back.
  await expect(shell).toHaveCSS('box-shadow', 'none')
  await editor.press('Alt+F10')
  const button = page.getByRole('toolbar').locator('button:focus')
  await expect(button).toBeFocused()
  await expect(button).toHaveCSS('outline-style', 'solid')
  await page.getByRole('button', { name: 'After editor', exact: true }).focus()
  await expect(shell).toHaveCSS('box-shadow', 'none')
})

test('list input rules, Tab and Shift-Tab use one ProseMirror runtime', async ({ page }) => {
  await setup(page, { content: '<p></p>' })
  const doc = page.locator('.ProseMirror')
  await doc.click(); await page.keyboard.type('1. First'); await page.keyboard.press('Enter'); await page.keyboard.type('Second')
  await expect(doc.locator('ol > li')).toHaveCount(2)
  await page.keyboard.press('Tab'); await expect(doc.locator('ol ol li')).toHaveCount(1)
  await page.keyboard.press('Shift+Tab'); await expect(doc.locator('ol > li')).toHaveCount(2)
  await command(page, 'setContent', '<p></p>'); await doc.click(); await page.keyboard.type('- Bullet')
  await expect(doc.locator('ul li')).toHaveCount(1)
  expect(await page.evaluate(() => harness.errors)).toEqual([])
})

// A colleague's text can be on its way to one that its editor has only been in
test('a text with footnotes that nobody has typed in goes nowhere when it is left', async ({ page }) => {
  await setup(page, { content: '<p>Oslo</p>' })
  await page.evaluate(() => {
    const root = document.getElementById('fixture')
    root.setAttribute('phx-hook', 'Brando.Form')
    window.stored = true
    root.brandoSettled = () => window.stored
    root.addEventListener('input', () => { window.stored = false }, true)
  })
  const visit = async typed => {
    await page.locator('.ProseMirror').click()
    if (typed) await page.keyboard.type(typed)
    await page.getByRole('button', { name: 'After editor', exact: true }).focus()
    await expect(page.locator('.ProseMirror')).not.toBeFocused()
    return page.evaluate(() => harness.current.sent.filter(({ name }) => name === 'commit_tiptap').length)
  }
  expect(await visit()).toBe(0)
  expect(await visit('Ski ')).toBe(1)
})

test('what another writes while a letter is composed comes after it, or stays out', async ({ page }) => {
  const ime = await page.context().newCDPSession(page)
  const compose = text => ime.send('Input.imeSetComposition', { text, selectionStart: text.length, selectionEnd: text.length })
  const state = () => page.evaluate(() => ({ input: harness.current.input.value, text: harness.current.editor.getText() }))
  const arrives = value => page.evaluate(value => {
    harness.current.input.value = value
    harness.current.hook.replaceContent()
  }, value)
  await setup(page, { content: '<p>Oslo</p>' })
  await page.locator('.ProseMirror').click()
  await page.keyboard.press('End')

  await compose('e')
  await arrives('<p>Bergen</p>')
  // The next letter is over what the editor shows
  expect(await state()).toEqual({ input: '<p>Osloe</p>', text: 'Osloe' })
  await compose('é')
  await ime.send('Input.insertText', { text: 'é' })
  expect(await state()).toEqual({ input: '<p>Osloé</p>', text: 'Osloé' })

  await compose('e')
  await arrives('<p>Bergen</p>')
  await ime.send('Input.insertText', { text: 'e' })
  await expect.poll(state).toEqual({ input: '<p>Bergen</p>', text: 'Bergen' })
})

test('restrictions gate shortcuts/commands while preserving legacy HTML', async ({ page }) => {
  await setup(page, { extensions: 'p|bold', content: '<h6>Legacy heading</h6><blockquote><p>Old quote</p></blockquote><p><u>Underlined</u></p>' })
  expect(await html(page)).toContain('<h6>Legacy heading</h6>')
  expect(await command(page, 'toggleUnderline')).toBe(false)
  expect(await command(page, 'toggleBlockquote')).toBe(false)
  expect(await command(page, 'setHeading', { level: 2 })).toBe(false)
  await command(page, 'setContent', '<p></p>'); await page.locator('.ProseMirror').click(); await page.keyboard.type('> Plain')
  expect(await html(page)).toBe('<p>&gt; Plain</p>')
  await page.keyboard.press(process.platform === 'darwin' ? 'Meta+b' : 'Control+b'); await page.keyboard.type(' bold')
  expect(await html(page)).toContain('<strong>')
})

test('blockquote is available only with explicit configuration', async ({ page }) => {
  await setup(page, { extensions: 'p|blockquote', content: '<p></p>' })
  await page.locator('.ProseMirror').click(); await page.keyboard.type('> Quote')
  expect(await html(page)).toContain('<blockquote>')
})

test('buttons share URL validation and round-trip extra classes without nested links', async ({ page }) => {
  await setup(page, { content: '<p><a class="action-button extra" href="/rooms" data-identifier-id="12">Rooms</a></p>' })
  expect(await html(page)).toContain('action-button extra')
  await command(page, 'selectAll')
  expect(await command(page, 'setButton', { href: 'javascript:void(0)' })).toBe(false)
  expect(await command(page, 'setLink', { href: 'javascript:void(0)' })).toBe(false)
  await command(page, 'setLink', { href: '/safe', class: null })
  expect((await html(page)).match(/<a /g)).toHaveLength(1)
  expect(await html(page)).toContain('data-identifier-id="12"')
})

test('footnote insertion preserves selected words and uses a mapped insertion position', async ({ page }) => {
  await setup(page, { content: '<p>Selected words remain.</p>' })
  await command(page, 'setTextSelection', { from: 1, to: 9 })
  await page.getByRole('button', { name: 'Add footnote', exact: true }).click()
  await page.evaluate(() => harness.current.emit('insert_footnote', { uid: 'note-1' }))
  expect(await html(page)).toBe('<p>Selected<sup data-footnote-uid="note-1">•</sup> words remain.</p>')
})

test('echoes retain history; real replacement resets it without recreating editor/listeners', async ({ page }) => {
  await setup(page)
  await command(page, 'insertContent', 'New ')
  expect(await page.evaluate(() => harness.current.editor.can().undo())).toBe(true)
  const result = await page.evaluate(() => {
    const { hook, editor, handlers } = harness.current
    const before = handlers.size
    hook.remount(); hook.remount(); hook.updated()
    const same = hook._editor === editor && handlers.size === before && editor.can().undo()
    hook.replaceContent({ html: '<p>Remote revision</p>', revision: 5 })
    hook.replaceContent({ html: 'Remote revision', revision: 6 })
    hook.replaceContent({ html: '<p>Stale</p>', revision: 4 })
    hook.commitInput()
    const source = new URLSearchParams(harness.current.sent.at(-1).payload.form).get('page[body]')
    return { same, undo: editor.can().undo(), html: editor.getHTML(), source }
  })
  expect(result).toEqual({ same: true, undo: false, html: '<p>Remote revision</p>', source: 'Remote revision' })
  await page.evaluate(() => harness.current.hook.destroyed())
  expect(await page.evaluate(() => harness.app.components.length)).toBe(0)
})

test("another paragraph that changes leaves what is selected, and what can be undone", async ({ page }) => {
  await setup(page, { content: '<p>First.</p><p>Two words here.</p><p>Third.</p>' })
  await command(page, 'insertContentAt', { from: 1, to: 1 }, 'My ')
  const result = await page.evaluate(() => {
    const { hook, editor, input } = harness.current
    const selected = () => editor.state.doc.textBetween(editor.state.selection.from, editor.state.selection.to)
    const typed = []
    input.addEventListener('input', () => typed.push(input.value))
    editor.commands.setTextSelection({ from: 16, to: 21 })
    const before = selected()
    const theirs = '<p>My First.</p><p>Two words here.</p><p>Third, by them.</p><p>And more</p>'
    const texts = [theirs, `<p>New</p>${theirs}`].map(html => {
      hook.replaceContent({ html })
      return [editor.getHTML() === html, selected()]
    })
    const sent = [...typed]
    editor.commands.undo()
    return { before, texts, sent, html: editor.getHTML() }
  })
  expect(result.before).toBe('words')
  expect(result.texts).toEqual([[true, 'words'], [true, 'words']])
  expect(result.sent).toEqual([])
  expect(result.html).toBe('<p>New</p><p>First.</p><p>Two words here.</p><p>Third, by them.</p><p>And more</p>')
})

test('anchors retain readable IDs across formatting and can be removed at a caret', async ({ page }) => {
  await setup(page, { content: '<p><span data-type="jump-anchor" id="getting-here">Arrival information</span></p>' })
  await command(page, 'setTextSelection', { from: 3, to: 8 }); await command(page, 'toggleBold')
  expect((await html(page)).match(/id="getting-here"/g)).toHaveLength(1)
  await command(page, 'setTextSelection', 4); await command(page, 'unsetJumpAnchor')
  expect(await html(page)).not.toContain('getting-here')
})

test('named styles remain distinct and visual clearing retains links and anchors', async ({ page }) => {
  await setup(page, { styles: [{ element: 'span', class: 'foo-bar', label: 'First' }, { element: 'span', class: 'foo_bar', label: 'Second' }], content: '<p><span data-type="jump-anchor" id="here"><a href="/here"><span class="foo-bar">First</span> <span class="foo_bar">Second</span></a></span></p>' })
  const before = await html(page)
  expect(before).toContain('class="foo-bar"'); expect(before).toContain('class="foo_bar"'); expect(before).not.toContain('style_')
  await command(page, 'selectAll'); await page.getByRole('button', { name: 'More formatting', exact: true }).click(); await page.getByRole('menuitem', { name: 'Remove text formatting' }).click()
  const after = await html(page)
  expect(after).toContain('id="here"'); expect(after).toContain('href="/here"'); expect(after).not.toContain('class="foo')
})

// As Google Docs puts it on the clipboard: everything in a <b> that isn't bold, and the
// weight of each piece in its style
test('text copied in Google Docs is bold where it is bold there', async ({ page }) => {
  await setup(page, { content: '<p></p>' })
  const piece = (text, weight = 400) => `<span style="font-size:11pt;font-family:Arial,sans-serif;background-color:transparent;font-weight:${weight};font-style:normal;font-variant:normal;text-decoration:none;vertical-align:baseline;white-space:pre;white-space:pre-wrap;">${text}</span>`
  const line = pieces => `<p dir="ltr" style="line-height:1.38;margin-top:0pt;margin-bottom:0pt;">${pieces}</p>`
  await page.evaluate(copied => harness.current.editor.view.pasteHTML(copied),
    `<meta charset='utf-8'><meta charset="utf-8"><b style="font-weight:normal;" id="docs-internal-guid-1d1c5c8e-7fff-3c0a-8d4f-5d8f0a6b2c11"><ul style="margin-top:0;margin-bottom:0;padding-inline-start:48px;"><li dir="ltr" style="list-style-type:disc;font-size:11pt;font-weight:400;" aria-level="1">${line(piece('Breakfast'))}</li></ul>${line(piece('All rooms have a ') + piece('sea view', 700) + piece('.'))}</b><br class="Apple-interchange-newline">`)
  expect(await html(page)).toBe('<ul><li><p>Breakfast</p></li></ul><p>All rooms have a <strong>sea view</strong>.</p>')
})

test('paste converts inline emphasis and preserves deliberate link targets', async ({ page }) => {
  await setup(page)
  const result = await page.evaluate(() => {
    const editor = harness.current.editor
    return editor.options.editorProps.transformPastedHTML('<p class="foreign"><span style="font-weight:700;font-style:italic">Hello</span> <a href="/same" target="_self">same tab</a></p>')
  })
  expect(result).toContain('<strong>'); expect(result).toContain('<em>'); expect(result).toContain('target="_self"'); expect(result).not.toContain('foreign')
})

test('AI stays out of HTML until acceptance and supports discard and one-step undo', async ({ page }) => {
  await setup(page)
  const original = await html(page)
  await page.getByRole('button', { name: 'Write with AI', exact: true }).click(); await page.getByRole('button', { name: 'Generate suggestion', exact: true }).click()
  await page.evaluate(() => { const request = harness.current.sent.findLast(event => event.name === 'tiptap_ai_generate'); harness.current.emit('ai', { request_id: request.payload.request_id, text: 'A calmer introduction.' }) })
  await expect(page.getByRole('region', { name: 'AI suggestion' })).toBeVisible()
  expect(await html(page)).toBe(original)
  expect(await page.locator('.tiptap-text').inputValue()).toBe(original)
  await page.getByRole('button', { name: 'Accept', exact: true }).click()
  expect(await html(page)).toBe('<p>A calmer introduction.</p>')
  await command(page, 'undo'); expect(await html(page)).toBe(original)
})

test('an AI suggestion can be edited before it is accepted, and the edit is what goes in', async ({ page }) => {
  await setup(page)
  const original = await html(page)
  await page.getByRole('button', { name: 'Write with AI', exact: true }).click(); await page.getByRole('button', { name: 'Generate suggestion', exact: true }).click()
  await page.evaluate(() => { const request = harness.current.sent.findLast(event => event.name === 'tiptap_ai_generate'); harness.current.emit('ai', { request_id: request.payload.request_id, text: 'A calmer introduction.' }) })
  const suggestion = page.getByRole('region', { name: 'AI suggestion' }).getByRole('textbox', { name: 'Suggested text' })
  await expect(suggestion).toHaveValue('A calmer introduction.')
  await suggestion.fill('A calmer, edited introduction.')
  // Typing in the suggestion is not typing in the document
  expect(await html(page)).toBe(original)
  await page.getByRole('button', { name: 'Accept', exact: true }).click()
  expect(await html(page)).toBe('<p>A calmer, edited introduction.</p>')
})

test('an emptied AI suggestion cannot be accepted, and keeps the edit', async ({ page }) => {
  await setup(page)
  const original = await html(page)
  await page.getByRole('button', { name: 'Write with AI', exact: true }).click(); await page.getByRole('button', { name: 'Generate suggestion', exact: true }).click()
  await page.evaluate(() => { const request = harness.current.sent.findLast(event => event.name === 'tiptap_ai_generate'); harness.current.emit('ai', { request_id: request.payload.request_id, text: 'A calmer introduction.' }) })
  const suggestion = page.getByRole('region', { name: 'AI suggestion' })
  await suggestion.getByRole('textbox', { name: 'Suggested text' }).fill('')
  await expect(suggestion.getByRole('button', { name: 'Accept', exact: true })).toBeDisabled()
  await expect(suggestion.getByText('Could not generate a suggestion. Try again.')).toHaveCount(0)
  await suggestion.getByRole('textbox', { name: 'Suggested text' }).fill('Kept.')
  await suggestion.getByRole('button', { name: 'Accept', exact: true }).click()
  expect(await html(page)).toBe('<p>Kept.</p>')
  expect(original).not.toBe('<p>Kept.</p>')
})

test('AI ignores late replies and cannot overwrite text changed during generation', async ({ page }) => {
  await setup(page)
  await page.getByRole('button', { name: 'Write with AI', exact: true }).click(); await page.getByRole('button', { name: 'Generate suggestion' }).click()
  await command(page, 'insertContent', 'Changed ')
  await page.evaluate(() => { const request = harness.current.sent.findLast(event => event.name === 'tiptap_ai_generate'); harness.current.emit('ai', { request_id: request.payload.request_id, text: 'Stale suggestion' }) })
  await expect(page.getByRole('button', { name: 'Accept', exact: true })).toHaveCount(0)
  expect(await html(page)).toContain('Changed')
  await page.getByRole('button', { name: 'Discard', exact: true }).click()
  await expect(page.getByRole('region', { name: 'AI suggestion' })).toHaveCount(0)
})

test('expanded mode retains editor identity, content and undo history', async ({ page }) => {
  await setup(page)
  await command(page, 'insertContent', 'Edit ')
  await page.getByRole('button', { name: 'Expand editor', exact: true }).click()
  await expect(page.getByRole('dialog', { name: 'Introduction', exact: true })).toBeVisible()
  await page.keyboard.press('Escape')
  expect(await page.evaluate(() => harness.current.hook._editor === harness.current.editor && harness.current.editor.can().undo())).toBe(true)
  expect(await html(page)).toContain('Edit ')
})

test('link dialog applies to captured text, preserves marks and acknowledges success', async ({ page }) => {
  await setup(page, { content: '<p>Our <strong>rooms</strong> are ready.</p>' })
  await command(page, 'setTextSelection', { from: 5, to: 10 })
  await page.getByRole('button', { name: 'Link', exact: true }).click()
  await page.evaluate(() => {
    const current = harness.current
    const request = current.sent.find(event => event.name === 'tiptap_link_dialog').payload
    current.emit('set_link', { request_id: request.request_id, href: '/rooms', target: null, mark_type: 'link', link_text: 'rooms' })
  })
  expect(await html(page)).toContain('<strong>rooms</strong></a>')
  expect(await page.evaluate(() => harness.current.sent.at(-1).payload.applied)).toBe(true)
  await command(page, 'undo')
  expect(await html(page)).toBe('<p>Our <strong>rooms</strong> are ready.</p>')
})

test('canceled or stale link responses cannot replace newer words', async ({ page }) => {
  await setup(page, { content: '<p>Original words</p>' })
  await command(page, 'selectAll')
  await page.getByRole('button', { name: 'Link', exact: true }).click()
  await command(page, 'insertContent', 'New words')
  await page.evaluate(() => {
    const c = harness.current, request = c.sent.find(e => e.name === 'tiptap_link_dialog').payload
    c.emit('set_link', { request_id: request.request_id, href: '/old', link_text: 'Original words' })
  })
  expect(await html(page)).toBe('<p>New words</p>')
  expect(await page.evaluate(() => harness.current.sent.at(-1).payload.applied)).toBe(false)
})

test('module configuration preview updates tools while preserving legacy text and styles', async ({ page }) => {
  await setup(page, { extensions: 'p', content: '<p class="lede"><span class="old-style">Existing copy</span></p>' })
  await expect(page.getByRole('button', { name: 'Bold', exact: true })).toHaveCount(0)
  await page.evaluate(async () => {
    const c = harness.current
    c.hook.el.dataset.tiptapExtensions = 'p|bold|orderedList'
    c.hook.updated()
  })
  await expect(page.getByRole('button', { name: 'Bold', exact: true })).toBeVisible()
  expect(await html(page)).toContain('class="old-style"')
  expect(await html(page)).toContain('class="lede"')
  expect(await page.evaluate(() => harness.app.components.length)).toBe(1)
})

test('presence locks prevent keyboard edits and restore editability on release', async ({ page }) => {
  await setup(page)
  const before = await html(page)
  await page.evaluate(() => harness.current.hook.el.closest('.field-wrapper').classList.add('field-locked'))
  await expect(page.locator('.ProseMirror')).toHaveAttribute('contenteditable', 'false')
  await expect(page.getByRole('button', { name: 'Bold', exact: true })).toBeDisabled()
  expect(await html(page)).toBe(before)
  await page.evaluate(() => harness.current.hook.el.closest('.field-wrapper').classList.remove('field-locked'))
  await expect(page.locator('.ProseMirror')).toHaveAttribute('contenteditable', 'true')
})

test('color control reflects parsed RGB and resets without clearing the link', async ({ page }) => {
  await setup(page, { content: '<p><a href="/rooms"><span style="color: rgb(255, 0, 0)">Red rooms</span></a></p>' })
  await command(page, 'setTextSelection', 4)
  await page.getByRole('button', { name: 'More formatting' }).click()
  await expect(page.getByLabel('Text color', { exact: true })).toHaveValue('#ff0000')
  await page.getByRole('menuitem', { name: 'Reset color' }).click()
  expect(await html(page)).toContain('href="/rooms"')
})

test('AI can replace an inline passage and undo it without changing its neighbors', async ({ page }) => {
  await setup(page, { content: '<p>Before old wording after.</p>' })
  await command(page, 'setTextSelection', { from: 8, to: 19 })
  await page.getByRole('button', { name: 'Write with AI' }).click()
  await page.getByRole('button', { name: 'Generate suggestion' }).click()
  await page.evaluate(() => {
    const c = harness.current, request = c.sent.find(e => e.name === 'tiptap_ai_generate').payload
    c.emit('ai', { request_id: request.request_id, text: 'new wording' })
  })
  await page.getByRole('button', { name: 'Accept', exact: true }).click()
  expect(await html(page)).toBe('<p>Before new wording after.</p>')
  await command(page, 'undo')
  expect(await html(page)).toBe('<p>Before old wording after.</p>')
})

test('anchor paste cannot create a duplicate and foreign footnotes become visible text', async ({ page }) => {
  await setup(page, { content: '<p><span id="Getting-here" data-type="jump-anchor">First</span></p><p>Second</p>' })
  await command(page, 'focus', 'end')
  await page.evaluate(() => harness.current.editor.view.pasteHTML('<p><span id="Getting-here" data-type="jump-anchor">Copied</span><sup data-footnote-uid="foreign">1</sup></p>'))
  expect((await html(page)).match(/id="Getting-here"/g)).toHaveLength(1)
  expect(await html(page)).not.toContain('data-footnote-uid="foreign"')
  expect(await html(page)).toContain('[note]')
  await expect(page.getByRole('status')).toContainText('Unsupported content')
})

test('long-document editing keeps the HTML mirror current and records transaction costs', async ({ page }) => {
  await page.goto('/tiptap.html')
  await page.waitForFunction(() => !!window.harness)
  const timing = await page.evaluate(async () => {
    const content = Array.from({ length: 600 }, (_, i) => `<p>Paragraph ${i}. A considered place by the sea with room to slow down, read, and enjoy the changing light.</p>`).join('')
    const started = performance.now()
    await harness.create({ content, footnotes: false })
    await harness.activate()
    const mounted = performance.now() - started
    harness.current.editor.commands.focus('end')
    const samples = []
    for (let index = 0; index < 30; index++) {
      const start = performance.now()
      harness.current.editor.commands.insertContent('x')
      samples.push(performance.now() - start)
    }
    samples.sort((a, b) => a - b)
    return { mountedMs: Math.round(mounted), medianMs: samples[15], p95Ms: samples[28], htmlBytes: harness.current.input.value.length, mirrorCurrent: harness.current.input.value === harness.current.editor.getHTML() }
  })
  expect(timing.mirrorCurrent).toBe(true)
  expect(timing.p95Ms).toBeLessThan(500)
  console.log('Tiptap 600-paragraph benchmark:', JSON.stringify(timing))
})

test('keyboard menus preserve focus and Escape closes only the nested menu', async ({ page }) => {
  await setup(page, { extensions: 'p|h2|bold|list|orderedList', ai: false })
  const doc = page.locator('.ProseMirror')
  await doc.click(); await doc.press('Alt+F10')
  await expect(page.getByRole('button', { name: 'Paragraph and style' })).toBeFocused()
  await page.keyboard.press('Enter'); await page.keyboard.press('ArrowDown'); await page.keyboard.press('Enter')
  await expect(doc.locator('h2')).toHaveCount(1)
  await expect(doc).toBeFocused()
  await page.getByRole('button', { name: 'Expand editor' }).click()
  // toggleExpanded ends with editor.commands.focus(), which lands after the
  // click resolves. Focusing Done before that steals focus right back to the
  // document, and Tab then wraps from there instead of leaving the header.
  await expect(doc).toBeFocused()
  await page.getByRole('button', { name: 'Done', exact: true }).focus()
  await expect(page.getByRole('button', { name: 'Done', exact: true })).toBeFocused()
  await page.keyboard.press('Tab')
  await expect(page.getByRole('button', { name: 'Paragraph and style' })).toBeFocused()
  await page.getByRole('button', { name: 'List types' }).click()
  await page.keyboard.press('Escape')
  await expect(page.getByRole('button', { name: 'List types' })).toBeFocused()
  await expect(page.locator('.tiptap-editor-shell.expanded')).toHaveCount(1)
  await page.keyboard.press('Escape')
  await expect(page.locator('.tiptap-editor-shell.expanded')).toHaveCount(0)
  await expect(doc).toBeFocused()
})

test('many editors keep edits local and measure editing with neighboring instances', async ({ page }) => {
  await page.goto('/tiptap.html')
  await page.waitForFunction(() => !!window.harness)
  const timing = await page.evaluate(async () => {
    for (let index = 0; index < 20; index++) { await harness.create({ footnotes: false, ai: false }); await harness.activate() }
    const neighbors = harness.app.components.slice(0, -1)
    const before = neighbors.map(hook => hook._editor.getHTML())
    const samples = []
    for (let index = 0; index < 30; index++) {
      const start = performance.now()
      harness.current.editor.commands.insertContent('x')
      samples.push(performance.now() - start)
    }
    samples.sort((a, b) => a - b)
    return { medianMs: samples[15], p95Ms: samples[28], neighborsUnchanged: neighbors.every((hook, index) => hook._editor.getHTML() === before[index]), mirrorCurrent: harness.current.input.value === harness.current.editor.getHTML() }
  })
  expect(timing.neighborsUnchanged).toBe(true)
  expect(timing.mirrorCurrent).toBe(true)
  expect(timing.p95Ms).toBeLessThan(500)
  console.log('Tiptap 20-editor benchmark:', JSON.stringify(timing))
})
