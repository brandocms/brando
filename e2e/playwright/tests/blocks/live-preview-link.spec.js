import { test, expect } from '../../test-support/setupAuth'
import { getPreviewFrame, syncLV, waitForPreviewReady, withRealMotion } from '../../utils'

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
  await expect(page.locator('.live-preview')).toHaveCSS('width', page.viewportSize().width === 390 ? '390px' : '375px')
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
  await heading.hover()
  await expect(outline(frame)).toHaveAttribute('data-block-uid', uid)
  // Move across the frame boundary. Jumping directly to the toolbar
  // with hover() skips Chromium's pointerleave on a sandboxed iframe.
  const toolbar = await link(page).boundingBox()
  await page.mouse.move(toolbar.x + 8, toolbar.y + 8, { steps: 14 })
  await expect(outline(frame)).toHaveCount(0)
  await expect(nameField(page)).toBeHidden()
  await heading.click()
  await expect(nameField(page)).toBeFocused()
  await syncLV(page)
  await expect(nameField(page)).toBeInViewport()
  for (const block of [container, team, member(page)]) {
    await expect(block.locator('..')).not.toHaveClass(/collapsed/)
  }
  await expect(frame.locator('[b-tpl="team-section"] [b-tpl="team-member"]')).toBeVisible()
  await expect(outline(frame)).toHaveAttribute('data-block-uid', uid)

  await expect(article.locator('..')).toHaveClass(/collapsed/)
  await frame.locator('[b-tpl="rich-text"] .intro').click()
  await expect(article.locator('..')).not.toHaveClass(/collapsed/)
  const intro = page.locator('[b-editor-tpl="rich-text-article"] .block-vars [contenteditable="true"]')
  await expect(intro).toBeFocused()
  await expect(intro).toBeInViewport()
})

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
  await heading.hover()
  await heading.click()
  await expect(heading).toHaveAttribute('data-clicked', 'yes')
  await expect(nameField(page)).not.toBeFocused()
  await expect(outline(frame)).toHaveCount(0)
  await nameField(page).fill('Ada Lovelace')
  await expect(frame.getByRole('heading', { name: 'Ada Lovelace' })).toBeVisible()
  await expect(outline(frame)).toHaveCount(0)

  await link(page).click()
  await frame.getByRole('heading', { name: 'Ada Lovelace' }).click()
  await expect(nameField(page)).toBeFocused()
  await expect(outline(frame)).toBeVisible()
})

test('a narrow preview leaves the field it opens visible above the toolbar', async ({ page }) => {
  await openEditor(page, { width: 390, height: 844 })
  const frame = await openPreview(page)
  await frame.getByRole('heading', { name: 'John Doe' }).click()
  await expect(nameField(page)).toBeFocused()
  const field = await nameField(page).boundingBox()
  const toolbar = await page.locator('.live-preview-targets').boundingBox()
  expect(field.y).toBeGreaterThan(0)
  expect(field.y + field.height).toBeLessThan(toolbar.y)
  await expect(outline(frame)).toBeInViewport()
})
