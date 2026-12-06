import { test, expect } from '../test-support/setupAuth'
import { syncLV } from '../utils'

test.beforeEach(async ({ page }) => page.setViewportSize({ width: 1440, height: 1000 }))

async function sameHeight(locators, expected) {
  for (const locator of locators) {
    await expect(locator).toBeVisible()
    expect((await locator.boundingBox()).height).toBeCloseTo(expected, 0)
  }
}

// The shared workspace checks of admin-workspaces.spec.js, for the screens
// whose layout these tests already open.
async function inWorkspace(page, heading) {
  await expect(page.getByRole('heading', { level: 1, name: heading, exact: true })).toBeVisible()
  await expect(page.locator('.admin-workspace:not(.drawer)').first()).toBeVisible()
  await expect(page.locator('.phx-error')).toHaveCount(0)
}

async function noOverflow(page) {
  await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth - innerWidth)).toBeLessThanOrEqual(0)
}

test('listing filters align, disclose children by keyboard and retain creators on mobile', async ({ page }, testInfo) => {
  expect((await page.request.post('/e2e/admin-workspace-fixtures')).ok()).toBeTruthy()
  await page.goto('/admin/pages')
  await syncLV(page)
  await inWorkspace(page, 'Pages & Sections')
  const filter = page.locator('.list-tools .filter').first()
  const sort = page.locator('.sorts .simple-dropdown-button')
  await sameHeight([filter, sort], 32)
  expect((await filter.boundingBox()).y).toBeCloseTo((await sort.boundingBox()).y, 0)
  // A status dot is as tall as a capital letter of its label and level with it
  for (const status of await page.locator('.statuses button').all()) {
    const circle = await status.locator('svg').boundingBox()
    const label = status.locator('.label')
    await expect(label).toBeVisible()
    const cap = await label.evaluate(el => {
      const cs = getComputedStyle(el)
      const ctx = document.createElement('canvas').getContext('2d')
      ctx.font = `${cs.fontWeight} ${cs.fontSize} ${cs.fontFamily}`
      return ctx.measureText('H').actualBoundingBoxAscent
    })
    const box = await label.boundingBox()
    expect(circle.height).toBeCloseTo(cap, 0)
    expect(circle.y + circle.height / 2).toBeCloseTo(box.y + box.height / 2, 0)
  }
  // Optical alignment follows visible glyphs, not the label's line-box center.
  await page.locator('.statuses').screenshot({ path: testInfo.outputPath('status-alignment-desktop.png') })
  const home = page.locator('.listing-home [data-icon]')
  await expect(home).toBeVisible()
  expect(await home.evaluate(e => getComputedStyle(e).maskImage)).not.toBe('none')
  const childButton = page.getByTestId('children-button').filter({ visible: true }).first()
  await childButton.focus()
  await page.keyboard.press('Enter')
  await expect(childButton).toHaveAttribute('aria-expanded', 'true')
  // Index's only child is a fragment, which opens as a chip, not a row
  await expect(page.locator('.child-chips .child-chip').first()).toBeVisible()
  // The toggle names what it opens ("1 fragment"): on a wide screen in a
  // summary beside the chevron, on the chevron's line.
  const count = await childButton.locator('xpath=following-sibling::span[contains(@class, "children-summary")]').boundingBox()
  const chevron = await childButton.locator('[data-icon]').boundingBox()
  expect(count.y + count.height / 2).toBeCloseTo(chevron.y + chevron.height / 2, 0)
  await page.screenshot({ path: testInfo.outputPath('pages-expanded-desktop.png'), fullPage: true })
  await page.setViewportSize({ width: 390, height: 844 })
  await noOverflow(page)
  // On a phone the author is a name and a date on the status line; the avatar drops.
  await expect(page.locator('.main-content .listing-creator .name').first()).toBeVisible()
  await expect(page.locator('.child-chips .child-chip').first()).toBeVisible()
  await page.screenshot({ path: testInfo.outputPath('pages-expanded-mobile.png'), fullPage: true })
})

