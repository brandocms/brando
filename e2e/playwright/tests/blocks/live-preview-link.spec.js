import { test, expect } from '../../test-support/setupAuth'
import { clickPreviewContent, getPreviewFrame, hoverPreviewContent, setPreviewDevice, syncLV, toggleLivePreview, waitForPreviewReady, withRealMotion } from '../../utils'

const member = page => page.locator('.block[data-block-type="module_entry"]')
const nameField = page => member(page).getByLabel('Name', { exact: true })
const link = page => page.getByRole('button', { name: 'Koble forhåndsvisningen til blokkredigeringen' })
const outline = frame => frame.locator('.brando-preview-highlight')

async function openEditor(page, viewport = { width: 1440, height: 1000 }) {
  for (const fixture of ['linked-preview', 'admin-language-no']) {
    const response = await page.request.post(`/e2e/setup_fixtures/${fixture}`)
    expect(response.ok()).toBeTruthy()
  }
  await page.setViewportSize(viewport)
  await page.goto('/admin/pages/update/1')
  await syncLV(page)
  await expect(nameField(page)).toHaveValue('John Doe')
}

async function openPreview(page) {
  await page.locator('.live-preview-toggle').click()
  await page.locator('.preview-choice').first().click()
  await waitForPreviewReady(page)
  await expect(link(page)).toHaveAttribute('aria-pressed', 'true')
  const frame = getPreviewFrame(page)
  await expect(frame.locator('[b-tpl="team-member"][data-lp-key]')).toBeVisible()
  // In the mobile view the nested entry starts below the fold.
  await page.getByRole('button', { name: '375px' }).click()
  const width = page.viewportSize().width
  await expect(page.locator('.live-preview')).toHaveCSS('width', width <= 767 ? `${width}px` : '375px')
  return frame
}

test('hover and click pick the innermost block and open its collapsed path to the first field', async ({ page }) => {
  await withRealMotion(page)
  await openEditor(page)
  const container = page.locator('.block[data-block-type="container"]')
  const article = container.locator('.block[data-block-type="module"]').filter({ has: page.locator('[b-editor-tpl="rich-text-article"]') })
  const team = container.locator('[data-module-multi] .block[data-block-type="module"]')
  const uid = await member(page).getAttribute('data-block-uid')
  for (const block of [article, member(page), team, container]) {
    await block.locator(':scope > form > .block-toolbar label.toggler').click()
    await syncLV(page)
    await expect(block.locator('..')).toHaveClass(/collapsed/)
  }

  await page.evaluate(() => window.scrollTo(0, 0))
  const frame = await openPreview(page)
  const heading = frame.getByRole('heading', { name: 'John Doe' })
  await hoverPreviewContent(heading)
  await expect(outline(frame)).toHaveAttribute('data-block-uid', uid)
  // Move across the frame boundary. Jumping directly to the toolbar
  // with hover() skips Chromium's pointerleave on a sandboxed iframe.
  const toolbar = await link(page).boundingBox()
  await page.mouse.move(toolbar.x + 8, toolbar.y + 8, { steps: 14 })
  await expect(outline(frame)).toHaveCount(0)
  await expect(nameField(page)).toBeHidden()
  await clickPreviewContent(heading)
  await expect(nameField(page)).toBeFocused()
  await syncLV(page)
  await expect(nameField(page)).toBeInViewport()
  for (const block of [container, team, member(page)]) {
    await expect(block.locator('..')).not.toHaveClass(/collapsed/)
  }
  await expect(frame.locator('[b-tpl="team-section"] [b-tpl="team-member"]')).toBeVisible()
  await expect(outline(frame)).toHaveAttribute('data-block-uid', uid)

  await expect(article.locator('..')).toHaveClass(/collapsed/)
  await clickPreviewContent(frame.locator('[b-tpl="rich-text"] .intro'))
  await expect(article.locator('..')).not.toHaveClass(/collapsed/)
  const intro = page.locator('[b-editor-tpl="rich-text-article"] .block-vars [contenteditable="true"]')
  await expect(intro).toBeFocused()
  await expect(intro).toBeInViewport()
})

