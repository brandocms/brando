import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { caretTo, entrySaved, getPreviewFrame, setEntryStatus, syncLV, waitForPreviewDocument } from '../../utils'

const sharing = async (page, action) => {
  const response = await page.request.post('/e2e/collaborative-text/' + action)
  expect(response.ok(), await response.text()).toBeTruthy()
}

const headline = page => page.locator('.entry-block').getByLabel('Headline', { exact: true })

async function unsavedEntry(page) {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await setEntryStatus(page, 'published')
  await page.locator('#page_title').fill('Coastal gardens')
  await page.locator('#page_uri').fill('coastal-gardens')
  await page.getByRole('button', { name: 'Legg til blokk', exact: true }).last().click()
  await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
  await page.getByRole('button', { name: 'HEEx-paritet', exact: true }).click()
  await expect(headline(page)).toHaveValue('HEEx headline')
}

async function createEntry(page) {
  await unsavedEntry(page)
  await page.getByTestId('split-dropdown-button').click()
  await page.getByRole('button', { name: 'Lagre og redigér videre' }).click()
  await expect(page).toHaveURL(/\/update\//)

  return page.url()
}

async function openEntry(page) {
  await createEntry(page)
  await sharing(page, 'on')
  await page.reload()
  await syncLV(page)
  await page.locator('.brando-form[data-text-session]').evaluate(async el => { await el.brandoSession.ready })
  await expect(headline(page)).toHaveValue('HEEx headline')
}

function observeCollection(socket, event, { reviewed = false, writes = 1 } = {}) {
  const order = []
  const written = socket.sent(message => {
    const [, , , type, frame] = JSON.parse(message)
    if (type !== 'event') return false
    if (frame.event === 'shared_text') {
      if (frame.value.bind) order.push('bind')
      if (frame.value.update) order.push('update')
    }
    if (frame.event === 'validate_block') order.push('validate')
    if (event && frame.event === event) {
      order.push(event)
      return true
    }
    if (frame.event === 'save_form') {
      const collect = frame.value.token == null || (reviewed && !order.includes('collect'))
      order.push(collect ? 'collect' : 'write')
      if (!collect) writes--
    }
    return writes === 0
  })
  return { order, written }
}

const observeSave = (socket, options) => observeCollection(socket, null, options)

test.afterEach(async ({ page }) => sharing(page, 'off'))

const openPreview = async page => {
  await page.keyboard.press('g')
  await page.keyboard.press('p')
}

// The chooser and history drawer need their own server replies to open.
// Let those through while keeping the real bind result from the field.
async function holdBind(page) {
  await page.locator('.brando-form > [data-push-source]').evaluate(el => window.liveSocket.owner(el, view => {
    const hook = view.getHook(el)
    const push = hook.pushEventTo.bind(hook)
    hook.pushEventTo = (...args) => {
      const result = push(...args)
      if (args[1] !== 'shared_text' || !args[2].bind) return result
      hook.pushEventTo = push
      return result.then(reply => new Promise(resolve => { window.releaseBind = () => resolve(reply) }))
    }
  }))
  return async () => {
    await page.waitForFunction(() => window.releaseBind)
    await page.evaluate(() => window.releaseBind())
  }
}

for (const event of [
  'open_live_preview', 'select_preview_target', 'open_live_preview_standalone', 'share_link', 'store_revision', 'review_entry',
]) {
  test(event + ' collects the block edit before the first render or snapshot', async ({ page }) => {
    const socket = await replies(page)
    await openEntry(page)
    const frame = getPreviewFrame(page)
    const standalone = event === 'open_live_preview_standalone'
    if (standalone) {
      await openPreview(page)
      await expect(frame.locator('.heex-headline')).toHaveText('HEEx headline')
    }
    const { order, written } = observeCollection(socket, event)
    const menu = event === 'select_preview_target' || event === 'store_revision'
    const release = menu ? await holdBind(page) : socket.release
    if (!menu) socket.hold()
    const shortcut = event === 'open_live_preview'
    if (shortcut) await page.locator('#page_title').fill('Orchard entry')
    const input = headline(page)
    await input.fill('Orchard gardens')
    expect(await input.evaluate(el => el.brandoText?.changed && !el.brandoText.binding)).toBe(true)

    const drawer = page.locator('[id$="-revisions-drawer"]')
    const first = event.includes('preview') && waitForPreviewDocument(page)
    const popup = standalone && page.waitForEvent('popup')
    if (shortcut) {
      await input.blur()
      await openPreview(page)
    } else if (event === 'select_preview_target') {
      await page.locator('.live-preview-toggle').click()
      await page.locator('.preview-choice').first().click()
    } else if (standalone) {
      await page.locator('.live-preview-blank').click()
    } else if (event === 'share_link' || event === 'review_entry') {
      await page.locator('.form-tool-more-trigger').click()
      const name = event === 'share_link' ? 'Del forhåndsvisning' : 'Gjennomgå endringer'
      await page.getByRole('button', { name }).click()
    } else {
      await page.getByRole('button', { name: 'Historikk', exact: true }).click()
      await drawer.getByRole('tab', { name: /Revisjoner/ }).click()
      await drawer.getByRole('button', { name: 'Lagre gjeldende editortilstand' }).click()
    }
    await release()
    await written
    expect(order).toEqual(shortcut ? ['bind', 'bind', 'update', 'update', event] : ['bind', 'update', event])

    if (first) {
      const html = await first
      expect(html).toContain('<h2 class="heex-headline">Orchard gardens</h2>')
      if (shortcut) expect(html).toContain('<p class="heex-entry-title">Orchard entry</p>')
      const preview = standalone ? await popup : frame
      await expect(preview.locator('.heex-headline')).toHaveText('Orchard gardens')
      if (standalone) await preview.close()
    } else if (event === 'share_link') {
      const link = page.getByRole('dialog', { name: 'Delbar link' }).getByRole('link')
      const response = await page.request.get(new URL(await link.getAttribute('href'), page.url()).pathname)
      expect(response.ok()).toBe(true)
      expect(await response.text()).toContain('<h2 class="heex-headline">Orchard gardens</h2>')
    } else {
      if (event === 'store_revision') {
        await drawer.locator('#revision-line-1').getByRole('button', { name: 'Sammenlign' }).click()
      }
      const review = page.getByRole('dialog', { name: 'Gjennomgå endringer' })
      await expect(review.frameLocator('[data-side="after"] iframe').locator('.heex-headline')).toHaveText('Orchard gardens')
    }
  })
}

test('a preview opened between the two save requests sees later edits without changing the save', async ({ page }) => {
  const socket = await replies(page)
  const url = await createEntry(page)
  await page.goto(url)
  await syncLV(page)
  const input = headline(page)
  await input.fill('Collected for save')
  socket.hold()
  const collected = socket.received(frame => frame.includes('b:submit'))
  await page.keyboard.press('ControlOrMeta+s')
  await collected
  await input.fill('Changed for preview')
  await input.blur()
  const opening = socket.received(frame => frame.includes('b:live_preview'))
  await openPreview(page)
  await opening
  const first = waitForPreviewDocument(page)
  const saved = entrySaved(page)
  socket.release()
  expect(await first).toContain('<h2 class="heex-headline">Changed for preview</h2>')
  // The preview can load before the write. Read the cached public page only
  // once the save has finished.
  await saved
  await expect.poll(async () => (await page.request.get('/coastal-gardens')).text())
    .toContain('<h2 class="heex-headline">Collected for save</h2>')
  await expect(input).toHaveValue('Changed for preview')
})

test('the first save of a new page keeps a block edit validated after collection', async ({ page }) => {
  const socket = await replies(page)
  await unsavedEntry(page)
  const input = headline(page)
  const { order, written } = observeSave(socket)
  await input.fill('First save')
  socket.hold()
  const collected = socket.received(frame => frame.includes('b:submit'))
  await page.keyboard.press('ControlOrMeta+Shift+s')
  await collected
  await input.fill('Edited while saving')
  // Blur so the new value reaches the block store before the first join.
  await input.blur()
  await expect.poll(() => order).toEqual(['validate', 'collect', 'validate'])
  socket.release()
  await written
  await expect(page).toHaveURL(/\/update\//)
  await syncLV(page)
  const url = page.url()
  const response = await page.request.get('/coastal-gardens')
  expect(response.ok()).toBe(true)
  expect(await response.text()).toContain('<h2 class="heex-headline">First save</h2>')
  await expect(input).toHaveValue('Edited while saving')
  await page.keyboard.press('ControlOrMeta+Shift+s')
  await expect(page).toHaveURL(/\/admin\/pages$/)
  await page.goto(url)
  await syncLV(page)
  await expect(input).toHaveValue('Edited while saving')
})

for (const [first, second] of [['continue', 'close'], ['close', 'continue'], ['close'], ['create new']]) {
  const saves = second ? first + ' then ' + second : first
  test('save and ' + saves + ' keeps edits made after collection', async ({ page }) => {
    const socket = await replies(page)
    const url = await createEntry(page)
    await page.goto(url)
    await syncLV(page)
    const { order, written } = observeSave(socket)
    const input = headline(page)
    await input.fill('First save')
    // Keep the server’s snapshot in flight while the editor keeps typing.
    socket.hold()
    const collected = socket.received(frame => frame.includes('b:submit'))
    if (first === 'create new') {
      await page.getByTestId('split-dropdown-button').click()
      await page.getByRole('button', { name: 'Lagre og opprett ny' }).click()
    } else {
      await page.keyboard.press(first === 'continue' ? 'ControlOrMeta+s' : 'ControlOrMeta+Shift+s')
    }
    await collected
    await input.fill('Edited while saving')
    if (second) {
      await page.keyboard.press(second === 'continue' ? 'ControlOrMeta+s' : 'ControlOrMeta+Shift+s')
      await expect.poll(() => order).toEqual(['validate', 'collect', 'validate', 'collect'])
    }
    socket.release()
    await written
    await expect.poll(async () => {
      const response = await page.request.get('/coastal-gardens')
      expect(response.ok()).toBe(true)
      return response.text()
    }).toContain('<h2 class="heex-headline">First save</h2>')
    await syncLV(page)
    await expect(page).toHaveURL(url)
    await expect(input).toHaveValue('Edited while saving')
    await expect(input).toBeFocused()
    await page.keyboard.press('ControlOrMeta+Shift+s')
    await expect(page).toHaveURL(/\/admin\/pages$/)
    await page.goto(url)
    await syncLV(page)
    await expect(input).toHaveValue('Edited while saving')
    await page.goto('/coastal-gardens')
    await expect(page.locator('.heex-headline')).toHaveText('Edited while saving')
  })
}

for (const [pending, first, repeat] of [
  ['shared text binding', 'close'],
  ['composition', 'close'],
  ['shared text binding', 'continue', true],
  ['composition', 'close', true],
]) {
  const action = 'save and ' + first + (repeat ? ' then save and close' : '')
  test(action + ' keeps a later edit waiting for ' + pending, async ({ page }) => {
    const socket = await replies(page)
    await openEntry(page)
    const input = headline(page)
    const ime = pending === 'composition' && await page.context().newCDPSession(page)
    if (ime) {
      await input.focus()
      await expect.poll(() => input.evaluate(el => !!el.brandoText?.binding)).toBe(true)
      await input.press('ControlOrMeta+a')
    }

    const { order, written } = observeSave(socket, { writes: 2 })
    socket.hold()
    const collected = socket.received(frame => frame.includes('b:submit'))
    await page.keyboard.press(first === 'continue' ? 'ControlOrMeta+s' : 'ControlOrMeta+Shift+s')
    await collected
    if (ime) {
      await ime.send('Input.imeSetComposition', { text: 'ご', selectionStart: 1, selectionEnd: 1 })
      await expect(input).toHaveValue('ご')
    } else {
      await input.fill('Connecting while saving')
      await expect.poll(() => order).toEqual(['collect', 'bind'])
    }

    if (repeat) await page.keyboard.press('ControlOrMeta+Shift+s')

    // No text update has gone out yet. The first write must finish while
    // the editor still holds the character or waits for its bind reply.
    const saved = socket.received(frame => (frame.includes('b:recovery') && frame.includes('"saved":true')) || frame.includes('live_redirect'))
    socket.release()
    await saved
    await syncLV(page)
    if (ime) await ime.send('Input.insertText', { text: '語' })
    const text = ime ? '語' : 'Connecting while saving'
    await expect(input).toHaveValue(text)
    await expect.poll(() => order).toContain('update')
    const firstSave = ime ? ['collect', 'write', 'update'] : ['collect', 'bind', 'write', 'update']
    expect(order).toEqual(firstSave)
    await expect(page).toHaveURL(/\/update\//)
    await page.keyboard.press('ControlOrMeta+Shift+s')
    await expect(page).toHaveURL(/\/admin\/pages$/)
    await written
    expect(order).toEqual([...firstSave, 'collect', 'write'])
    await page.goto('/coastal-gardens')
    await expect(page.locator('.heex-headline')).toHaveText(text)
  })
}

test('resetting a caption while its shared editor connects clears the override before saving', async ({ page }) => {
  const socket = await replies(page)
  for (const fixture of ['captioned-video-page', 'norwegian-admin-user']) {
    expect((await page.request.post('/e2e/setup_fixtures/' + fixture)).ok()).toBe(true)
  }
  await sharing(page, 'on')
  await page.goto('/admin/pages')
  await syncLV(page)
  await page.getByRole('link', { name: 'Captioned video', exact: true }).click()
  await syncLV(page)
  const clip = page.locator('[b-ref="clip"]')
  await clip.getByRole('button', { name: 'Konfigurer', exact: true }).click()
  const caption = clip.locator('.tiptap-wrapper')
  await expect(caption.locator('.tiptap-text')).toHaveValue('<p>A caption</p>')
  const { order, written } = observeSave(socket)
  socket.hold()
  await caption.locator('.tiptap-activate').click()
  await expect.poll(() => order).toEqual(['bind'])
  await caption.getByRole('button', { name: 'Tilbakestill til standard' }).click()
  await expect(caption.locator('.tiptap-text')).toHaveValue('')
  await page.keyboard.press('ControlOrMeta+Shift+s')
  socket.release()
  await written
  expect(order).toEqual(['bind', 'update', 'collect', 'write'])
  await expect(page).toHaveURL(/\/admin\/pages$/)
  await page.goto('/captioned-video')
  await expect(page.locator('.captioned-video [data-smart-video]')).toBeVisible()
  await expect(page.locator('.captioned-video')).not.toContainText('A caption')
})

for (const action of ['save and continue', 'save and close', 'save button']) {
  test(action + ' includes a block edit made before its shared text connected', async ({ page }) => {
    const socket = await replies(page)
    await openEntry(page)
    const input = headline(page)
    const { order, written } = observeSave(socket)

    // Hold the bind reply and all following frames in order. Release as soon
    // as the action was dispatched, so the edit can go out before collection.
    socket.hold()
    const stay = action === 'save and continue'
    await input.fill(stay ? 'Orchard' : 'Orchard gardens')
    expect(await input.evaluate(el => el.brandoText?.changed && !el.brandoText.binding)).toBe(true)
    if (stay) {
      await page.keyboard.press('ControlOrMeta+s')
      await page.keyboard.insertText(' gardens')
      await page.keyboard.press('ControlOrMeta+s')
    } else if (action === 'save button') {
      await page.getByTestId('submit').click()
    } else {
      await page.keyboard.press('ControlOrMeta+Shift+s')
    }
    socket.release()

    await written
    expect(order).toEqual(['bind', 'update', 'collect', 'write'])
    if (stay) {
      await expect(input).toBeFocused()
    } else {
      await expect(page).toHaveURL(/\/admin\/pages$/)
    }
    // Read the published value independently of the editor's shared document.
    await expect.poll(async () => {
      const response = await page.request.get('/coastal-gardens')
      expect(response.ok()).toBe(true)
      return response.text()
    }).toContain('<h2 class="heex-headline">Orchard gardens</h2>')
  })
}

async function refuseNextBind(input) {
  // Request an unknown path once. The server refuses the binding and the
  // real input must return to ordinary block validation, even after blur.
  await input.evaluate(el => window.liveSocket.owner(el, view => {
    const hook = view.getHook(el.closest('.brando-form').querySelector('[data-push-source]'))
    const push = hook.pushEventTo.bind(hook)
    hook.pushEventTo = (target, event, payload, reply) => {
      if (event === 'shared_text' && payload.bind) {
        hook.pushEventTo = push
        return push(target, event, { ...payload, path: ['unknown'] }, reply)
      }
      return push(target, event, payload, reply)
    }
  }))
}

test('a refused bind cancels the preview and its retry includes the edit', async ({ page }) => {
  const socket = await replies(page)
  await openEntry(page)
  const input = headline(page)
  await refuseNextBind(input)
  const { order, written } = observeCollection(socket, 'open_live_preview')
  socket.hold()
  await input.fill('Island gardens')
  await input.blur()
  await openPreview(page)
  socket.release()
  await expect(page.locator('.toast--error .toast-text')).toContainText('Kunne ikke hente den delte teksten. Prøv på nytt.')
  await expect.poll(() => order).toEqual(['bind', 'validate'])
  await syncLV(page)
  await expect(page.locator('.live-preview-wrapper iframe')).toHaveCount(0)
  const first = waitForPreviewDocument(page)
  await openPreview(page)
  await written
  expect(order).toEqual(['bind', 'validate', 'open_live_preview'])
  expect(await first).toContain('<h2 class="heex-headline">Island gardens</h2>')
})

for (const action of ['save button', 'save and create new']) {
  test('a refused bind cancels ' + action + ' and the next save closes with the edit', async ({ page }) => {
    const socket = await replies(page)
    await openEntry(page)
    const input = headline(page)
    await refuseNextBind(input)
    const { order, written } = observeSave(socket)
    socket.hold()
    await input.fill('Island gardens')
    if (action === 'save button') {
      await page.getByTestId('submit').click()
    } else {
      await page.getByTestId('split-dropdown-button').click()
      await page.getByRole('button', { name: 'Lagre og opprett ny' }).click()
    }
    socket.release()
    await expect.poll(() => order).toContain('validate')
    await syncLV(page)
    expect(order).toEqual(['bind', 'validate'])
    await expect(input).toHaveValue('Island gardens')
    // setupAuth hides the toast stack so it cannot intercept clicks.
    await expect(page.locator('.toast--error .toast-text')).toContainText('Prøv å lagre på nytt')
    await page.getByRole('button', { name: 'Lagre og lukk', exact: true }).click()
    await written
    expect(order).toEqual(['bind', 'validate', 'collect', 'write'])
    await expect(page).toHaveURL(/\/admin\/pages$/)
    await page.goto('/coastal-gardens')
    await expect(page.locator('.heex-headline')).toHaveText('Island gardens')
  })
}

async function holdModule(page, url) {
  const { promise, resolve } = Promise.withResolvers()
  const requested = page.waitForRequest('**/__sharedText-*.js')
  await page.route('**/__sharedText-*.js', async route => {
    if (await promise) await route.abort()
    else await route.continue()
  }, { times: 1 })
  await page.goto(url, { waitUntil: 'domcontentloaded' })
  await requested
  await syncLV(page)
  await expect(headline(page)).toHaveValue('HEEx headline')
  return resolve
}

test('save and close keeps the URI typed before the shared text module loaded', async ({ page }) => {
  const url = await createEntry(page)
  await sharing(page, 'on')
  const release = await holdModule(page, url)
  await page.locator('#page_uri').fill('garden-tour')
  await page.keyboard.press('ControlOrMeta+Shift+s')
  release()
  const dialog = page.getByRole('dialog', { name: 'URL endret' })
  await expect(dialog).toBeVisible()
  await expect(dialog.getByLabel('Til', { exact: true })).toHaveValue('/garden-tour')
  await expect.poll(() => dialog.evaluate(el => el.contains(document.activeElement))).toBe(true)
  await page.keyboard.press('Escape')
  await expect(dialog).not.toBeVisible()
  await expect(page).toHaveURL(/\/admin\/pages$/)
  await sharing(page, 'off')
  await page.goto(url)
  await syncLV(page)
  await expect(page.locator('#page_uri')).toHaveValue('garden-tour')
  await page.goto('/garden-tour')
  await expect(page.locator('.heex-headline')).toHaveText('HEEx headline')
})

test('a block edit survives blur and a peer change while the shared text module loads', async ({ page, secondUserPage: other }) => {
  await openEntry(page)
  const url = page.url()
  const release = await holdModule(other, url)
  await headline(page).focus()
  await expect.poll(() => headline(page).evaluate(el => !!el.brandoText?.binding)).toBe(true)
  await headline(page).press(caretTo.lineStart)
  await page.keyboard.insertText('New ')
  await expect(headline(other)).toHaveValue('New HEEx headline')
  await headline(other).press(caretTo.lineEnd)
  await other.keyboard.insertText(' at sea')
  await headline(other).blur()
  await other.getByTestId('submit').click()
  release()
  await expect(other).toHaveURL(/\/admin\/pages$/)
  await expect(headline(page)).toHaveValue('New HEEx headline at sea')
  await sharing(page, 'off')
  await other.goto(url)
  await syncLV(other)
  await expect(headline(other)).toHaveValue('New HEEx headline at sea')
  await other.goto('/coastal-gardens')
  await expect(other.locator('.heex-headline')).toHaveText('New HEEx headline at sea')
})

test('saving retries a failed module import without overwriting an intervening peer edit', async ({ page, secondUserPage: other }) => {
  await openEntry(page)
  const url = page.url()
  const errors = []
  other.on('pageerror', error => errors.push(error.message))
  const fail = await holdModule(other, url)
  await headline(other).press(caretTo.lineEnd)
  await other.keyboard.insertText(' at sea')
  const failed = other.waitForEvent('requestfailed', request => request.url().includes('__sharedText-'))
  fail(true)
  await failed
  await other.locator('.brando-form').evaluate(async el => { await el.brandoSession.ready })
  await headline(page).focus()
  await expect.poll(() => headline(page).evaluate(el => !!el.brandoText?.binding)).toBe(true)
  await headline(page).press(caretTo.lineStart)
  await page.keyboard.insertText('New ')
  await other.keyboard.press('ControlOrMeta+Shift+s')
  await expect(other).toHaveURL(/\/admin\/pages$/)
  expect(errors).toEqual([])
  await other.goto('/coastal-gardens')
  await expect(other.locator('.heex-headline')).toHaveText('New HEEx headline at sea')
})

test('a shortcut waits for composition in an ordinary block before saving', async ({ page }) => {
  const socket = await replies(page)
  await createEntry(page)
  const input = headline(page)
  await input.focus()
  await input.press('ControlOrMeta+a')
  const ime = await page.context().newCDPSession(page)
  await ime.send('Input.imeSetComposition', { text: 'ご', selectionStart: 1, selectionEnd: 1 })
  await expect(input).toHaveValue('ご')
  const { order, written } = observeSave(socket)
  socket.hold()
  await page.keyboard.press('ControlOrMeta+Shift+s')
  await ime.send('Input.insertText', { text: '語' })
  socket.release()
  await written
  expect(order).toEqual(['validate', 'collect', 'write'])
  await expect(page).toHaveURL(/\/admin\/pages$/)
  await page.goto('/coastal-gardens')
  await expect(page.locator('.heex-headline')).toHaveText('語')
})

test('saving an open review waits for a later edit and rejects the stale review', async ({ page }) => {
  const socket = await replies(page)
  await openEntry(page)
  const input = headline(page)
  const release = await holdBind(page)
  await input.evaluate(el => window.liveSocket.owner(el, view => {
    view.getHook(el.closest('.brando-form')).handleEvent('b:submit', () => { window.askedToSubmit = true })
  }))
  const { order, written } = observeSave(socket, { reviewed: true })
  // The review has started, but its dialog has not reached the editor yet.
  socket.hold()
  const reviewing = socket.sent(frame => frame.includes('"review_entry"'))
  await page.locator('.form-tool-more-trigger').click()
  await page.getByRole('button', { name: 'Gjennomgå endringer' }).click()
  await reviewing
  await input.fill('Island gardens')
  socket.release()
  const review = page.getByRole('dialog', { name: 'Gjennomgå endringer' })
  await review.getByRole('button', { name: 'Lagre endringer' }).click()
  await page.waitForFunction(() => window.askedToSubmit)
  await release()
  await written
  expect(order).toEqual(['bind', 'update', 'collect', 'write'])
  // The review did not include the pending edit. Its guard must reject
  // this write, leaving the editor's change available for a new review.
  await syncLV(page)
  await expect(input).toHaveValue('Island gardens')
  const response = await page.request.get('/coastal-gardens')
  expect(response.ok()).toBe(true)
  expect(await response.text()).toContain('<h2 class="heex-headline">HEEx headline</h2>')
})