test('menu controls align, keyboard status works and save follows the items', async ({ page }, testInfo) => {
  await page.goto('/admin/config/navigation/menus/update/1')
  await syncLV(page)
  await inWorkspace(page, 'Main menu')
  await page.locator('.form-content > .form-tabs').screenshot({ path: testInfo.outputPath('single-tab-toolbar-desktop.png') })
  const status = page.locator('#menu_status-field-wrapper')
  await sameHeight([page.locator('#menu_title'), page.locator('#menu_key'), status.locator('.multiselect'), page.locator('#menu_language-field-wrapper .multiselect')], 40)
  const row = page.locator('.subform-entry').first()
  // b128cde75 tucks an item's key behind a "Key: …" summary; opened, it must
  // still line up with the row's other fields.
  await row.locator('#menu_items_0_key-disclosure .disclosed-text-summary').click()
  await expect(page.locator('#menu_items_0_key')).toBeFocused()
  // Menu items are an inline subform table: every control is 32px
  const fields = [row.locator('.radios-wrapper.status.compact').first(), page.locator('#menu_items_0_key'), row.locator('.link-preview').first()]
  await sameHeight(fields, 32)
  const labels = await row.locator('.subform-fields > .brando-input:not([data-component="hidden"])').evaluateAll(inputs => inputs.map(input => input.querySelector('.label-wrapper').getBoundingClientRect().y))
  expect(Math.max(...labels) - Math.min(...labels)).toBeLessThanOrEqual(1)
  const compactTrigger = row.locator('.status-trigger').first()
  await compactTrigger.focus()
  await page.keyboard.press('Space')
  await expect(compactTrigger).toHaveAttribute('aria-expanded', 'true')
  await expect(page.locator('#status-dropdown-menu_items_0_status')).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(compactTrigger).toBeFocused()
  await expect(compactTrigger).toHaveAttribute('aria-expanded', 'false')
  await status.getByRole('button', { name: 'Select', exact: true }).press('Enter')
  await status.getByRole('button', { name: 'Draft', exact: true }).press('Enter')
  await expect(status.locator('.select-label')).toHaveText('Draft')
  const save = await page.getByTestId('submit').boundingBox()
  const items = await page.locator('.subform').first().boundingBox()
  expect(save.y - items.y - items.height).toBeCloseTo(24, 0)
  await page.screenshot({ path: testInfo.outputPath('menu-editor-desktop.png'), fullPage: true })
  await page.setViewportSize({ width: 390, height: 844 })
  await noOverflow(page)
  // The table scrolls inside its frame, and the opened key keeps a usable width
  await expect(page.locator('.subform-table-head').getByText('Key')).toBeVisible()
  await expect.poll(async () => (await page.locator('#menu_items_0_key').boundingBox()).width).toBeGreaterThanOrEqual(150)
  await page.screenshot({ path: testInfo.outputPath('menu-editor-mobile.png'), fullPage: true })
})

test('page text and select controls match and toolbar dropdown chevrons are identical', async ({ page }, testInfo) => {
  await page.goto('/admin/pages/update/1')
  await syncLV(page)
  await sameHeight([page.locator('#page_title'), page.locator('#page_uri'), page.locator('.multiselect').filter({ visible: true }).first()], 44)
  const preview = page.locator('.preview-chooser-trigger')
  const saveDropdown = page.getByTestId('split-dropdown-button')
  const previewIcon = preview.locator('.dropdown-chevron')
  const saveIcon = saveDropdown.locator('.dropdown-chevron')
  await sameHeight([previewIcon, saveIcon], 14)
  expect(await previewIcon.evaluate(e => getComputedStyle(e).maskImage)).toBe(await saveIcon.evaluate(e => getComputedStyle(e).maskImage))
  await preview.focus()
  await page.keyboard.press('Enter')
  await expect(page.locator('.preview-choices')).toBeVisible()
  await page.keyboard.press('Escape')
  await expect(preview).toBeFocused()
  await expect(page.locator('.preview-choices')).toHaveCount(0)
  await expect(page.locator('#page_language-field-wrapper .button-edit')).toHaveText('Select')
  await page.locator('#page_language-field-wrapper .button-edit').press('Enter')
  const selectDialog = page.getByRole('dialog', { name: 'Select option' })
  await expect(selectDialog).toBeVisible()
  // The Modal hook takes focus a frame after the dialog appears and only acts
  // on Escape raised from inside it, so pressing before that lands on the
  // opener button and the dialog never closes.
  await expect
    .poll(() => selectDialog.evaluate(el => el.contains(document.activeElement)))
    .toBe(true)
  await page.keyboard.press('Escape')
  await expect(page.locator('#page_language-field-wrapper .button-edit')).toHaveText('Select')
  await saveDropdown.press('Enter')
  await expect(page.getByTestId('split-dropdown-content')).toBeVisible()
  await saveDropdown.press('Enter')
  await page.screenshot({ path: testInfo.outputPath('page-editor-desktop.png'), fullPage: true })
  await page.setViewportSize({ width: 390, height: 844 })
  await noOverflow(page)
  await page.screenshot({ path: testInfo.outputPath('page-editor-mobile.png'), fullPage: true })
})