for (const field of ['Tittel', 'Role']) {
  test(`moving to ${field} during expansion supersedes the preview click`, async ({ page }) => {
    await withRealMotion(page)
    await openEditor(page)
    const wrapper = member(page).locator('..')
    await member(page).locator(':scope > form > .block-toolbar label.toggler').click()
    await expect(nameField(page)).toBeHidden()
    const frame = await openPreview(page)
    const next = page.getByLabel(field, { exact: true })
    await clickPreviewContent(frame.getByRole('heading', { name: 'John Doe' }))
    await expect(wrapper).toHaveAttribute('data-block-motion', 'true')
    if (field === 'Tittel') await next.click()
    else await next.focus()
    await expect(wrapper).not.toHaveAttribute('data-block-motion')
    await expect(next).toBeFocused()
  })
}

test('a short landscape preview scrolls a distant block into the visible part of the frame', async ({ page }) => {
  await openEditor(page, { width: 667, height: 375 })
  const frame = await openPreview(page)
  const rendered = frame.locator('[b-tpl="team-member"]')
  // Leave enough content after the target that the end of the page cannot clamp the scroll.
  await frame.locator('main').evaluate(el => { el.style.paddingBottom = '100vh' })
  await expect(rendered).not.toBeInViewport()
  await nameField(page).focus()
  await expect(outline(frame)).toHaveAttribute('data-block-uid', await member(page).getAttribute('data-block-uid'))
  await expect(rendered).toBeInViewport()
})

test('switching fields keeps the visible bottom of a tall block in place', async ({ page }) => {
  await openEditor(page)
  const frame = await openPreview(page)
  const rendered = frame.locator('[b-tpl="team-member"]')
  const position = await rendered.evaluate(el => {
    el.style.height = '150vh'
    el.style.marginBottom = '100vh'
    window.scrollBy(0, el.getBoundingClientRect().bottom - 100)
    return window.scrollY
  })
  await expect(rendered).toBeInViewport()
  // Wait for the focus message to reach the iframe before comparing scroll positions.
  await rendered.evaluate(el => {
    let count = 0
    window.addEventListener('message', event => {
      const { type, uid, scroll } = event.data || {}
      if (type === 'link-blocks' && scroll && uid === el.dataset.lpKey.split(':')[0]) el.dataset.refocused = ++count
    })
  })
  // Click the part in view without Playwright scrolling to the middle.
  const box = await rendered.boundingBox()
  await page.mouse.click(box.x + box.width / 2, box.y + box.height - 50)
  await expect(nameField(page)).toBeFocused()
  await expect(rendered).toHaveAttribute('data-refocused', '1')
  expect(await rendered.evaluate(() => window.scrollY)).toBe(position)

  await member(page).getByLabel('Role', { exact: true }).focus()
  await expect(rendered).toHaveAttribute('data-refocused', '2')
  expect(await rendered.evaluate(() => window.scrollY)).toBe(position)
})

async function nestedLiquid(page, code, type = 'string', copies = 1) {
  const name = 'Nested preview'
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'Brando.Content.Module', creator_id: 1, fields: ['id'],
      attributes: {
        name: { en: name, no: name }, namespace: { en: '05 LIVE PREVIEW TEST', no: '05 LIVE PREVIEW TEST' },
        help_text: { en: name }, class: 'nested-preview', type: 'liquid', code,
        multi: false, datasource: false, refs: [],
        vars: [{ type, key: 'label', label: 'Preview label', value: 'Nested label', placement: 'content', width: 'full' }],
      },
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Title', { exact: true }).fill(name)
  await page.getByLabel('URI', { exact: true }).fill('nested-preview')
  await page.getByRole('button', { name: 'Add block', exact: true }).click()
  await page.getByRole('button', { name: 'Container', exact: true }).click()
  for (let i = 0; i < copies; i++) {
    await page.locator('[data-block-type="container"] .block-plus').first().click()
    await page.getByRole('button', { name, exact: true }).click()
    await syncLV(page)
  }
  await toggleLivePreview(page)
  await waitForPreviewReady(page)
  await setPreviewDevice(page, 'mobile')
  await expect(page.locator('.live-preview')).toHaveCSS('width', '375px')
  const frame = getPreviewFrame(page)
  await expect(frame.locator('main [data-lp-key]').first()).toBeVisible()
  return frame
}

