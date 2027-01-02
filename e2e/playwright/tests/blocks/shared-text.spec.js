import { test, expect } from '../../test-support/setupAuth'
import { caretTo, entrySaved, getPreviewFrame, syncLV, putCaret, routeLiveSocket, dropConnection, restoreConnection, waitForPreviewDocument } from '../../utils'
import { replies } from '../../test-support/latency'
import { drag, quoteRows, editorOf, inputOf } from '../../test-support/richTextRows'
import { recordFormPatches } from '../../test-support/formPatches'

const flag = async (page, action) => {
  const response = await page.request.post('/e2e/collaborative-text/' + action)
  expect(response.ok(), await response.text()).toBeTruthy()
}

const create = async page => {
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill('Coastal gardens')
  await page.getByLabel('URI').fill('coastal-gardens')
  await page.getByRole('button', { name: 'Add block' }).last().click()
  await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
  await page.getByRole('button', { name: 'HEEx Parity', exact: true }).click()
  await syncLV(page)
  await page.getByTestId('split-dropdown-button').click()
  await page.getByRole('button', { name: /Save and continue editing/ }).click()
  await expect(page).toHaveURL(/\/update\//)
  await expect(page.locator('.entry-block')).toHaveCount(1)
  return new URL(page.url()).pathname
}

const open = async (page, url) => {
  await page.goto(url)
  await syncLV(page)
  await expect(page.locator('.brando-form[data-text-session]')).toBeVisible()
  await expect(page.locator('.entry-block')).toHaveCount(1)
}

const ready = async input => {
  await input.focus()
  await expect.poll(() => input.evaluate(el => !!el.brandoText?.binding)).toBe(true)
}

const holdBind = async other => {
  await other.locator('.brando-form > [data-push-source]').evaluate(el => {
    window.liveSocket.owner(el, view => {
      const hook = view.getHook(el)
      hook.handleEvent('b:text', () => { window.peerArrived = true })
      const push = hook.pushEventTo.bind(hook)
      hook.pushEventTo = (...args) => {
        if (args[1] === 'shared_text' && args[2].bind) {
          return new Promise(resolve => { window.sendBind = () => resolve(push(...args)) })
        }
        return push(...args)
      }
    })
  })
}

const title = page => page.getByLabel('Title', { exact: true })
const headline = page => page.locator('.entry-block').getByLabel('Headline', { exact: true })
const header = page => page.locator('.entry-block .header-block textarea')
const save = async page => {
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/(pages|projects\/projects)$/)
}

const project = async (page, introduction) => {
  const fixture = async (type, attributes) => {
    const schema = 'E2eProject.Projects.' + type
    const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
    expect(response.ok(), await response.text()).toBeTruthy()
    return response.json()
  }
  const client = await fixture('Client', { name: 'Havglimt', slug: 'havglimt', status: 'published', language: 'en' })
  const entry = await fixture('Project', { title: 'Coastal gardens', slug: 'coastal-gardens', introduction, client_id: client.id, status: 'draft', language: 'en' })
  return '/admin/projects/projects/update/' + entry.id
}