test('the module editor fits a phone on every tab', async ({ page }, testInfo) => {
  await page.setViewportSize({ width: 390, height: 844 })
  await page.goto('/admin/config/content/modules')
  await syncLV(page)
  await page.getByRole('link', { name: 'Gallery with Controls' }).first().click()
  await expect(page).toHaveURL(/\/admin\/config\/content\/modules\/update\/\d+$/)
  await syncLV(page)

  // A template line longer than the screen scrolls inside the code editor
  const scroller = page.locator('#module_code-code .cm-scroller')
  await expect(scroller).toBeVisible()
  expect(await scroller.evaluate(e => e.scrollWidth > e.clientWidth)).toBe(true)
  await noOverflow(page)

  for (const tab of ['overview', 'variables', 'references', 'datasource']) {
    await page.locator(`[phx-value-tab="${tab}"]`).click()
    await expect(page.locator(`.module-panel[data-tab="${tab}"]`)).toBeVisible()
    await noOverflow(page)
  }

  // The surface tabs go under the layout's heading instead of squeezing it
  await page.locator('[phx-value-tab="variables"]').click()
  await expect(page.locator('.var-layout-panel-head .pill-tabs')).toBeVisible()
  const heading = await page.locator('.var-layout-panel-head h2').first().boundingBox()
  const surfaces = await page.locator('.var-layout-panel-head .pill-tabs').boundingBox()
  expect(surfaces.y).toBeGreaterThan(heading.y + heading.height)
  await page.screenshot({ path: testInfo.outputPath('module-editor-variables-mobile.png'), fullPage: true })

  // A module with blocks on older versions shows its notice above the tabs
  await page.goto('/admin/config/content/modules')
  await syncLV(page)
  await page.getByRole('link', { name: 'Kulturslider' }).first().click()
  await syncLV(page)
  await expect(page.locator('.stale-blocks-notice')).toBeVisible()
  await noOverflow(page)
  await page.screenshot({ path: testInfo.outputPath('module-editor-notice-mobile.png'), fullPage: true })
})

// Every screen the sidebar links to, with alt text and activity, which specs
// in this folder checked at phone width: none scrolls sideways. With the
// workspace fixtures' long titles and media, and activity rows by people,
// agents and jobs: their badges, Compare buttons and proposal links.
test('no admin screen scrolls sideways on a phone', async ({ page }) => {
  test.setTimeout(120000)
  expect((await page.request.post('/e2e/admin-workspace-fixtures')).ok()).toBeTruthy()
  expect((await page.request.post('/e2e/setup_fixtures/activity-actors')).ok()).toBeTruthy()
  const filled = {
    '/admin/config/activity': [
      '.activity-row .activity-kind',
      '.activity-row button[phx-click="compare"]',
      '.activity-row a[href^="/admin/assistant/connected/"]',
    ],
  }
  await page.setViewportSize({ width: 390, height: 844 })
  await page.goto('/admin')
  await syncLV(page)
  const linked = await page.locator('#navigation a[href^="/admin"]').evaluateAll(links => links.map(link => link.getAttribute('href')))
  const screens = [...new Set([...linked, '/admin/assets/images/alt-text', '/admin/config/activity'])]
  expect(screens.length).toBeGreaterThan(20)

  for (const screen of screens) {
    await test.step(screen, async () => {
      await page.goto(screen)
      await syncLV(page)
      for (const selector of filled[screen] ?? []) await expect(page.locator(selector).first()).toBeVisible()
      await expect.soft.poll(() => page.evaluate(() => document.documentElement.scrollWidth - innerWidth), { message: screen }).toBeLessThanOrEqual(0)
    })
  }
})