test('hover and click distinguish bare Liquid siblings from their shared container', async ({ page }) => {
  const frame = await nestedLiquid(page, '{{ label }}', 'string', 2)
  const parent = frame.getByText('Nested label')
  const points = await parent.evaluate(el => {
    const box = el.getBoundingClientRect()
    return [...el.childNodes].filter(node => node.nodeValue?.includes('Nested label')).map(text => {
      const range = document.createRange()
      range.selectNodeContents(text)
      const rect = range.getBoundingClientRect()
      return { x: rect.left - box.left + rect.width / 2, y: rect.top - box.top + rect.height / 2 }
    })
  })
  const fields = page.getByLabel('Preview label', { exact: true })
  const uids = await fields.evaluateAll(inputs => inputs.map(el => el.closest('.block').dataset.blockUid))
  const container = await page.locator('.block[data-block-type="container"]').getAttribute('data-block-uid')
  await hoverPreviewContent(parent, { position: { x: 320, y: points[0].y } })
  await expect(outline(frame)).toHaveAttribute('data-block-uid', container)
  for (const i of [0, 1]) {
    await hoverPreviewContent(parent, { position: points[i] })
    await expect(outline(frame)).toHaveAttribute('data-block-uid', uids[i])
  }
  await clickPreviewContent(parent, { position: points[1] })
  await expect(fields.nth(1)).toBeFocused()
})

test('a link variable is an editable field', async ({ page }) => {
  const frame = await nestedLiquid(page, '<p>Link destination</p>', 'link')
  await clickPreviewContent(frame.getByText('Link destination'))
  await expect(page.locator('.variable .link-preview')).toBeFocused()
})

const localEmbed = '<iframe srcdoc="<input type=checkbox>" width="300" height="150"></iframe>'
test('hover follows sibling top-level embeds with the same pointer target', async ({ page }) => {
  const frame = await nestedLiquid(page, localEmbed, 'string', 2)
  const embeds = frame.locator('main iframe')
  await hoverPreviewContent(frame.locator('main'))
  const uids = await page.getByLabel('Preview label', { exact: true }).evaluateAll(inputs =>
    inputs.map(el => el.closest('.block').dataset.blockUid))
  for (const i of [0, 1]) {
    await expect(embeds.nth(i)).toHaveCSS('pointer-events', 'none')
    await expect(embeds.nth(i)).toBeInViewport()
    const box = await embeds.nth(i).boundingBox()
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2, { steps: 8 })
    await expect(outline(frame)).toHaveAttribute('data-block-uid', uids[i])
  }
})

for (const [kind, code] of [['wrapped', `<div>${localEmbed}</div>`], ['top-level', localEmbed]]) {
  test(`a ${kind} embedded frame selects its module only while linked`, async ({ page }) => {
    const frame = await nestedLiquid(page, code)
    const embed = frame.locator('main iframe')
    await hoverPreviewContent(frame.locator('main'))
    const checkbox = frame.frameLocator('main iframe').getByRole('checkbox')
    await expect(checkbox).toBeVisible()
    const field = page.getByLabel('Preview label', { exact: true })
    const uid = await field.evaluate(el => el.closest('.block').dataset.blockUid)
    await expect(embed).toBeInViewport()
    const box = await embed.boundingBox()
    const x = box.x + box.width / 2
    const y = box.y + box.height / 2
    await page.mouse.move(x, y, { steps: 8 })
    await expect(outline(frame)).toHaveAttribute('data-block-uid', uid)
    await page.mouse.click(x, y)
    await expect(field).toBeFocused()
    await page.locator('.live-preview-link').click()
    await checkbox.check()
    await expect(checkbox).toBeChecked()
  })
}