const restore = async (page, url, introduction) => {
  const response = await page.request.post('/e2e/collaborative-text/restore', {
    data: { id: url.split('/').at(-1), introduction },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  expect((await response.json()).introduction).toBe(introduction)
}

const storedProject = async (page, url) => {
  const response = await page.request.post('/e2e/collaborative-text/stored', { data: { id: url.split('/').at(-1) } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

const inlineClient = async page => {
  const attributes = {
    name: 'Garden trust', slug: 'garden-trust', status: 'draft', language: 'en',
    inline_rows: ['Walk', 'Swim'].map((title, sequence) => ({ title, sequence, status: 'published' })),
  }
  const response = await page.request.post('/__e2e/db/factory', { data: {
    schema: 'E2eProject.Projects.Client', creator_id: 1, fields: ['id'], attributes,
  } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return '/admin/projects/clients/update/' + (await response.json()).id
}

const pictures = async (page, field, name, testInfo) => {
  for (const [width, height] of [[1440, 900], [390, 844]]) {
    await page.setViewportSize({ width, height })
    await field.evaluate(el => el.scrollIntoView({ block: 'center', behavior: 'instant' }))
    await page.mouse.move(0, 0)
    await page.screenshot({ path: testInfo.outputPath(`${name}-${width}.png`) })
  }
  await page.setViewportSize({ width: 1440, height: 900 })
}

const intro = page => page.locator('[data-footnote-field="introduction"]')
const editor = page => intro(page).locator('.tiptap[contenteditable=true]')
test('disabled forms keep ordinary inputs without a text binding', async ({ page }) => {
  const events = []
  page.on('websocket', ws => ws.on('framesent', ({ payload }) => {
    if (typeof payload === 'string' && payload.includes('shared_text')) events.push(payload)
  }))
  await page.goto('/admin/pages/update/1')
  await syncLV(page)
  await title(page).focus()
  await expect(page.locator('[data-text-session]')).toHaveCount(0)
  expect(await title(page).evaluate(el => !!el.brandoText)).toBe(false)
  const response = await page.request.post('/e2e/collaborative-text/memory', { data: { id: 1 } })
  expect(await response.json()).toMatchObject({ document: false, snapshots: 0 })
  expect(events).toEqual([])
})

test.describe('Ordered entry fields', () => {
  test.afterEach(async ({ page }) => flag(page, 'off'))

  const createSet = async page => {
    const response = await page.request.post('/__e2e/db/factory', {
      data: { schema: 'Brando.Content.ModuleSet', attributes: { title: 'Coastal gardens' }, creator_id: 1, fields: ['id'] },
    })
    expect(response.ok(), await response.text()).toBeTruthy()
    return '/admin/config/content/module_sets/update/' + (await response.json()).id
  }

  const stored = async (page, url, entry = 'page') => {
    const id = url.split('/').at(-1)
    const response = await page.request.post('/e2e/collaborative-text/stored', { data: { id, entry } })
    expect(response.ok(), await response.text()).toBeTruthy()
    return response.json()
  }

  const openProject = async (page, url) => {
    const socket = await replies(page)
    await page.goto(url)
    await syncLV(page)
    return async () => {
      const saved = entrySaved(page)
      await page.keyboard.press('ControlOrMeta+s')
      await saved
      await syncLV(page)
    }
  }

  const openPlain = async (page, url) => {
    const saveHere = await openProject(page, url.replace('/update/', '/plain/'))
    const input = page.locator('input[name="project[introduction]"]')
    await expect(input).toBeEditable()
    return { input, saveHere }
  }

  test('saving a focused plain input keeps a newer literal stored elsewhere', async ({ page, secondUserPage: peer }) => {
    await flag(page, 'off')
    const url = await project(page, 'Stored')
    const a = await openPlain(page, url)
    const b = await openPlain(peer, url)
    await a.input.fill('Public')
    await expect(b.input).toHaveValue('Public')
    await a.input.blur()
    await a.saveHere()
    await b.input.focus()
    const literal = '<p onclick="example">Local text</p>'
    await restore(page, url, literal)
    await expect(a.input).toHaveValue(literal)
    await syncLV(peer)
    await expect(b.input).toBeFocused()
    await expect(b.input).toHaveValue('Public')
    await b.saveHere()
    expect((await storedProject(peer, url)).introduction).toBe(literal)
  })

  test('a matching restore before the input debounce cannot acknowledge newer typing', async ({ page }) => {
    await flag(page, 'off')
    const url = await project(page, '<p>A</p>')
    const socket = await replies(page)
    await page.clock.install()
    await page.goto(url)
    await syncLV(page)
    const rich = editor(page)
    const input = intro(page).locator('.tiptap-text')
    const submitted = () => input.evaluate(el => new FormData(el.form).get(el.name))
    await rich.focus()
    await page.evaluate(() => {
      window.replacements = []
      window.addEventListener('phx:b:tiptap:update', e => window.replacements.push(e.detail.html))
    })
    socket.hold()
    for (const html of ['<p>AB</p>', '<p>Other</p>']) {
      const frame = socket.received(message => message.includes('b:tiptap:update'))
      await restore(page, url, html)
      await frame
    }

    // Both restores predate this edit. Deliver them before the input can send it.
    await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
    const validated = socket.received(socket.replyTo('validate'))
    // Place the caret after the clock runs any pending focus handlers.
    await rich.press(caretTo.end)
    await page.keyboard.insertText('B')
    await expect(rich).toHaveText('AB')
    expect(await submitted()).toBe('<p>AB</p>')
    socket.release()
    await expect.poll(() => page.evaluate(() => window.replacements)).toEqual(['<p>AB</p>', '<p>Other</p>'])
    expect.soft(await rich.textContent()).toBe('AB')
    expect.soft(await submitted()).toBe('<p>AB</p>')
    await page.clock.resume()
    await validated
    await syncLV(page)
    expect.soft(await rich.textContent()).toBe('AB')
    expect.soft(await submitted()).toBe('<p>AB</p>')
    await save(page)
    expect((await storedProject(page, url)).introduction).toBe('<p>AB</p>')
  })

  for (const [phase, suffix] of [
    ['online', ''],
    ['interrupted', ', even after losing the validation reply'],
    ['offline', ', including typing recovered from offline'],
  ]) {
    test('a focused rich editor takes an immediate restore after a peer saves its typing' + suffix, async ({ page, secondUserPage: peer }) => {
      await flag(page, 'off')
      const url = await project(page, '<p>First</p>')
      // Online, keep the clock inside the typing window. Offline, let the debounce expire.
      if (phase === 'offline') await page.clock.install()
      else await page.clock.setFixedTime(new Date())
      const socket = await replies(page)
      await page.goto(url)
      await syncLV(page)
      const savePeer = await openProject(peer, url)
      const rich = editor(page)
      const submitted = () => intro(page).locator('.tiptap-text').evaluate(el => new FormData(el.form).get(el.name))
      const disconnect = async () => {
        await page.evaluate(() => window.liveSocket.disconnect())
        await expect(page.locator('.phx-connected').first()).toBeHidden()
      }
      if (phase === 'offline') await disconnect()
      await rich.focus()
      await putCaret(rich, caretTo.end)
      if (phase === 'interrupted') socket.hold()
      await page.keyboard.insertText(' e')
      await page.keyboard.insertText('dit')
      const other = intro(peer).locator('.tiptap-text')
      if (phase === 'interrupted') {
        // The peer has the edit. Rejoin without ever seeing the validation reply.
        await expect(other).toHaveValue('<p>First edit</p>')
        await disconnect()
        socket.release()
      }
      if (phase === 'offline') await page.clock.fastForward(3100)
      if (phase !== 'online') {
        await page.evaluate(() => window.liveSocket.connect())
        await syncLV(page)
        await rich.focus()
        await expect(rich).toHaveText('First edit')
      }
      await expect(other).toHaveValue('<p>First edit</p>')
      await savePeer()
      expect((await storedProject(peer, url)).introduction).toBe('<p>First edit</p>')
      await expect(rich).toBeFocused()

      // A restore to text typed on the way to the final value is no longer a stale echo.
      const restored = phase === 'offline' ? 'First e' : 'Restored'
      await restore(peer, url, `<p>${restored}</p>`)
      await expect(rich).toHaveText(restored)
      await expect(rich).toBeFocused()
      expect(await submitted()).toBe(`<p>${restored}</p>`)
      await putCaret(rich, caretTo.end)
      await page.keyboard.insertText('!')
      await save(page)
      expect((await storedProject(page, url)).introduction).toBe(`<p>${restored}!</p>`)
    })
  }

  for (const edited of [false, true]) {
    test(`an equivalent rich text replacement keeps the ${edited ? 'typed HTML' : 'incoming source'} through blur`, async ({ page }) => {
      await flag(page, 'off')
      const url = await project(page, edited ? 'A' : '<p>AB</p>')
      const socket = await replies(page)
      await page.clock.install()
      await page.goto(url)
      await syncLV(page)
      const rich = editor(page)
      const input = intro(page).locator('.tiptap-text')
      const submitted = () => input.evaluate(el => new FormData(el.form).get(el.name))
      await rich.focus()
      await putCaret(rich, caretTo.end)
      await page.evaluate(() => {
        window.replaced = new Promise(resolve => window.addEventListener('phx:b:tiptap:update', e => resolve(e.detail.html), { once: true }))
      })
      socket.hold()
      const replacement = socket.received(frame => frame.includes('b:tiptap:update'))
      await restore(page, url, 'AB')
      await replacement

      // Deliver the patch and its event before the input debounce can run.
      await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
      if (edited) await page.keyboard.insertText('B')
      await expect(rich).toHaveText('AB')
      await expect(input).toHaveValue('<p>AB</p>')
      socket.release()
      expect(await page.evaluate(() => window.replaced)).toBe('AB')
      const expected = edited ? '<p>AB</p>' : 'AB'
      expect.soft(await submitted()).toBe(expected)
      const committed = socket.sent(frame => frame.includes('commit_tiptap'))
      await rich.blur()
      await committed
      await page.clock.resume()
      await syncLV(page)
      expect.soft(await submitted()).toBe(expected)
      await save(page)
      expect((await storedProject(page, url)).introduction).toBe(expected)
    })
  }

  for (const scenario of ['plain', 'paragraph', 'replacement', 'correction']) {
    test(`the rich editor submits the source until typing, ${scenario}`, async ({ page, secondUserPage: peer }) => {
      await flag(page, 'off')
      // In the paragraph case the source changes without changing the document.
      const equivalent = scenario === 'paragraph'
      const url = await project(page, equivalent ? 'Public' : '<p>Stored</p>')
      const plain = await openPlain(page, url)
      const saveHere = await openProject(peer, url)
      const rich = intro(peer).locator('.tiptap')
      const submitted = () => intro(peer).locator('.tiptap-text').evaluate(el => new FormData(el.form).get(el.name))
      await expect(rich).toHaveText(equivalent ? 'Public' : 'Stored')
      let source = equivalent ? '<p>Public</p>' : 'Public'
      await plain.input.fill(source)
      await plain.input.blur()
      await expect(rich).toHaveText('Public')
      await expect.poll(submitted).toBe(source)
      await plain.saveHere()
      expect((await storedProject(page, url)).introduction).toBe(source)

      if (scenario === 'replacement' || scenario === 'correction') {
        source = '<p onclick="example">Local text</p>'
        await plain.input.focus()
        await expect(rich).toHaveAttribute('contenteditable', 'false')
        await restore(page, url, source)
        await expect(rich).toHaveText('Local text')
        await expect(rich.locator('[onclick]')).toHaveCount(0)
        expect(await submitted()).toBe(source)
      }

      if (scenario === 'correction') {
        await plain.input.blur()
        await expect(rich).toHaveAttribute('contenteditable', 'true')
        await rich.click()
        await putCaret(rich, caretTo.end)
        await peer.keyboard.insertText(' edited')
        await expect(rich).toHaveText('Local text edited')
        source = '<p>Local text edited</p>'
      }

      expect(await submitted()).toBe(source)
      await saveHere()
      expect((await storedProject(peer, url)).introduction).toBe(source)
    })
  }

  for (const mode of ['off', 'on']) {
    test(`Yjs ${mode} / a cleared URL follows the title until a peer edits it`, async ({ page, secondUserPage: peer }) => {
      await flag(page, mode)
      const url = await create(page)
      const uri = p => p.locator('#page_uri')
      const focus = input => mode === 'on' ? ready(input) : input.focus()
      await peer.goto(url)
      await syncLV(peer)
      await expect(uri(peer)).toHaveValue('coastal-gardens')
      await focus(uri(page))
      await uri(page).fill('')
      await uri(page).blur()
      await expect(uri(peer)).toHaveValue('')
      await focus(title(page))
      await title(page).fill('Bøker & turer')
      await expect(uri(peer)).toHaveValue('boker-and-turer')
      await expect(uri(page)).toHaveValue('boker-and-turer')
      await expect(title(page)).toBeFocused()
      await focus(uri(peer))
      await uri(peer).fill('manual-URL')
      await expect(uri(page)).toHaveValue('manual-URL')
      await title(page).fill('')
      await expect(title(peer)).toHaveValue('')
      await expect(uri(page)).toHaveValue('manual-URL')
      await peer.getByTestId('submit').click()
      const warning = peer.locator('dialog.admin-dialog')
      await expect(warning).toBeVisible()
      await expect(title(peer)).toHaveAttribute('aria-invalid', 'true')
      expect(await stored(peer, url)).toEqual({ title: 'Coastal gardens', uri: 'coastal-gardens' })
      await expect(warning).toContainText('emptied it')
      await warning.getByRole('button', { name: 'OK', exact: true }).click()
      await expect(title(peer)).toBeInViewport()
      await title(page).fill('New title')
      await expect(title(page)).toBeFocused()
      await expect(title(peer)).toHaveValue('New title')
      // It is for the one who emptied it to fill in
      await expect(title(peer)).not.toBeFocused()
      await expect(uri(page)).toHaveValue('manual-URL')
      await expect(uri(peer)).toHaveValue('manual-URL')
      await peer.getByTestId('submit').click()
      const redirect = peer.getByRole('dialog', { name: 'URL changed' })
      await redirect.getByRole('button', { name: 'Continue without redirect' }).click()
      await expect(peer).toHaveURL(/\/admin\/pages$/)
      expect(await stored(peer, url)).toEqual({ title: 'New title', uri: 'manual-URL' })
      await page.goto('/admin')
      await peer.goto(url)
      await syncLV(peer)
      await expect(title(peer)).toHaveValue('New title')
      await expect(uri(peer)).toHaveValue('manual-URL')
    })
  }

  for (const mode of ['off', 'on']) for (const entry of ['page', 'module_set']) {
    test(`${entry} / Yjs ${mode} / a peer saves a still-focused title`, async ({ page, secondUserPage: peer }) => {
      await flag(page, mode)
      const url = entry === 'page' ? await create(page) : await createSet(page)
      const id = url.split('/').at(-1)
      const visit = async p => {
        await p.goto(url)
        await syncLV(p)
        await expect(p.locator('form.main-form')).not.toHaveAttribute('data-closed')
        if (entry === 'page') await expect(p.locator('.entry-block')).toHaveCount(1)
      }
      await Promise.all([visit(page), visit(peer)])
      if (mode === 'on') await ready(title(page))
      const changed = 'A garden on the coast'
      await title(page).fill(changed)
      await expect(title(peer)).toHaveValue(changed)
      await expect(title(page)).toBeFocused()
      expect((await stored(page, url, entry)).title).toBe('Coastal gardens')
      await expect(peer.getByTestId('draft-status')).toHaveText(/has unsaved changes/)
      if (entry === 'page' && mode === 'off') {
        const memory = await page.request.post('/e2e/collaborative-text/memory', { data: { id } })
        expect(await memory.json()).toMatchObject({ document: false, snapshots: 0 })
      }

      await peer.getByTestId('submit').click()
      await expect(peer).toHaveURL(/\/(pages|module_sets)$/)
      expect((await stored(page, url, entry)).title).toBe(changed)
      await page.goto('/admin')
      await visit(peer)
      await expect(title(peer)).toHaveValue(changed)
      await expect(peer.getByTestId('draft-notice')).toBeHidden()
    })
  }
})

test.describe('Shared text', () => {
  test.setTimeout(90000)
  test.beforeEach(async ({ page }) => flag(page, 'on'))
  test.afterEach(async ({ page }) => flag(page, 'off'))

  test('the single preview button includes a title edited while its field connects', async ({ page }) => {
    const socket = await replies(page)
    expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
    await page.goto(await project(page, '<p>Through the garden</p>'))
    await syncLV(page)
    await page.locator('.brando-form[data-text-session]').evaluate(async el => { await el.brandoSession.ready })
    const order = []
    const opening = socket.sent(message => {
      const [, , , type, frame] = JSON.parse(message)
      if (type !== 'event') return false
      if (frame.event === 'shared_text' && frame.value.bind) order.push('bind')
      if (frame.event === 'shared_text' && frame.value.update) order.push('update')
      if (frame.event === 'open_live_preview') order.push('preview')
      return frame.event === 'open_live_preview'
    })
    socket.hold()
    await title(page).fill('New project title')
    expect(await title(page).evaluate(el => el.brandoText?.changed && !el.brandoText.binding)).toBe(true)
    const first = waitForPreviewDocument(page)
    await page.getByRole('button', { name: 'Direkte forhåndsvisning', exact: true }).click()
    socket.release()
    await opening
    expect(order).toEqual(['bind', 'update', 'preview'])
    const heading = await page.evaluate(html =>
      new DOMParser().parseFromString(html, 'text/html').querySelector('.project-header h2')?.textContent.trim(), await first)
    expect(heading).toBe('New project title')
    await expect(getPreviewFrame(page).locator('.project-header h2')).toHaveText('New project title')
  })

  test('simultaneous entry edits, undo, block inputs and an immediate save by the peer', async ({ page, secondUserPage: other }, testInfo) => {
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    await Promise.all([ready(title(page)), ready(title(other))])
    await title(page).press(caretTo.lineStart)
    await title(other).press(caretTo.lineEnd)
    await Promise.all([page.keyboard.insertText('Our '), other.keyboard.insertText(' 🌱')])
    for (const user of [page, other]) await expect(title(user)).toHaveValue('Our Coastal gardens 🌱')
    await pictures(page, title(page), 'title', testInfo)
    await title(page).press('ControlOrMeta+z')
    await expect(title(other)).toHaveValue('Coastal gardens 🌱')
    await Promise.all([ready(header(page)), ready(header(other))])
    await header(page).fill('An island')
    await expect(header(other)).toHaveValue('An island')
    await header(page).press(caretTo.lineStart)
    await header(other).press(caretTo.lineEnd)
    await Promise.all([page.keyboard.insertText('Visit '), other.keyboard.insertText(' garden')])
    for (const user of [page, other]) await expect(header(user)).toHaveValue('Visit An island garden')
    await ready(headline(page))
    await headline(page).fill('Summer by the sea')
    await save(other)
    await page.goto('/admin')
    await open(page, url)
    await expect(title(page)).toHaveValue('Coastal gardens 🌱')
    await expect(header(page)).toHaveValue('Visit An island garden')
    await expect(headline(page)).toHaveValue('Summer by the sea')
  })

  test('an editor awaiting the shared text module joins the replacement session after reconnect', async ({ page }) => {
    const url = await project(page, '<p>Through the garden</p>')
    await routeLiveSocket(page)
    const { promise, resolve } = Promise.withResolvers()
    const requested = page.waitForRequest('**/__sharedText-*.js')
    await page.route('**/__sharedText-*.js', async route => {
      await promise
      await route.continue()
    }, { times: 1 })
    await page.goto(url, { waitUntil: 'domcontentloaded' })
    await requested
    await syncLV(page)
    const input = intro(page).locator('.tiptap-text')
    await expect.poll(() => input.evaluate(el => !!el.brandoText)).toBe(true)
    await input.evaluate(el => { window.firstInput = el; window.firstBinding = el.brandoText })
    await dropConnection(page)
    await restoreConnection(page)
    resolve()
    await expect.poll(() => input.evaluate(el => el === window.firstInput &&
      el.brandoText !== window.firstBinding && !!el.brandoText?.binding)).toBe(true)
    await expect(editor(page)).toHaveText('Through the garden')
    await putCaret(editor(page), caretTo.end)
    await page.keyboard.insertText(' by the sea')
    await save(page)
    await page.goto(url)
    await expect(editor(page)).toHaveText('Through the garden by the sea')
  })

  test('rich text and carets follow concurrent edits, marks and undo', async ({ page, secondUserPage: other }, testInfo) => {
    const url = await project(page, '<p>Walk through the gardens and down to the sea.</p>')
    await Promise.all([page.goto(url), other.goto(url)])
    for (const user of [page, other]) {
      await expect(editor(user)).toHaveText('Walk through the gardens and down to the sea.')
      await expect.poll(() => intro(user).locator('.tiptap-text').evaluate(el => !!el.brandoText?.binding)).toBe(true)
    }
    await putCaret(editor(page), caretTo.start)
    await putCaret(editor(other), caretTo.end)
    await Promise.all([page.keyboard.insertText('🌿 '), other.keyboard.insertText(' Stay for sunset.')])
    const text = '🌿 Walk through the gardens and down to the sea. Stay for sunset.'
    for (const user of [page, other]) {
      await expect(editor(user)).toContainText('Stay for sunset.')
      await expect(editor(user)).toContainText('🌿')
    }
    await expect(editor(page).locator('.collaboration-carets__caret')).toBeVisible()
    await putCaret(editor(other), caretTo.end)
    await other.keyboard.press('ArrowLeft')
    for (let i = 0; i < 6; i++) await other.keyboard.press('Shift+ArrowLeft')
    expect(await other.evaluate(() => getSelection().toString())).toBe('sunset')
    // The browser updates the selection before ProseMirror receives
    // selectionchange. Bold acts on the range in the editor state.
    await expect.poll(() => editor(other).evaluate(el => {
      const { doc, selection } = el.editor.state
      return doc.textBetween(selection.from, selection.to)
    })).toBe('sunset')
    await other.keyboard.press('ControlOrMeta+b')
    await expect(editor(page).locator('strong')).toContainText('sunset')
    await other.keyboard.press(caretTo.start)
    await other.keyboard.press('ControlOrMeta+ArrowRight')
    await pictures(page, editor(page), 'rich', testInfo)
    await editor(page).press('ControlOrMeta+z')
    await expect(editor(other)).not.toContainText('🌿')
    await editor(page).press('ControlOrMeta+Shift+z')
    await expect(editor(other)).toContainText('🌿')
    await save(other)
    await page.goto('/admin')
    await page.goto(url)
    await expect(editor(page)).toHaveText(text)
    await expect(editor(page).locator('strong')).toContainText('sunset')
  })

  test('lazy block fragments merge and survive a peer save', async ({ page, secondUserPage: other }) => {
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    const field = user => user.locator('[data-tiptap-type="block"]').first()
    const body = user => field(user).locator('.tiptap[contenteditable=true]')
    for (const user of [page, other]) {
      await field(user).locator('.tiptap-activate').click()
      await expect(body(user)).toContainText('HEEx body')
      await expect.poll(() => field(user).locator('.tiptap-text').evaluate(el => !!el.brandoText?.binding)).toBe(true)
    }
    await putCaret(body(page), caretTo.start)
    await putCaret(body(other), caretTo.end)
    await Promise.all([page.keyboard.insertText('Our '), other.keyboard.insertText(' 🌱')])
    for (const user of [page, other]) await expect(field(user).locator('.tiptap-text')).toHaveValue('<p>Our HEEx body 🌱</p>')
    await save(other)
    await page.goto('/admin')
    await open(page, url)
    await expect(field(page).locator('.tiptap-text')).toHaveValue('<p>Our HEEx body 🌱</p>')
  })

  test('two identically named child inputs keep their own text through a save', async ({ page, secondUserPage: other }) => {
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await title(page).fill('Our team')
    await page.getByLabel('URI').fill('our-team')
    await page.getByRole('button', { name: 'Add block' }).last().click()
    await page.getByRole('button', { name: 'COPY PASTE TEST' }).click()
    await page.getByRole('button', { name: 'Team Section' }).click()
    const row = page.locator('[data-module-multi="true"]')
    const names = user => user.locator('.block-children .block-vars').getByLabel('Name', { exact: true })
    for (const count of [1, 2]) {
      await row.locator('.block-plus').last().click()
      await page.getByRole('button', { name: 'COPY PASTE TEST' }).click()
      await page.getByRole('button', { name: /^Team Member/ }).click()
      await expect(names(page)).toHaveCount(count)
    }
    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: /Save and continue editing/ }).click()
    await expect(page).toHaveURL(/\/update\//)
    const url = new URL(page.url()).pathname
    await Promise.all([page.goto(url), other.goto(url)])
    await Promise.all([ready(names(page).first()), ready(names(other).first())])
    // Editing the parent must leave both of its children's controls alone.
    const menu = row.locator('.block-action-dropdown').first()
    await menu.getByRole('button', { name: 'More actions' }).click()
    await menu.getByRole('button', { name: 'Configure', exact: true }).click()
    const description = page.getByLabel('Block description', { exact: true })
    await expect(description).toBeVisible()
    const parent = other.locator('.entry-block form[phx-change="validate_block"]').first()
    const received = parent.locator('input[name$="[description]"]')
    const finishParent = await recordFormPatches(other, received)
    await description.fill('Editorial staff')
    await expect(received).toHaveValue('Editorial staff')
    expect(await finishParent()).toMatchObject({ patches: 1, otherBlockInputs: [], remounts: [{ own_form: true }] })
    await expect(names(other).first()).toBeFocused()
    await description.press('Escape')
    await ready(names(page).first())
    const finish = await recordFormPatches(other, names(other).first())
    await names(page).first().fill('Bente')
    await expect(names(other).first()).toHaveValue('Bente')
    expect(await finish()).toMatchObject({ patches: 1, unrelated: [] })
    await names(other).first().press(caretTo.lineEnd)
    await other.keyboard.insertText(' Hansen')
    await ready(names(page).last())
    await names(page).last().fill('Jakob')
    await save(other)
    await page.goto('/admin')
    await page.goto(url)
    await expect(page.locator('.entry-block input[name$="[description]"]').first()).toHaveValue('Editorial staff')
    await expect(names(page).first()).toHaveValue('Bente Hansen')
    await expect(names(page).last()).toHaveValue('Jakob')
  })

  test('subform rows merge by row key and preserve their siblings', async ({ page, secondUserPage: other }) => {
    const url = await inlineClient(page)
    const rows = user => user.locator('input[name^="client[inline_rows]"][name$="[title]"]')
    const visit = async user => {
      await user.goto(url)
      await syncLV(user)
      await user.getByRole('button', { name: 'Inline fields' }).click()
      await expect(rows(user)).toHaveCount(2)
    }
    await Promise.all([visit(page), visit(other)])
    await Promise.all([ready(rows(page).last()), ready(rows(other).last())])
    await rows(page).last().press(caretTo.lineStart)
    await rows(other).last().press(caretTo.lineEnd)
    await Promise.all([page.keyboard.insertText('A '), other.keyboard.insertText(' at sea')])
    await expect(rows(other).last()).toHaveValue('A Swim at sea')
    await other.getByTestId('submit').click()
    await expect(other).toHaveURL(/\/admin\/projects\/clients$/)
    await page.goto('/admin')
    await visit(page)
    await expect(rows(page).first()).toHaveValue('Walk')
    await expect(rows(page).last()).toHaveValue('A Swim at sea')
  })

  test('a focused price keeps its binding through the first save, blur and rebind', async ({ page, secondUserPage: other }) => {
    const response = await page.request.post('/__e2e/db/factory', {
      data: {
        schema: 'E2eProject.Prices.PriceCategory', creator_id: 1, fields: ['id'],
        attributes: { title: 'Garden visits', status: 'published', prices: [{ title: 'Adult', price: '120' }] },
      },
    })
    expect(response.ok(), await response.text()).toBe(true)
    const url = '/admin/prices/price_categories/update/' + (await response.json()).id
    const row = user => user.locator('.summary-entry').nth(1)
    const price = user => row(user).locator('input[name$="[price]"]')
    const name = user => row(user).locator('input[name$="[title]"]')
    for (const user of [page, other]) {
      await user.goto(url)
      await syncLV(user)
    }
    await page.getByRole('button', { name: 'Add row', exact: true }).click()
    await ready(name(page))
    await name(page).fill('Child')
    await expect(name(other)).toHaveValue('Child')
    await ready(price(other))
    const root = await price(other).evaluate(el => el.brandoText.name)
    await price(other).fill('5')
    await expect(price(page)).toHaveValue('5')
    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/prices\/price_categories$/)
    await expect(price(other)).toBeFocused()
    await other.keyboard.type('0')
    await price(other).blur()
    await expect(row(other)).toHaveAttribute('data-row-key', /^id-/)
    await expect(price(other)).toHaveValue('50')
    await row(other).getByRole('button', { name: 'Edit', exact: true }).click()
    await price(other).click()
    await ready(price(other))
    expect(await price(other).evaluate(el => el.brandoText.name)).toBe(root)
    await other.getByTestId('submit').click()
    await expect(other).toHaveURL(/\/admin\/prices\/price_categories$/)
    await flag(page, 'off')
    await page.goto(url)
    await syncLV(page)
    await expect(name(page)).toHaveValue('Child')
    await expect(price(page)).toHaveValue('50')
  })

  // The row was added under a key of its own, and goes by its id from then on
  test('a colleague’s first save of a row leaves the caret and a composition in its rich text', async ({ page, secondUserPage: other }) => {
    const response = await page.request.post('/__e2e/db/factory', {
      data: {
        schema: 'E2eProject.SyncTest.Article', creator_id: 1, fields: ['id'],
        attributes: { title: 'Quotes', slug: 'quotes', language: 'en', status: 'published', quotes: [{ text: '<p>First</p>' }] },
      },
    })
    expect(response.ok(), await response.text()).toBe(true)
    const url = '/admin/sync_test/articles/update/' + (await response.json()).id
    for (const user of [page, other]) {
      await user.goto(url)
      await syncLV(user)
    }
    await page.locator('#article_quotes-table .add-entry-button').click()
    const row = quoteRows(other).nth(1)
    await expect(row).toHaveAttribute('data-row-key', /^new-/)
    await editorOf(row).click()
    await expect.poll(() => inputOf(row).evaluate(el => !!el.brandoText?.binding)).toBe(true)
    await other.keyboard.type('Second')
    await expect(inputOf(quoteRows(page).nth(1))).toHaveValue('<p>Second</p>')
    for (let i = 0; i < 3; i++) await other.keyboard.press('ArrowLeft')
    const editor = await editorOf(row).elementHandle()
    const ime = await other.context().newCDPSession(other)
    await ime.send('Input.imeSetComposition', { text: 'ご', selectionStart: 1, selectionEnd: 1 })
    await expect(editorOf(row)).toHaveText('Secごond')

    await page.getByTestId('submit').click()
    await expect(page).toHaveURL(/\/admin\/sync_test\/articles$/)
    await expect(row).toHaveAttribute('data-row-key', /^id-/)
    await syncLV(other)
    await ime.send('Input.insertText', { text: '語' })
    await other.keyboard.type('!')
    await expect(editorOf(row)).toHaveText('Sec語!ond')
    expect(await editor.evaluate(el => el === document.activeElement)).toBe(true)

    await other.getByTestId('submit').click()
    await expect(other).toHaveURL(/\/admin\/sync_test\/articles$/)
    await page.goto(url)
    await syncLV(page)
    await expect(inputOf(quoteRows(page).nth(1))).toHaveValue('<p>Sec語!ond</p>')
  })

  test('a working copy replaces the bound title and block editor before saving', async ({ page }) => {
    const url = await create(page)
    await open(page, url)
    const field = page.locator('[data-tiptap-type="block"]').first()
    await ready(title(page))
    await title(page).fill('Restored garden')
    const history = page.getByRole('button', { name: 'History', exact: true })
    const drawer = page.locator('[id$="-revisions-drawer"]')
    await history.click()
    await drawer.getByRole('tab', { name: /Revisions/ }).click()
    await drawer.getByRole('button', { name: 'Store current editor state' }).click()
    await expect(drawer.locator('#preview-revision-1')).toBeVisible()
    await drawer.getByRole('button', { name: 'Close' }).click()
    await field.locator('.tiptap-activate').click()
    await putCaret(field.locator('.ProseMirror'), caretTo.end)
    await page.keyboard.insertText(' discarded')
    await expect(field.locator('.tiptap-text')).toHaveValue('<p>HEEx body discarded</p>')
    await ready(title(page))
    await title(page).fill('Discard this')
    await history.click()
    await drawer.getByRole('tab', { name: /Revisions/ }).click()
    await expect.poll(() => title(page).evaluate(el => el.brandoText?.doc?.getText(el.brandoText.name).toString())).toBe('Discard this')
    await drawer.locator('#preview-revision-1').click()
    await page.getByRole('button', { name: 'Open working copy' }).click()
    await expect(page.getByTestId('working-copy-notice')).toBeVisible()
    await expect(page.locator('[data-text-session]')).toHaveCount(0)
    await expect(drawer).toBeHidden()
    await expect(title(page)).toHaveValue('Restored garden')
    await expect(field.locator('.tiptap-text')).toHaveValue('<p>HEEx body</p>')
    await save(page)
    await expect(page.getByTestId('working-copy-notice')).toHaveCount(0)
    await open(page, url)
    await expect(title(page)).toHaveValue('Restored garden')
    await expect(field.locator('.tiptap-text')).toHaveValue('<p>HEEx body</p>')
  })

  test('resetting one variable keeps the peer’s unrelated work and persists the default', async ({ page, secondUserPage: other }) => {
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    const original = await headline(page).inputValue()
    await ready(headline(page))
    await headline(page).fill('Discard this')
    await expect(headline(other)).toHaveValue('Discard this')
    await ready(header(other))
    await header(other).fill('Keep this')
    await expect(header(page)).toHaveValue('Keep this')
    await headline(page).evaluate(el => {
      window.liveSocket.owner(el, view => {
        const hook = view.getHook(el.closest('.brando-form'))
        hook.pushEventTo(el.form.getAttribute('phx-target'), 'reset_var', { id: 'headline' })
      })
    })
    await expect(headline(other)).toHaveValue(original)
    await expect(headline(page)).toHaveValue(original)
    await ready(headline(page))
    await expect(headline(page)).toHaveValue(original)
    await page.locator('.block-vars .boolean-control .slider').click()
    await expect(other.locator('.block-vars input[type="checkbox"][name$="[value_boolean]"]')).not.toBeChecked()
    await save(page)
    await open(page, url)
    await expect(headline(page)).toHaveValue(original)
    await expect(header(page)).toHaveValue('Keep this')
    await expect(page.locator('.block-vars input[type="checkbox"][name$="[value_boolean]"]')).not.toBeChecked()
  })

  test('resetting a bound rich reference discards the old document', async ({ page, secondUserPage: other }) => {
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    const field = user => user.locator('[data-tiptap-type="block"]').first()
    for (const user of [page, other]) {
      await field(user).locator('.tiptap-activate').click()
      await expect(field(user).locator('.tiptap[contenteditable=true]')).toBeFocused()
    }
    await putCaret(field(other).locator('.ProseMirror'), caretTo.end)
    await other.keyboard.insertText(' discarded')
    await expect(field(page).locator('.tiptap-text')).toHaveValue('<p>HEEx body discarded</p>')
    // The reset comes to a page that waits for nothing
    await expect(other.locator('.draft-pending')).toHaveCount(0)
    await field(page).locator('.tiptap-text').evaluate(el => {
      window.liveSocket.owner(el, view => {
        view.getHook(el.closest('.brando-form')).pushEventTo(el.form.getAttribute('phx-target'), 'reset_ref', { id: 'body' })
      })
    })
    for (const user of [page, other]) await expect(field(user).locator('.tiptap-text')).toHaveValue('<p>HEEx body</p>')
    await save(other)
    await open(other, url)
    await expect(field(other).locator('.tiptap-text')).toHaveValue('<p>HEEx body</p>')
  })

  test('a replacement typed before bind keeps a concurrent prefix', async ({ page, secondUserPage: other }) => {
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    await ready(title(page))
    await title(page).fill('abc')
    await expect(title(other)).toHaveValue('abc')
    // Hold only the outbound bind. The peer's insert must be in its reply.
    await holdBind(other)
    await title(other).press('ControlOrMeta+a')
    await other.keyboard.type('q')
    await title(page).press(caretTo.lineStart)
    await page.keyboard.type('Z')
    await other.waitForFunction(() => window.peerArrived)
    await other.evaluate(() => { window.sendBind() })
    await expect(title(page)).toHaveValue('Zq')
    await save(other)
    await open(other, url)
    await expect(title(other)).toHaveValue('Zq')
  })

  for (const first of [true, false]) {
    test('opposite deletions during bind with redelivery, waiting editor deletes ' + (first ? 'first' : 'last'), async ({ page, secondUserPage: other }) => {
      const url = await create(page)
      await Promise.all([open(page, url), open(other, url)])
      await ready(title(page))
      await title(page).fill('aaaa')
      await expect(title(other)).toHaveValue('aaaa')
      await holdBind(other)
      const remove = async (user, atStart) => {
        await title(user).press(atStart ? caretTo.lineStart : caretTo.lineEnd)
        await user.keyboard.press(atStart ? 'Delete' : 'Backspace')
        await expect(title(user)).toHaveValue('aaa')
      }
      await remove(other, first)
      // Both copies must reach the session before the waiting editor binds.
      await page.locator('.brando-form > [data-push-source]').evaluate(el => {
        window.liveSocket.owner(el, view => {
          const hook = view.getHook(el)
          const push = hook.pushEventTo.bind(hook)
          hook.pushEventTo = (target, event, payload, reply) => {
            const result = push(target, event, payload, reply)
            if (event === 'shared_text' && payload.update) {
              hook.pushEventTo = push
              push(target, event, payload, ack => { window.redelivered = ack.ok })
            }
            return result
          }
        })
      })
      await remove(page, !first)
      await page.waitForFunction(() => window.redelivered)
      await other.waitForFunction(() => window.peerArrived)
      await other.evaluate(() => { window.sendBind() })
      await expect(title(page)).toHaveValue('aa')
      await expect(title(other)).toHaveValue('aa')
      await title(other).press('ControlOrMeta+z')
      await expect(title(page)).toHaveValue('aaa')
      await title(other).press('ControlOrMeta+Shift+z')
      await expect(title(page)).toHaveValue('aa')
      await save(other)
      await flag(page, 'off')
      await other.goto(url)
      await syncLV(other)
      await expect(title(other)).toHaveValue('aa')
    })
  }

  for (const action of ['remove', 'move']) {
    test('reused subform inputs follow the row after a peer ' + action, async ({ page, secondUserPage: other }) => {
      const url = await inlineClient(page)
      const rows = user => user.locator('[id$="inline_rows-sortable"] > .subform-entry')
      const first = user => rows(user).first().locator('input[name$="[title]"]')
      const visit = async user => {
        await user.goto(url)
        await syncLV(user)
        await user.getByRole('button', { name: 'Inline fields' }).click()
      }
      await Promise.all([visit(page), visit(other)])
      await ready(first(other))
      await first(other).blur()
      if (action === 'move') await drag(page, rows, 1, 0)
      else {
        await rows(page).first().hover()
        await rows(page).first().getByRole('button', { name: 'Remove entry' }).click()
      }
      await expect(first(page)).toHaveValue('Swim')
      await page.getByTestId('submit').click()
      await expect(page).toHaveURL(/\/admin\/projects\/clients$/)
      await expect(first(other)).toHaveValue('Swim')
      await ready(first(other))
      await first(other).press(caretTo.lineEnd)
      await other.keyboard.type('!')
      await other.getByTestId('submit').click()
      await expect(other).toHaveURL(/\/admin\/projects\/clients$/)
      await visit(page)
      await expect(first(page)).toHaveValue('Swim!')
      await expect(rows(page)).toHaveCount(action === 'move' ? 2 : 1)
      if (action === 'move') await expect(rows(page).last().locator('input[name$="[title]"]')).toHaveValue('Walk')
    })
  }

  test('offline typing survives as a recovery copy while the peer keeps editing', async ({ page, secondUserPage: other }) => {
    await routeLiveSocket(page)
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    await ready(title(page))
    await title(page).fill('Online')
    await expect(title(other)).toHaveValue('Online')
    await dropConnection(page)
    await title(page).fill('Offline garden')
    await title(page).blur()
    await ready(title(other))
    await title(other).fill('Peer garden')
    await restoreConnection(page)
    await expect.poll(async () => {
      const response = await page.request.post('/e2e/drafts/media-state', {
        data: { schema: 'page', entry_id: url.split('/').at(-1) },
      })
      expect(response.ok()).toBeTruthy()
      return (await response.json()).drafts.flatMap(draft => draft.edits.map(edit => edit.value.title))
    }, { timeout: 12000 }).toContain('Offline garden')
    await expect(title(other)).toHaveValue('Peer garden')
    await save(other)
    await open(other, url)
    await expect(title(other)).toHaveValue('Peer garden')
  })

  test('a focused table cell follows its own row and a removed cell stays gone', async ({ page, secondUserPage: other }) => {
    const rows = user => user.locator('.table-rows .table-row')
    const names = user => rows(user).getByRole('textbox', { name: 'Name' })
    await page.goto('/admin/pages/create')
    await syncLV(page)
    await title(page).fill('Table with people')
    await page.getByLabel('URI').fill('table-with-people')
    await page.getByRole('button', { name: 'Add block' }).last().click()
    await page.getByRole('button', { name: 'TABLES' }).click()
    await page.getByRole('button', { name: 'Person List' }).click()
    for (const name of ['Alice', 'Bob', 'Cam']) {
      await page.getByTestId('add-table-row').click()
      await expect(names(page)).toHaveCount(['Alice', 'Bob', 'Cam'].indexOf(name) + 1)
      await names(page).last().fill(name)
      await names(page).last().blur()
      await syncLV(page)
    }
    await page.getByTestId('split-dropdown-button').click()
    await page.getByRole('button', { name: /Save and continue editing/ }).click()
    await expect(page).toHaveURL(/\/update\//)
    const url = new URL(page.url()).pathname
    await Promise.all([open(page, url), open(other, url)])
    await ready(names(other).first())
    await names(other).first().press(caretTo.lineEnd)
    await other.keyboard.type('!')
    await expect(names(page).first()).toHaveValue('Alice!')
    // Change the sort inputs in the order the sortable hook submits them.
    await rows(page).first().evaluate(row => {
      const next = row.nextElementSibling
      row.before(next)
      next.querySelector('[name$="[sort_table_row_ids][]"]').dispatchEvent(new Event('change', { bubbles: true }))
    })
    await expect(names(page).first()).toHaveValue('Bob')
    await expect(names(other).first()).toHaveValue('Bob')
    await expect(names(other).nth(1)).toHaveValue('Alice!')
    await names(other).first().blur()
    await rows(page).nth(1).getByRole('button', { name: 'Remove row' }).click()
    await expect(rows(other)).toHaveCount(2)
    await expect(names(other).last()).toHaveValue('Cam')
    await save(other)
    await open(other, url)
    await expect(names(other)).toHaveCount(2)
    await expect(names(other).first()).toHaveValue('Bob')
    await expect(names(other).last()).toHaveValue('Cam')
  })

  test('an edit in the second paragraph saves a single styled link around mixed marks', async ({ page }) => {
    const first = '<p><a class="action-button" href="/x">Read <strong>this</strong> now</a></p>'
    const url = await project(page, first + '\n<p>End</p>')
    await page.goto(url)
    await expect(editor(page)).toContainText('End')
    await putCaret(editor(page), caretTo.end)
    await page.keyboard.type('!')
    await save(page)
    await flag(page, 'off')
    await page.goto(url)
    await syncLV(page)
    const saved = intro(page).locator('.tiptap-text')
    await expect(saved).toHaveValue(first + '<p>End!</p>')
    await expect(editor(page).locator('a.action-button')).toHaveCount(1)
  })

  test('a note crossing a button leaves one button after editing another paragraph and reloading', async ({ page }) => {
    const note = '<span data-brando-note="42">'
    const first = '<p><a class="action-button" href="/x">Read ' + note + 'this</span></a>' + note + ' and <strong>that</strong></span></p>'
    const url = await project(page, first + '<p>End</p>')
    await page.goto(url)
    await expect(editor(page)).toContainText('End')
    await putCaret(editor(page), caretTo.end)
    await page.keyboard.type('!')
    await save(page)
    await flag(page, 'off')
    await page.goto(url)
    await syncLV(page)
    await expect(intro(page).locator('.tiptap-text')).toHaveValue(first + '<p>End!</p>')
    await expect(editor(page).locator('a.action-button')).toHaveCount(1)
  })

  for (const outer of ['link', 'jump anchor']) {
    test('editing another paragraph preserves a nested ' + outer, async ({ page }) => {
      const link = text => '<a class="action-button" href="/x">' + text + '</a>'
      const anchor = text => '<span data-type="jump-anchor" id="jump">' + text + '</span>'
      const first = '<p>' + (outer === 'link' ? link('Read ' + anchor('this') + ' now') : anchor('Read ' + link('this') + ' now')) + '</p>'
      const url = await project(page, first + '<p>End</p>')
      await page.goto(url)
      await expect(editor(page)).toContainText('End')
      await expect(editor(page).locator('a.action-button')).toHaveCount(1)
      await expect(editor(page).locator('[data-type="jump-anchor"]')).toHaveCount(1)
      await putCaret(editor(page), caretTo.end)
      await page.keyboard.type('!')
      await save(page)
      await flag(page, 'off')
      await page.goto(url)
      await syncLV(page)
      await expect(intro(page).locator('.tiptap-text')).toHaveValue(first + '<p>End!</p>')
    })
  }

  test('offline block and rich typing stays recoverable beside a focused title', async ({ page, secondUserPage: other }) => {
    await routeLiveSocket(page)
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    const field = user => user.locator('[data-tiptap-type="block"]').first()
    const body = user => field(user).locator('.ProseMirror')
    for (const user of [page, other]) await field(user).locator('.tiptap-activate').click()
    await putCaret(body(page), caretTo.end)
    await page.keyboard.insertText(' online')
    await expect(body(other)).toContainText('online')
    await ready(headline(page))
    await headline(page).fill('Online heading')
    await expect(headline(other)).toHaveValue('Online heading')
    await ready(title(page))
    await title(page).fill('Online title')
    await expect(title(other)).toHaveValue('Online title')
    await dropConnection(page)
    await headline(page).fill('Offline heading')
    await putCaret(body(page), caretTo.end)
    await page.keyboard.insertText(' offline')
    await expect(field(page).locator('.tiptap-text')).toHaveValue(/online offline/)
    await title(page).fill('Offline title')
    await putCaret(body(other), caretTo.end)
    await other.keyboard.insertText(' peer')
    await restoreConnection(page)
    await expect.poll(async () => {
      const response = await page.request.post('/e2e/drafts/media-state', {
        data: { schema: 'page', entry_id: url.split('/').at(-1) },
      })
      expect(response.ok()).toBeTruthy()
      const drafts = JSON.stringify((await response.json()).drafts)
      return ['Offline title', 'Offline heading', 'online offline'].every(text => drafts.includes(text))
    }, { timeout: 12000 }).toBe(true)
    await expect(body(other)).toContainText('online peer')
    await expect.poll(() => field(page).locator('.tiptap-text').evaluate(el => !!el.brandoText?.binding)).toBe(true)
    await expect(body(page)).toContainText('online peer')
    await putCaret(body(page), caretTo.end)
    await page.keyboard.insertText(' again')
    await expect(body(other)).toContainText('online peer again')
    await save(other)
    await open(other, url)
    await expect(field(other).locator('.tiptap-text')).toHaveValue('<p>HEEx body online peer again</p>')
  })

  // Each input by itself. What is typed ends with a space
  for (const at of ['start', 'end']) test(`what an editor types again in a block settles what they are asked about there, for good, at the ${at} of a text`, async ({ page, secondUserPage: other }) => {
    await routeLiveSocket(page)
    const url = await create(page)
    await Promise.all([open(page, url), open(other, url)])
    const field = user => user.locator('[data-tiptap-type="block"]').first()
    const body = user => field(user).locator('.ProseMirror')
    const asked = page.getByTestId('typed-over')
    for (const user of [page, other]) await field(user).locator('.tiptap-activate').click()
    await expect.poll(() => field(page).locator('.tiptap-text').evaluate(el => !!el.brandoText?.binding)).toBe(true)

    await dropConnection(page)
    await headline(page).fill('Offline heading')
    await body(page).press(caretTo[at])
    await page.keyboard.insertText('Offline. ')
    await headline(other).fill('Peer heading')
    await body(other).press(caretTo[at])
    await other.keyboard.insertText('Peer. ')
    await restoreConnection(page)
    await expect(asked).toBeVisible()
    await expect(headline(page)).toHaveValue('Peer heading')

    await ready(headline(page))
    await headline(page).fill('One heading')
    await expect(headline(other)).toHaveValue('One heading')
    await expect(asked).toBeVisible()
    if (!await body(page).count()) await field(page).locator('.tiptap-activate').click()
    await body(page).focus()
    await expect.poll(() => field(page).locator('.tiptap-text').evaluate(el => !!el.brandoText?.binding)).toBe(true)
    await page.keyboard.insertText('Again. ')
    await expect(body(other)).toContainText('Again. ')
    await expect(asked).toHaveCount(0)

    const saved = entrySaved(page)
    await page.keyboard.press('ControlOrMeta+s')
    await saved
    await syncLV(page)
    await expect(asked).toHaveCount(0)
    await open(page, url)
    await expect(headline(page)).toHaveValue('One heading')
    await expect(asked).toHaveCount(0)
    await expect(page.getByTestId('draft-notice')).toHaveCount(0)
  })

  test("what a colleague types in an input its editor is in is what that editor had seen", async ({ page, secondUserPage: other }) => {
    const sent = []
    page.on('websocket', ws => ws.on('framesent', ({ payload }) => {
      if (typeof payload !== 'string') return
      const { event, value } = JSON.parse(payload)[4] || {}
      if (event === 'unstored') sent.push(...value.inputs)
    }))
    await routeLiveSocket(page)
    const url = await project(page, '<p>Walk.</p>')
    await Promise.all([page.goto(url), other.goto(url)])
    for (const user of [page, other]) await expect(editor(user)).toHaveText('Walk.')
    await ready(title(page))
    await ready(title(other))
    await title(other).fill('Coastal gardens by a colleague')
    await expect(title(page)).toHaveValue('Coastal gardens by a colleague')
    await editor(page).focus()
    await editor(other).focus()
    await other.keyboard.insertText('By a colleague. ')
    await expect(editor(page)).toContainText('By a colleague. ')
    const introduction = await intro(page).locator('.tiptap-text').inputValue()
    expect(introduction).toContain('By a colleague. ')

    await dropConnection(page)
    await page.keyboard.insertText('And hers. ')
    await expect(intro(page).locator('.tiptap-text')).toHaveValue(/And hers/)
    await title(page).fill('Coastal gardens by a colleague, and hers')
    await restoreConnection(page)
    await expect.poll(() => Object.fromEntries(sent.map(({ name, was }) => [name, was]))).toEqual({
      'project[title]': 'Coastal gardens by a colleague', 'project[introduction]': introduction,
    })
  })

  const legacy = '<p data-version="legacy">Restored garden</p>'

  test('a mounted editor follows a read-only restore and binds again after a supported one', async ({ page, secondUserPage: other }) => {
    const url = await project(page, '<p>Original garden</p>')
    await page.goto(url)
    const input = intro(page).locator('.tiptap-text')
    await expect(editor(page)).toHaveText('Original garden')
    await expect.poll(() => input.evaluate(el => !!el.brandoText?.binding)).toBe(true)
    await ready(title(page))
    const titleBinding = await title(page).evaluate(el => el.brandoText.name)
    await other.goto(url.replace('/update/', '/locked/'))
    const locked = other.locator('[data-tiptap-readonly=true] .tiptap')
    await expect(locked).toHaveText('Original garden')

    // As on release of a refused save, the saved patch precedes the binding reset.
    await restore(page, url, legacy)
    await expect(intro(page).getByRole('status')).toBeVisible()
    await expect(intro(page).locator('.tiptap[contenteditable=false]')).toHaveText('Restored garden')
    await expect(input).toHaveValue(legacy)
    expect(await title(page).evaluate(el => el.brandoText.name)).toBe(titleBinding)
    await expect(locked).toHaveText('Restored garden')
    await expect(locked).toHaveJSProperty('isContentEditable', false)

    await restore(page, url, '<p>New garden</p>')
    await expect(editor(page)).toHaveText('New garden')
    await expect(intro(page).getByRole('status')).toBeHidden()
    await expect(input).toHaveValue('<p>New garden</p>')
    await expect(locked).toHaveText('New garden')
    await expect(locked).toHaveJSProperty('isContentEditable', false)
    await putCaret(editor(page), caretTo.end)
    await page.keyboard.insertText(' in bloom')
    await save(page)
    await page.goto(url)
    await expect(input).toHaveValue('<p>New garden in bloom</p>')
  })

  test('a plain input shows the restored rich value as read-only while the title stays editable', async ({ page, secondUserPage: other }) => {
    const url = await project(page, '<p>Original garden</p>')
    await page.goto(url)
    await expect(editor(page)).toHaveText('Original garden')
    await restore(page, url, legacy)
    await expect(intro(page).getByRole('status')).toBeVisible()

    const plain = url.replace('/update/', '/plain/')
    await other.goto(plain)
    await syncLV(other)
    const input = other.locator('input[name="project[introduction]"]')
    await expect(input).toHaveValue(legacy)
    await expect(input).not.toBeEditable()
    await expect(other.locator('.field-wrapper').filter({ has: input }).getByRole('status')).toBeVisible()
    await input.focus()
    await expect(input).not.toBeEditable()
    await other.keyboard.type('changed')
    await expect(input).toHaveValue(legacy)
    await ready(title(other))
    await title(other).fill('Garden by the sea')
    await save(other)
    await other.goto(plain)
    await expect(title(other)).toHaveValue('Garden by the sea')
    await expect(input).toHaveValue(legacy)

    // The rich editor can bind again, but the alternate input still cannot
    // edit that document. Keep this form open across the second restore.
    await expect(input).not.toBeEditable()
    await restore(page, url, '<p>New</p>')
    await expect(editor(page)).toHaveText('New')
    await expect(input).toHaveValue('<p>New</p>')
    await input.focus()
    await expect(input).toBeFocused()
    await other.keyboard.type('changed')
    await expect(input).not.toBeEditable()
    await expect(other.locator('.field-wrapper').filter({ has: input }).getByRole('status')).toBeVisible()
    await expect(input).toHaveValue('<p>New</p>')
    await ready(title(other))
    await title(other).fill('A new garden')
    await save(other)
    await other.goto(plain)
    await expect(title(other)).toHaveValue('A new garden')
    await expect(input).toHaveValue('<p>New</p>')
    await expect(input).not.toBeEditable()
  })

  test('a delayed plain binding waits for the field type and keeps a peer’s rich edit', async ({ page, secondUserPage: other }) => {
    const original = '<p>Original garden</p>'
    const url = await project(page, original)
    let captured = false
    other.on('websocket', ws => ws.on('framesent', ({ payload }) => {
      if (typeof payload === 'string' && payload.includes('"unstored"')) captured = true
    }))
    await other.goto(url.replace('/update/', '/plain/'))
    await syncLV(other)
    await holdBind(other)
    const input = other.locator('input[name="project[introduction]"]')
    await input.press('ControlOrMeta+a')
    await other.waitForFunction(() => !!window.sendBind)
    await other.keyboard.type('Local garden')
    await expect(input).not.toBeEditable()
    await expect(input).toHaveValue(original)
    await page.goto(url)
    const rich = intro(page).locator('.tiptap-text')
    await expect.poll(() => rich.evaluate(el => !!el.brandoText?.binding)).toBe(true)
    await expect(rich).toHaveValue(original)
    await putCaret(editor(page), caretTo.end)
    await page.keyboard.insertText(' in bloom')
    await other.waitForFunction(() => window.peerArrived)
    await other.evaluate(() => { window.sendBind() })
    await expect.poll(() => input.evaluate(el => !el.brandoText)).toBe(true)
    await expect(input).not.toBeEditable()
    expect(captured).toBe(false)
    await expect(input).toHaveValue('<p>Original garden in bloom</p>')
    await expect(rich).toHaveValue('<p>Original garden in bloom</p>')
    await save(other)
    await page.reload()
    await expect(rich).toHaveValue('<p>Original garden in bloom</p>')
  })

  test('a plain input that can also show rich text unlocks on a plain binding', async ({ page }) => {
    const url = await project(page, '<p>Original garden</p>')
    const plain = url.replace('/update/', '/plain/')
    await page.goto(plain)
    await syncLV(page)
    await holdBind(page)
    const input = page.locator('input[name="project[introduction]"]')
    await input.focus()
    await page.waitForFunction(() => !!window.sendBind)
    await expect(input).not.toBeEditable()
    await page.evaluate(() => { window.sendBind() })
    await ready(input)
    await expect(input).toBeEditable()
    await input.fill('<p>Local garden</p>')
    await save(page)
    await page.goto(plain)
    await expect(input).toHaveValue('<p>Local garden</p>')
  })

  test('a title save through a locked plain input keeps an untouched rich line break', async ({ page, secondUserPage: other }) => {
    const introduction = '<p>One\ntwo</p>'
    const url = await project(page, introduction)
    await page.goto(url)
    const rich = intro(page).locator('.tiptap-text')
    await expect.poll(() => rich.evaluate(el => !!el.brandoText?.binding)).toBe(true)
    await other.goto(url.replace('/update/', '/plain/'))
    await syncLV(other)
    const input = other.locator('input[name="project[introduction]"]')
    await expect(input).not.toBeEditable()
    const submitted = await input.evaluate(el => new FormData(el.form).get(el.name))
    expect(submitted).toBe('<p>Onetwo</p>')
    expect((await storedProject(page, url)).introduction).toBe(introduction)
    await ready(title(other))
    await title(other).fill('A new title')
    await save(other)
    const saved = await storedProject(page, url)
    await flag(page, 'off')
    await page.reload()
    await syncLV(page)
    await expect(title(page)).toHaveValue('A new title')
    expect(saved).toEqual({ title: 'A new title', introduction })
    await expect(rich).toHaveValue(introduction)
  })

  // As when it has much to do: what it is asked waits five seconds
  test('a text that is asked for while its session is busy is shared when it has time, and not read-only', async ({ page }) => {
    const drafts = async (action, data) => {
      const response = await page.request.post('/e2e/drafts/' + action, { data })
      expect(response.ok(), await response.text()).toBe(true)
      return response.json()
    }
    const server = await replies(page)
    const { id } = await drafts('long-page', { count: 1, modules: ['Rich Text Article'] })
    const session = { schema: 'Brando.Pages.Page', id }
    await page.goto('/admin/pages/update/' + id)
    await syncLV(page)
    const late = server.received(message => message.includes('"again":'))
    await drafts('hold-session', session)
    await page.locator('[data-tiptap-type="block"] .tiptap-activate').first().click()
    await late
    await drafts('release-session', session)
    const block = page.locator('[data-tiptap-type="block"]').first()
    const text = editorOf(block)
    await expect(text).toBeFocused()
    await page.keyboard.press(caretTo.end)
    await page.keyboard.type(', and more')
    await expect(text).toHaveText('Article content goes here, and more')
    await expect.poll(() => inputOf(block).evaluate(input => !!input.brandoText?.binding)).toBe(true)
  })

  test('a read-only rich editor omits AI actions on first binding', async ({ page }) => {
    expect((await page.request.post('/e2e/field-ai/on')).ok()).toBe(true)
    try {
      const url = await project(page, legacy)
      await page.goto(url)
      await expect(intro(page).getByRole('status')).toBeVisible()
      await expect(intro(page).locator('.tiptap[contenteditable=false]')).toHaveText('Restored garden')
      const field = page.locator('.field-wrapper', { has: intro(page) })
      await expect(page.getByRole('button', { name: 'Write with AI', exact: true }).first()).toBeVisible()
      await expect(field.getByRole('button', { name: 'Write from the content' })).toHaveCount(0)
    } finally {
      expect((await page.request.post('/e2e/field-ai/off')).ok()).toBe(true)
    }
  })

  test('an unrelated save preserves unknown rich content', async ({ page }) => {
    const content = '<p class="unknown" data-legacy="original">Visit <strong>Havglimt</strong>.</p>'
    const url = await project(page, content)
    await page.goto(url)
    const input = intro(page).locator('.tiptap-text')
    await expect(input).toHaveValue(content)
    await expect(intro(page).getByRole('status')).toContainText('read-only')
    await expect(editor(page)).toHaveCount(0)
    await ready(title(page))
    await title(page).fill('A new title')
    await save(page)
    await page.goto(url)
    await expect(title(page)).toHaveValue('A new title')
    await expect(input).toHaveValue(content)
  })
})
