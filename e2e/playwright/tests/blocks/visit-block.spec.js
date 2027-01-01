import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import {
  clickPreviewContent, dropConnection, getPreviewFrame, restoreConnection, routeLiveSocket, syncLV, waitForPreviewReady, withRealMotion,
} from '../../utils'

// Going to a block (`Form/visitBlock.js`): the outline, a note, an undo, a
// refused save, a link from the website and the linked preview take the same
// way. It opens what hides the block, and the last place asked for wins.
// Following a colleague is in field-presence.spec.js, regions in
// block-region-preview.spec.js.
test.describe('Going to a block', () => {
  test.setTimeout(90000)
  test.use({ viewport: { width: 1440, height: 700 } })

  const container = page => page.locator('.block[data-block-type="container"]').first()
  const article = page => container(page).locator('.block[data-block-type="module"]')
    .filter({ has: page.locator('[b-editor-tpl="rich-text-article"]') })
  const member = page => page.locator('.block[data-block-type="module_entry"]')
  const nameField = page => member(page).getByLabel('Name', { exact: true })
  const frameOf = block => block.locator('..')

  const post = async (page, path) => expect((await page.request.post(path)).ok()).toBeTruthy()

  const openEditor = async page => {
    await post(page, '/e2e/setup_fixtures/linked-preview')
    await post(page, '/e2e/setup_fixtures/admin-language-no')
    await page.goto('/admin/pages/update/1')
    await syncLV(page)
    await expect(nameField(page)).toHaveValue('John Doe')
  }

  const collapse = async (page, block) => {
    await block.locator(':scope > form > .block-toolbar label.toggler').click()
    await syncLV(page)
    await expect(frameOf(block)).toHaveClass(/collapsed/)
  }

  const chooseInMenu = async (block, name) => {
    const menu = block.locator(':scope > form > .block-toolbar .block-action-dropdown')
    await menu.getByRole('button', { name: 'Handlinger', exact: true }).click()
    await menu.locator('.block-action-dropdown-content').getByRole('button', { name, exact: true }).click()
  }

  const togglerOf = block => block.locator(':scope > form > .block-toolbar label.toggler')
  const outline = page => page.locator('[id^="block-field-"][id$="-outline"]')

  const openOutline = async page => {
    await page.getByRole('button', { name: 'Oppsett', exact: true }).first().click()
    await page.getByRole('button', { name: 'Blokkdisposisjon' }).click()
    // Its rows come with a reply.
    await expect(outline(page).locator('.outline-item-row').first()).toBeVisible()
  }

  const chooseInOutline = async (page, block) => {
    const uid = await block.getAttribute('data-block-uid')
    await outline(page).locator(`#outline-${uid} > .outline-item-row`).click()
  }

  const save = async page => {
    await page.keyboard.press('ControlOrMeta+s')
    await expect(page.locator('.draft-save-state').first()).toHaveAttribute('data-state', 'clean')
  }

  test.afterEach(({ page }) => post(page, '/e2e/collaborative-text/off'))

  test('the outline opens the collapsed blocks around the one it goes to, and leaves the focus', async ({ page }) => {
    await openEditor(page)
    const uid = await member(page).getAttribute('data-block-uid')
    const team = container(page).locator('[data-module-multi] .block[data-block-type="module"]')
    await collapse(page, member(page))
    await collapse(page, team)
    await collapse(page, container(page))

    await page.getByRole('button', { name: 'Oppsett', exact: true }).first().click()
    await page.getByRole('button', { name: 'Blokkdisposisjon' }).click()
    const outline = page.locator('[id^="block-field-"][id$="-outline"]')
    await expect(outline.locator(`#outline-${uid}`)).toBeVisible()
    await outline.locator(`#outline-${uid} > .outline-item-row`).click()

    await expect(member(page)).toBeInViewport()
    await expect(frameOf(container(page))).not.toHaveClass(/collapsed/)
    await expect(frameOf(team)).not.toHaveClass(/collapsed/)
    // The block itself shows its header, and stays as this editor left it.
    await expect(frameOf(member(page))).toHaveClass(/collapsed/)
    await expect(member(page).locator(':focus')).toHaveCount(0)
  })

  test('a note opens the collapsed block that holds its field', async ({ page }) => {
    await openEditor(page)
    const notes = page.locator('.notes-panel')
    const label = member(page).locator('.label-wrapper').filter({ has: page.locator('label', { hasText: 'Role' }) })
    await label.hover()
    await label.locator('.field-note-add').click()
    await notes.locator('.note-composer').getByRole('textbox').fill('Stemmer rollen?')
    await notes.locator('.note-composer').getByRole('button', { name: 'Legg til notat' }).click()
    await syncLV(page)

    await collapse(page, member(page))
    await collapse(page, container(page))
    await page.evaluate(() => window.scrollTo(0, 0))
    const link = notes.locator('.note-thread', { hasText: 'Stemmer rollen?' }).locator('.note-anchor-link')
    await link.click()
    await expect(frameOf(member(page))).toHaveClass(/is-note-located/)
    await expect(member(page).getByLabel('Role', { exact: true })).toBeInViewport()
    await expect(link).toBeFocused()
  })

  test('a nested block put back with the keyboard is gone to once it is drawn', async ({ page }) => {
    await openEditor(page)
    const uid = await member(page).getAttribute('data-block-uid')
    await chooseInMenu(member(page), 'Slett')
    await expect(member(page)).toHaveCount(0)
    await page.evaluate(() => {
      window.scrollTo(0, 0)
      document.activeElement?.blur()
    })
    await page.keyboard.press('ControlOrMeta+z')
    await expect(page.locator(`#block-${uid}`)).toBeInViewport({ ratio: 0.9 })
  })

  test('a new block is gone to, though the module picker hands the focus back', async ({ page }) => {
    // The picker takes its time to close, so the block waits for it, and the
    // focus goes back once the block is drawn.
    await withRealMotion(page)
    await page.setViewportSize({ width: 1440, height: 420 })
    await openEditor(page)
    const plus = page.locator('.entry-block').last().locator('.block-plus').first()
    await plus.click()
    await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
    await page.getByRole('button', { name: 'Rik tekstartikkel', exact: true }).click()
    await expect(plus).toBeFocused()
    await syncLV(page)
    const added = page.locator('.entry-block').nth(-2).locator('.base-block').first()
    await expect(added.locator('[b-editor-tpl="rich-text-article"]')).toBeVisible()
    await expect.poll(() => added.evaluate(el => Math.round(el.getBoundingClientRect().top))).toBe(50)
    await expect(plus).not.toBeInViewport()
  })

  for (const [who, variable] of [['this editor', 'Alignment'], ['a colleague', 'Text color']]) {
    test(`a refused save opens the block with the error, which ${who} made`, async ({ page, secondUserPage }) => {
      await openEditor(page)
      await container(page).locator('.block-plus').first().click()
      await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
      await page.getByRole('button', { name: 'Stilisert overskrift', exact: true }).click()
      await syncLV(page)
      const headerOn = on => container(on).locator('.block', { has: on.locator('[b-editor-tpl="styled-header"]') })
      const header = headerOn(page)
      const inputOn = on => headerOn(on).locator('.variable', { hasText: variable }).locator('input[type="hidden"][name$="[value]"]').first()
      const where = who === 'a colleague' ? secondUserPage : page
      if (where !== page) {
        await where.goto('/admin/pages/update/1')
        await syncLV(where)
      }
      // What a page holds can have gone from the module.
      await inputOn(where).evaluate(input => {
        input.value = '#gone'
        input.dispatchEvent(new Event('input', { bubbles: true }))
      })
      await expect(inputOn(page)).toHaveValue('#gone')
      await syncLV(page)
      await expect(header.locator('.field-error')).toHaveCount(where === page ? 1 : 0)
      // Its own form goes with it, and has the error from then on.
      if (where === page) await collapse(page, header)
      await collapse(page, container(page))
      await page.evaluate(() => window.scrollTo(0, 0))

      await page.getByTestId('submit').click()
      const alert = page.locator('dialog.admin-dialog')
      await expect(alert).toBeVisible()
      const field = header.locator('.field-wrapper', { has: page.locator('.field-error') })
      await expect(field).toBeInViewport()
      await alert.getByRole('button', { name: 'OK', exact: true }).click()
      await expect(alert).toBeHidden()
      await expect(field).toBeInViewport()
      // Neither has a control that is marked invalid, so nothing takes the focus.
      await expect(header.locator(':focus')).toHaveCount(0)
    })
  }

  test('a link to a block waits for the blocks of a long page', async ({ page }) => {
    await post(page, '/e2e/setup_fixtures/long-linked-preview')
    await page.goto('/admin/pages/update/1')
    await syncLV(page)
    const uid = await member(page).getAttribute('data-block-uid')
    await page.goto(`/admin/pages/update/1?block=${uid}`)
    await expect(page.locator(`#base-block-${uid}`)).toHaveClass(/is-deep-linked/)
    await expect(member(page)).toBeInViewport()
    expect(page.url()).not.toContain('block=')
  })

  // A rich text binds to its shared document before it takes the focus.
  for (const later of ['another block in the preview', 'the page']) {
    test(`a text still binding leaves the focus to ${later}`, async ({ page }) => {
      const socket = await replies(page)
      await post(page, '/e2e/collaborative-text/on')
      await openEditor(page)
      await page.locator('.live-preview-toggle').click()
      await page.locator('.preview-choice').first().click()
      await waitForPreviewReady(page)
      await page.getByRole('button', { name: '375px' }).click()
      await expect(page.locator('.live-preview')).toHaveCSS('width', '375px')
      const frame = getPreviewFrame(page)
      const intro = article(page).locator('.block-vars [data-name="TipTap"]')

      const binding = socket.sent(message => message.includes('"shared_text"'))
      socket.hold()
      await clickPreviewContent(frame.locator('[b-tpl="rich-text"] .intro'))
      await binding
      const activated = intro.locator('[contenteditable="true"]')
      await expect(activated).toHaveCount(0)
      if (later === 'the page') {
        const scrollY = () => page.evaluate(() => window.scrollY)
        const before = await scrollY()
        await page.mouse.move(300, 400)
        await page.mouse.wheel(0, -40)
        await expect.poll(scrollY).toBeLessThan(before)
      } else {
        await clickPreviewContent(frame.getByRole('heading', { name: 'John Doe' }))
        await expect(nameField(page)).toBeFocused()
      }
      socket.release()

      await expect(activated).toBeVisible()
      await syncLV(page)
      if (later === 'the page') {
        await expect(activated).not.toBeFocused()
      } else {
        await expect(nameField(page)).toBeFocused()
        await expect(nameField(page)).toBeInViewport()
      }
    })
  }

  test('a block opened on the way is open for this editor alone, and is no edit', async ({ page, secondUserPage }) => {
    const socket = await replies(page)
    let edits = 0
    socket.sent(message => { if (message.includes('"validate_block"')) edits++ })
    await openEditor(page)
    await collapse(page, container(page))
    await save(page)
    await secondUserPage.goto('/admin/pages/update/1')
    await syncLV(secondUserPage)
    await expect(frameOf(container(secondUserPage))).toHaveClass(/collapsed/)

    edits = 0
    const toggler = togglerOf(container(page))
    const checkbox = toggler.getByRole('checkbox')
    await openOutline(page)
    await chooseInOutline(page, article(page))
    await expect(article(page)).toBeInViewport()
    await expect(toggler.locator('.when-expanded')).toBeVisible()
    await expect(toggler.locator('.when-collapsed')).toBeHidden()
    await expect(checkbox).toHaveAttribute('aria-expanded', 'true')
    await syncLV(page)
    await expect(page.locator('.draft-save-state').first()).toHaveAttribute('data-state', 'clean')

    // The other editor opens the block and collapses it again: patches of it.
    const theirs = togglerOf(container(secondUserPage))
    await theirs.click()
    await syncLV(secondUserPage)
    await expect(frameOf(container(secondUserPage))).not.toHaveClass(/collapsed/)
    await expect(checkbox).not.toBeChecked()
    await theirs.click()
    await expect(checkbox).toBeChecked()
    await expect(article(page)).toBeVisible()
    await expect(toggler.locator('.when-expanded')).toBeVisible()
    await expect(checkbox).toHaveAttribute('aria-expanded', 'true')

    // The first press closes it again, which is how it is stored.
    await outline(page).getByRole('button', { name: 'Lukk' }).click()
    await toggler.click()
    await expect(article(page)).toBeHidden()
    await expect(toggler.locator('.when-collapsed')).toBeVisible()
    await expect(checkbox).not.toHaveAttribute('aria-expanded')
    await expect(checkbox).toBeChecked()
    await syncLV(page)
    expect(edits).toBe(0)
    await expect(frameOf(container(secondUserPage))).toHaveClass(/collapsed/)

    // So does collapsing every block.
    await openOutline(page)
    await chooseInOutline(page, article(page))
    await expect(article(page)).toBeVisible()
    await outline(page).getByRole('button', { name: 'Lukk' }).click()
    await page.getByRole('button', { name: 'Oppsett', exact: true }).first().click()
    await page.getByRole('button', { name: 'Kollaps rotblokker' }).click()
    await expect(article(page)).toBeHidden()

    // Closed, it opens as ever, for everyone.
    await toggler.click()
    await expect(article(page)).toBeVisible()
    await expect(frameOf(container(secondUserPage))).not.toHaveClass(/collapsed/)
    expect(edits).toBe(1)
  })

  test('a tab that does not edit keeps the block it went to open through patches', async ({ page }) => {
    await openEditor(page)
    const uid = await member(page).getAttribute('data-block-uid')
    await collapse(page, container(page))
    const second = await page.context().newPage()
    await second.goto(`/admin/pages/update/1?block=${uid}`)
    await syncLV(second)
    await expect(second.getByTestId('tab-notice')).toBeVisible()
    await expect(member(second)).toBeInViewport()

    for (const checked of [false, true]) {
      await togglerOf(container(page)).click()
      await expect(togglerOf(container(second)).getByRole('checkbox')).toBeChecked({ checked })
    }
    await expect(frameOf(container(page))).toHaveClass(/collapsed/)
    await expect(member(second)).toBeVisible()
    await second.close()
  })

  test('a block opened on the way is still open when a long page comes back from a lost connection', async ({ page }) => {
    await routeLiveSocket(page)
    await post(page, '/e2e/setup_fixtures/long-linked-preview')
    await page.goto('/admin/pages/update/1')
    await syncLV(page)
    const uid = await member(page).getAttribute('data-block-uid')
    const holder = page.locator('.block[data-block-type="container"]').filter({ has: member(page) })
    await collapse(page, holder)
    await save(page)
    await page.goto(`/admin/pages/update/1?block=${uid}`)
    await expect(member(page)).toBeInViewport()

    // Its blocks are drawn anew.
    const drawn = await member(page).elementHandle()
    await dropConnection(page)
    await restoreConnection(page)
    await expect.poll(() => drawn.evaluate(el => el.isConnected)).toBe(false)
    await expect(member(page)).toBeVisible()
    await togglerOf(holder).click()
    await expect(member(page)).toBeHidden()

    // It is theirs again: open for everyone, closed for everyone, and so it
    // stays when it is drawn once more.
    await togglerOf(holder).click()
    await expect(member(page)).toBeVisible()
    await togglerOf(holder).click()
    await syncLV(page)
    await save(page)
    await dropConnection(page)
    await restoreConnection(page)
    await expect(togglerOf(holder).getByRole('checkbox')).toBeChecked()
    await expect(member(page)).toBeHidden()
  })

  // Undo answers with the block it put back.
  for (const later of ['another block in the outline', 'the page']) {
    test(`a late answer to undo leaves the page at ${later}`, async ({ page }) => {
      const socket = await replies(page)
      await openEditor(page)
      const uid = await member(page).getAttribute('data-block-uid')
      await chooseInMenu(member(page), 'Slett')
      await expect(member(page)).toHaveCount(0)
      if (later !== 'the page') await openOutline(page)
      await page.evaluate(() => {
        window.scrollTo(0, 0)
        document.activeElement?.blur()
      })

      const undo = socket.sent(message => message.includes('"undo_structure"'))
      socket.hold()
      await page.keyboard.press('ControlOrMeta+z')
      await undo
      const scrollY = () => page.evaluate(() => window.scrollY)
      if (later === 'the page') {
        await page.mouse.move(600, 200)
        await page.mouse.wheel(0, 40)
        await expect.poll(scrollY).toBe(40)
      } else {
        await chooseInOutline(page, container(page))
        await expect.poll(() => frameOf(container(page)).evaluate(el => Math.round(el.getBoundingClientRect().top))).toBe(50)
      }
      const place = await scrollY()
      socket.release()

      await expect(page.locator(`#block-${uid}`)).toBeVisible()
      await syncLV(page)
      expect(await scrollY()).toBe(place)
    })
  }

  // The rich text editor sets its focus on a later frame when it is asked to.
  test('a field entered as a text binds keeps the focus', async ({ page }) => {
    const socket = await replies(page)
    await post(page, '/e2e/collaborative-text/on')
    await openEditor(page)
    await page.locator('.live-preview-toggle').click()
    await page.locator('.preview-choice').first().click()
    await waitForPreviewReady(page)
    await page.getByRole('button', { name: '375px' }).click()
    await expect(page.locator('.live-preview')).toHaveCSS('width', '375px')
    const intro = article(page).locator('.block-vars [data-name="TipTap"]')

    const binding = socket.sent(message => message.includes('"shared_text"'))
    socket.hold()
    await clickPreviewContent(getPreviewFrame(page).locator('[b-tpl="rich-text"] .intro'))
    await binding
    await page.evaluate(() => {
      const nextFrame = window.requestAnimationFrame
      const held = []
      window.requestAnimationFrame = callback => held.push(callback)
      window.releaseFrames = () => new Promise(resolve => {
        window.requestAnimationFrame = nextFrame
        held.forEach(callback => nextFrame(callback))
        nextFrame(() => nextFrame(resolve))
      })
    })
    socket.release()
    await expect(intro.locator('[contenteditable="true"]')).toHaveCount(1)
    await nameField(page).click()
    const place = await page.evaluate(() => window.scrollY)
    await page.evaluate(() => window.releaseFrames())
    await expect(nameField(page)).toBeFocused()
    expect(await page.evaluate(() => window.scrollY)).toBe(place)
  })

  const addNotesArticle = async page => {
    await page.locator('.blocks-wrapper > .blocks-content > .block-plus-wrapper button.block-plus').click()
    await page.getByRole('button', { name: '09 NOTES & REGIONS' }).click()
    await page.getByRole('button', { name: 'Article with notes', exact: true }).click()
    await syncLV(page)
    return page.locator('.block[data-block-type="module"]').filter({ has: page.locator('[data-footnote-ref="text"]') })
  }

  test('typing right after a footnote is added leaves it the focus', async ({ page }) => {
    const socket = await replies(page)
    await openEditor(page)
    const notes = await addNotesArticle(page)
    await notes.locator('.tiptap').first().click()
    await expect(notes.locator('.tiptap[contenteditable="true"]').first()).toBeFocused()

    const drawer = page.locator('.block-slot-drawer.visible')
    const added = socket.replyTo('create_footnote')
    const committing = socket.sent(message => message.includes('"commit_tiptap"'))
    const answered = socket.received(added)
    socket.hold()
    await page.getByRole('button', { name: 'Legg til fotnote', exact: true }).click()
    await answered
    socket.releaseThrough(added)
    await committing
    // The dialog has taken the focus: Space must not press its button.
    await expect.poll(() => drawer.evaluate(el => el.contains(document.activeElement))).toBe(true)
    for (const key of ['Shift', 'a', 'Space']) await page.keyboard.press(key)
    socket.release()

    const note = drawer.locator('.tiptap')
    await expect(note).toBeFocused()
    await page.keyboard.type('En kilde')
    await expect(note).toHaveText('En kilde')
  })

  test('a tab that does not edit goes to the block that holds a region it cannot open', async ({ page }) => {
    await openEditor(page)
    const notes = await addNotesArticle(page)
    const owner = await notes.getAttribute('data-block-uid')
    await page.getByRole('button', { name: /^Further reading/ }).click()
    const drawer = page.locator('.block-slot-drawer.visible')
    await drawer.getByRole('button', { name: 'Legg til blokk', exact: true }).click()
    await page.getByRole('button', { name: 'Note text', exact: true }).click()
    await syncLV(page)
    const uid = await drawer.locator('.block[data-block-type="module"]').getAttribute('data-block-uid')
    await drawer.getByRole('button', { name: 'Ferdig', exact: true }).click()
    await save(page)

    const second = await page.context().newPage()
    await second.goto(`/admin/pages/update/1?block=${uid}`)
    await expect(second.locator(`#base-block-${owner}`)).toHaveClass(/is-deep-linked/)
    await expect(second.getByTestId('tab-notice')).toBeVisible()
    await expect(second.locator(`#block-${owner}`)).toBeInViewport()
    await expect(second.locator('.block-slot-drawer.visible')).toHaveCount(0)
    await second.close()
  })

  test('a note on text in a collapsed part of a block opens that too', async ({ page }) => {
    await openEditor(page)
    const text = article(page).locator('.ref_block')
    await text.locator('.tiptap-preview-content').click()
    const editor = text.locator('.tiptap[contenteditable=true]')
    await expect(editor).toBeFocused()
    await editor.evaluate(el => window.getSelection().selectAllChildren(el.querySelector('p')))
    await text.locator('.tiptap-note-bubble').getByRole('button').click()
    const notes = page.locator('.notes-panel')
    await notes.locator('.note-composer').getByRole('textbox').fill('Hvilket innhold?')
    await notes.locator('.note-composer').getByRole('button', { name: 'Legg til notat' }).click()
    const mark = editor.locator('[data-brando-note]')
    await expect(mark).toBeVisible()
    await syncLV(page)

    await text.locator('.block-toolbar label.toggler').click()
    await syncLV(page)
    await expect(mark).toBeHidden()
    await notes.locator('.note-thread', { hasText: 'Hvilket innhold?' }).locator('.note-anchor-link').click()
    await expect(frameOf(article(page))).toHaveClass(/is-note-located/)
    await expect(mark).toBeInViewport()
  })

  test('a link to a block in a footnote of an entry field opens its drawer', async ({ page }) => {
    const factory = async (schema, attributes) => {
      const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
      expect(response.ok(), await response.text()).toBeTruthy()
      return (await response.json()).id
    }
    const client = await factory('E2eProject.Projects.Client', {
      name: 'Field note', slug: 'field-note', status: 'published', language: 'en',
    })
    const project = await factory('E2eProject.Projects.Project', {
      title: 'Field note', slug: 'field-note', introduction: '<p>A text with a source.</p>', client_id: client, status: 'draft', language: 'en',
    })
    await page.goto(`/admin/projects/projects/update/${project}`)
    await syncLV(page)
    await page.locator('[data-footnote-field="introduction"] .tiptap').click()
    await page.getByRole('button', { name: 'Add footnote', exact: true }).click()
    const drawer = page.locator('.block-slot-drawer.visible')
    await expect(drawer.locator('.tiptap')).toBeFocused()
    await drawer.locator('.tiptap').fill('The source.')
    const uid = await drawer.locator('.block[data-block-type="module"]').getAttribute('data-block-uid')
    await drawer.getByRole('button', { name: 'Done', exact: true }).click()
    await save(page)

    await page.goto(`/admin/projects/projects/update/${project}?block=${uid}`)
    await expect(drawer.locator(`#base-block-${uid}`)).toHaveClass(/is-deep-linked/)
    await expect(drawer.locator(`#base-block-${uid}`)).toBeInViewport()
    await expect(drawer.getByRole('heading', { name: 'Footnote', exact: true })).toBeVisible()
  })

  test('a dialog brings the page back to the control that opened it, unless a block has been gone to', async ({ page }) => {
    await openEditor(page)
    const plus = page.locator('.blocks-wrapper > .blocks-content > .block-plus-wrapper button.block-plus')
    await plus.click()
    await expect(page.getByRole('button', { name: '05 LIVE PREVIEW TEST' })).toBeVisible()
    await page.evaluate(() => window.scrollTo(0, 0))
    await expect(plus).not.toBeInViewport()
    await page.keyboard.press('Escape')
    await expect(plus).toBeFocused()
    await expect(plus).toBeInViewport()
  })

  test('a colleague who leaves while the connection is lost is not drawn again', async ({ page, secondUserPage }) => {
    await routeLiveSocket(page)
    await openEditor(page)
    await secondUserPage.goto('/admin/pages/update/1')
    await syncLV(secondUserPage)
    await nameField(secondUserPage).click()
    // The outermost block around the field carries it.
    const theirs = page.locator('.block[data-block-presence-user]')
    await expect(theirs).toHaveCount(1)

    await dropConnection(page)
    await expect(theirs).toHaveCount(0)
    await secondUserPage.goto('/admin')
    await syncLV(secondUserPage)
    await restoreConnection(page)
    await expect(nameField(page)).toBeVisible()
    await expect(theirs).toHaveCount(0)
  })

  test('a colleague who stays is seen again when a lost connection is back, without moving', async ({ page, secondUserPage }) => {
    await routeLiveSocket(page)
    await routeLiveSocket(secondUserPage)
    await openEditor(page)
    await secondUserPage.goto('/admin/pages/update/1')
    await syncLV(secondUserPage)
    await nameField(secondUserPage).click()
    const theirs = page.locator('.block[data-block-presence-user]')
    await expect(theirs).toHaveCount(1)

    await dropConnection(page)
    await expect(theirs).toHaveCount(0)
    await restoreConnection(page)
    await expect(theirs).toHaveCount(1)

    // Their own connection lost and back is a new process on the server.
    await dropConnection(secondUserPage)
    await expect(theirs).toHaveCount(0)
    await restoreConnection(secondUserPage)
    await expect(theirs).toHaveCount(1)
  })

  test('an entry field is free again when who was in it left while the connection was lost', async ({ page, secondUserPage }) => {
    await routeLiveSocket(page)
    await openEditor(page)
    await secondUserPage.goto('/admin/pages/update/1')
    await syncLV(secondUserPage)
    const title = at => at.locator('input[name="page[title]"]')
    const field = page.locator('.field-wrapper').filter({ has: title(page) })
    await title(secondUserPage).click()
    await expect(field).toHaveClass(/field-locked/)

    // Still in it: locked all along, and after
    await dropConnection(page)
    await expect(field).toHaveClass(/field-locked/)
    await restoreConnection(page)
    await expect(field).toHaveClass(/field-locked/)

    await dropConnection(page)
    await secondUserPage.goto('/admin')
    await syncLV(secondUserPage)
    await restoreConnection(page)
    await expect(field).not.toHaveClass(/field-locked/)
  })
})