test('field focus scrolls the preview and its outline follows a nested block patch', async ({ page }) => {
  await openEditor(page)
  const frame = await openPreview(page)
  const rendered = frame.locator('[b-tpl="team-member"]')
  const uid = await member(page).getAttribute('data-block-uid')
  await expect(rendered).not.toBeInViewport()
  await nameField(page).focus()
  await expect(outline(frame)).toHaveAttribute('data-block-uid', uid)
  await expect(rendered).toBeInViewport()

  // Reject both a different window on the admin origin and the parent
  // window on a different origin. Neither can switch off the editor's link.
  await rendered.evaluate(() => {
    const data = { source: 'brando-admin', type: 'link-blocks', enabled: false }
    window.dispatchEvent(new MessageEvent('message', { data, source: window, origin: location.origin }))
    window.dispatchEvent(new MessageEvent('message', { data, source: window.parent, origin: 'https://example.org' }))
  })
  await expect(outline(frame)).toHaveAttribute('data-block-uid', uid)

  const height = await rendered.evaluate(el => el.getBoundingClientRect().height)
  const longer = 'John Doe and the rest of our development and design team'
  await nameField(page).fill(longer)
  await expect(rendered.getByRole('heading')).toHaveText(longer)
  expect(await rendered.evaluate(el => el.getBoundingClientRect().height)).toBeGreaterThan(height)
  await expect(outline(frame)).toHaveAttribute('data-block-uid', uid)
  await expect.poll(() => rendered.evaluate(el => {
    const block = el.getBoundingClientRect()
    const box = document.querySelector('.brando-preview-highlight')?.getBoundingClientRect()
    return box && box.top <= block.top && box.bottom >= block.bottom
  })).toBe(true)

  // Refresh morphs the body, including the outline drawn outside <main>.
  await rendered.evaluate(() => {
    document.addEventListener('brando:livepreview:patched', event => {
      if (event.detail.type === 'rerender') document.documentElement.dataset.refreshed = 'yes'
    })
  })
  await page.locator('.live-preview-refresh').click()
  await expect(frame.locator('html')).toHaveAttribute('data-refreshed', 'yes')
  await expect(outline(frame)).toHaveAttribute('data-block-uid', uid)

  // A ref's form has its own uid. Its preview belongs to the module.
  const heading = page.locator('.header-block textarea')
  const root = await heading.evaluate(el => el.closest('.block:not(.ref_block)').dataset.blockUid)
  await heading.focus()
  await expect(outline(frame)).toHaveAttribute('data-block-uid', root)
  await expect(frame.getByRole('heading', { name: 'Welcome to Brando!' })).toBeInViewport()
})

test('switching the link off stops hover, click and focus but keeps updates running', async ({ page }) => {
  await openEditor(page)
  const frame = await openPreview(page)
  const heading = frame.getByRole('heading', { name: 'John Doe' })
  await nameField(page).focus()
  await expect(outline(frame)).toBeVisible()
  await link(page).press('Space')
  await expect(link(page)).toHaveAttribute('aria-pressed', 'false')
  await expect(outline(frame)).toHaveCount(0)

  // The site's own click handler gets the event when the link is off.
  await heading.evaluate(el => el.addEventListener('click', () => { el.dataset.clicked = 'yes' }, { once: true }))
  await clickPreviewContent(heading)
  await expect(heading).toHaveAttribute('data-clicked', 'yes')
  await expect(nameField(page)).not.toBeFocused()
  await expect(outline(frame)).toHaveCount(0)
  await nameField(page).fill('Ada Lovelace')
  await expect(frame.getByRole('heading', { name: 'Ada Lovelace' })).toBeVisible()
  await expect(outline(frame)).toHaveCount(0)

  await link(page).click()
  await clickPreviewContent(frame.getByRole('heading', { name: 'Ada Lovelace' }))
  await expect(nameField(page)).toBeFocused()
  await expect(outline(frame)).toBeVisible()
})

test('a narrow preview leaves the field it opens visible above the toolbar', async ({ page }) => {
  // As wide as the page in the preview, which is scaled to fit any other width:
  // Playwright doesn't reckon with that, and points beside what is far down.
  await openEditor(page, { width: 375, height: 844 })
  const frame = await openPreview(page)
  await clickPreviewContent(frame.getByRole('heading', { name: 'John Doe' }))
  await expect(nameField(page)).toBeFocused()
  const field = await nameField(page).boundingBox()
  const toolbar = await page.locator('.live-preview-targets').boundingBox()
  expect(field.y).toBeGreaterThan(0)
  expect(field.y + field.height).toBeLessThan(toolbar.y)
  await expect(outline(frame)).toBeInViewport()
})

async function articleWithNotes(page, moduleName = 'Article with notes') {
  const response = await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')
  expect(response.ok()).toBeTruthy()
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByLabel('Tittel', { exact: true }).fill('Kilder')
  await page.locator('#page_uri').fill('kilder')
  await page.getByRole('button', { name: 'Legg til blokk', exact: true }).click()
  await page.getByRole('button', { name: moduleName, exact: true }).click()
  await syncLV(page)
  return page.locator('.block-slot-drawer.visible')
}

async function previewAfterClosing(page, drawer) {
  await drawer.getByRole('button', { name: 'Ferdig', exact: true }).click()
  await expect(drawer).toHaveCount(0)
  return previewNotes(page)
}

async function previewNotes(page) {
  await page.locator('.live-preview-toggle').click()
  await page.locator('.preview-choice').first().click()
  await waitForPreviewReady(page)
  await setPreviewDevice(page, 'mobile')
  return getPreviewFrame(page)
}

test('clicking a filled image ref focuses its visible configuration button', async ({ page }) => {
  const drawer = await articleWithNotes(page)
  await page.getByRole('button', { name: 'Further reading Rediger blokker · Footnotes' }).click()
  await drawer.getByRole('button', { name: 'Legg til blokk', exact: true }).click()
  await page.getByRole('button', { name: 'Note image', exact: true }).click()
  const picture = drawer.locator('.picture-block .media-field--block:visible')
  await picture.locator('.file-input').setInputFiles('./fixtures/image.jpg')
  await expect(picture.locator('img')).toBeVisible({ timeout: 30000 })
  const frame = await previewAfterClosing(page, drawer)
  await clickPreviewContent(frame.locator('.article-sidebar img'))
  await expect(picture.getByRole('button', { name: 'Konfigurer', exact: true })).toBeFocused()

  // Only Replace and the destructive Remove are still available.
  await picture.locator('.media-field-secondary-actions > .media-button').evaluateAll(buttons => {
    for (const button of buttons) button.disabled = true
  })
  await drawer.getByRole('button', { name: 'Ferdig', exact: true }).click()
  await expect(drawer).toHaveCount(0)
  await clickPreviewContent(frame.locator('.article-sidebar img'))
  await expect(picture.getByRole('button', { name: 'Erstatt', exact: true })).toBeFocused()
})

test('clicking a module endnote opens its closed footnote drawer', async ({ page }) => {
  const drawer = await articleWithNotes(page)
  await page.locator('.tiptap').first().click()
  await page.getByRole('button', { name: 'Legg til fotnote', exact: true }).click()
  const note = drawer.locator('.tiptap')
  await expect(note).toBeFocused()
  await note.fill('En norsk kilde.')
  const frame = await previewAfterClosing(page, drawer)
  await clickPreviewContent(frame.locator('[data-footnote-body]').getByText('En norsk kilde.'))
  await expect(note).toBeFocused()
})

test('a shared endnote opens from its owning text ref even when a copy comes first', async ({ page }) => {
  const name = 'Shared endnotes'
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'Brando.Content.Module', creator_id: 1, fields: ['id'],
      attributes: {
        name: { en: name, no: name }, namespace: { en: '09 NOTES & REGIONS', no: '09 NOTES & REGIONS' },
        help_text: { en: name }, class: 'shared-endnotes', type: 'liquid',
        code: '{% ref refs.intro %}{% ref refs.body %}', multi: false, datasource: false, vars: [],
        refs: ['intro', 'body'].map(ref => ({
          name: ref, description: ref, uid: `notes-${ref}`,
          data: { type: 'text', data: { text: `<p>${ref}</p>`, footnotes: true, footnote_module_set: 'Footnotes' } },
        })),
      },
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  const drawer = await articleWithNotes(page, name)
  const body = page.locator('[data-footnote-ref="body"]')
  const intro = page.locator('[data-footnote-ref="intro"]')
  await body.locator('.tiptap').click()
  await page.getByRole('button', { name: 'Legg til fotnote', exact: true }).click()
  const note = drawer.locator('.tiptap')
  await expect(note).toBeFocused()
  await note.fill('En delt kilde.')
  await drawer.getByRole('button', { name: 'Ferdig', exact: true }).click()
  await expect(drawer).toHaveCount(0)

  await body.locator('.tiptap').click()
  await page.keyboard.press('ControlOrMeta+a')
  await page.keyboard.press('ControlOrMeta+c')
  await intro.locator('.tiptap').click()
  await page.keyboard.press('ControlOrMeta+v')
  const uid = await body.locator('.tiptap-footnote').getAttribute('data-footnote-uid')
  await expect(intro.locator('.tiptap-footnote')).toHaveAttribute('data-footnote-uid', uid)
  const frame = await previewNotes(page)
  await clickPreviewContent(frame.locator('[data-footnote-body]').getByText('En delt kilde.'))
  await expect(note).toBeFocused()
})
