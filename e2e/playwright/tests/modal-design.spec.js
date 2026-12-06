import { test, expect } from '../test-support/setupAuth'
import { serverLatency } from '../test-support/latency'
import { syncLV } from '../utils'

test.beforeEach(async ({ page }) => page.setViewportSize({ width: 1440, height: 1000 }))

async function fixture(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

async function linkDestination(page, clientId) {
  // Give this test a distinct routable destination alongside the shared seeds.
  const client = clientId ? { id: clientId } : await fixture(page, 'E2eProject.Projects.Client', { name: 'Link client', slug: 'link-client', status: 'published', language: 'en' })
  return fixture(page, 'E2eProject.Projects.Project', { title: 'Linked Project Alpha', slug: 'linked-project-alpha', introduction: '<p>Link destination.</p>', client_id: client.id, status: 'published', language: 'en' })
}

async function capture(page, modal, testInfo, name) {
  await expect(modal).toBeVisible()
  await page.evaluate(() => document.fonts.ready)
  await expect(async () => {
    const bounds = await modal.locator(':scope > .modal-dialog').evaluate(el => {
      const r = el.getBoundingClientRect()
      return { left: r.left, right: r.right, bottom: r.bottom, viewport: innerWidth, height: innerHeight }
    })
    expect(bounds.left).toBeGreaterThanOrEqual(0)
    expect(bounds.right).toBeLessThanOrEqual(bounds.viewport)
    expect(bounds.bottom).toBeLessThanOrEqual(bounds.height)
  }).toPass()
  if (await modal.locator('.identifier-picker-nav h3').count()) {
    const leftEdges = await modal.evaluate(el => {
      const icon = el.querySelector('.modal-heading-icon').getBoundingClientRect().left
      const modes = el.querySelector('.link-picker-modes .radios-wrapper, .link-picker-modes .form-tab-customs').getBoundingClientRect().left
      const heading = el.querySelector('.identifier-picker-nav h3')
      const headingText = heading.getBoundingClientRect().left + parseFloat(getComputedStyle(heading).paddingLeft)
      return [icon, modes, headingText]
    })
    expect(Math.max(...leftEdges) - Math.min(...leftEdges)).toBeLessThanOrEqual(0.1)
  }
  await page.screenshot({ path: testInfo.outputPath(`${name}-desktop.png`) })
  await page.setViewportSize({ width: 390, height: 844 })
  // The page settles in the frames after a resize, so poll the measurement
  await expect.poll(() => modal.evaluate(el => {
    const body = el.querySelector(':scope > .modal-dialog > .modal-content > .modal-body')
    return body.scrollWidth - body.clientWidth
  })).toBeLessThanOrEqual(1)
  await expect(modal.locator(':scope > .modal-dialog > .modal-content > .modal-footer')).toBeInViewport()
  await page.screenshot({ path: testInfo.outputPath(`${name}-mobile.png`) })
  if (await modal.locator('.identifier-picker-details').count()) {
    await modal.locator('.identifier-picker-details').scrollIntoViewIfNeeded()
    await page.screenshot({ path: testInfo.outputPath(`${name}-mobile-details.png`) })
    // The content navigation must remain clickable after scrolling the sidebar
    // into view; on mobile the search field must not float over it.
    await modal.locator('.identifier-picker-nav button.is-selected').click()
  }
  await page.setViewportSize({ width: 1440, height: 1000 })
}

test('link picker aligns metadata and keeps the selected content through parent updates', async ({ page }, testInfo) => {
  await page.goto('/admin/config/navigation/menus/update/1')
  await syncLV(page)
  await linkDestination(page)
  await page.locator('#menu_items_0_link_0_identifier_id-field-base .link-preview').click()
  const modal = page.locator('#var-menu_items_0_link_0-link-config')
  // The modal renders inside the menu item's table cell, whose rules hide a
  // field's label (the column heading carries it) and its help text; they
  // must stop at the modal. getByLabel finds a visually hidden label too,
  // and toBeVisible passes its 1px box, so measure the label.
  const shown = async (scope, text) => {
    const name = scope.locator('label.control-label > span:first-child').filter({ hasText: new RegExp(`^${text}$`) })
    await expect(name).toBeVisible()
    await expect.poll(async () => (await name.locator('xpath=..').boundingBox())?.width ?? 0).toBeGreaterThan(10)
  }
  for (const text of ['URL', 'Link text', 'Open link in new window/tab']) await shown(modal.locator('.link-picker-url'), text)
  // The modal spaces its fields as it does elsewhere (the menu form is a
  // settings workspace, whose fields take their spacing from the form's rows)
  await expect(modal.locator('.link-picker-url > .field-wrapper').first()).toHaveCSS('margin-bottom', '20px')
  await modal.getByLabel('Content', { exact: true }).check()
  await shown(modal.locator('.identifier-picker-details'), 'Link text')
  await modal.getByRole('button', { name: /All content/ }).click()
  await expect(modal.getByRole('button', { name: /All content/ })).toHaveAttribute('aria-pressed', 'true')
  // The filter is client-side: the Brando.SelectFilter hook toggles
  // `.filter-hidden` on each `.identifier`, so that class has to actually hide
  // them. It did not while the rule lived nested under the multiselect
  // options, which left the filter input inert.
  const filter = modal.locator('.identifier-picker-results input')
  const identifiers = modal.locator('.identifier-options .identifier')
  const noResults = modal.locator('.identifier-options .no-results')
  await filter.fill('linked project')
  await expect(modal.locator('.identifier-options .identifier:visible')).toHaveCount(1)
  await expect(identifiers.filter({ visible: true })).toHaveAttribute('data-label', /^Linked Project Alpha/)
  await expect(modal.locator('[id$="-result-count"]')).toHaveText('1')
  await modal.getByLabel('Link text', { exact: true }).fill('Pending link text')
  await syncLV(page)
  await expect(modal.locator('.identifier-options .identifier:visible')).toHaveCount(1)
  await expect(modal.locator('[id$="-result-count"]')).toHaveText('1')
  // A term matching nothing hides every row and shows the empty state
  await filter.fill('zzz-no-such-identifier-zzz')
  await expect(identifiers.filter({ visible: true })).toHaveCount(0)
  await expect(noResults).toBeVisible()
  // Clearing restores the full list
  await modal.getByRole('button', { name: 'Clear filter', exact: true }).click()
  await expect(identifiers.filter({ visible: true })).toHaveCount(await identifiers.count())
  await expect(noResults).not.toBeVisible()
  const cases = modal.locator('.identifier-picker-nav button', { hasText: 'Cases' })
  await cases.click()
  await expect(cases).toHaveClass(/\bis-selected\b/)
  const selected = modal.locator('.identifier-options .identifier').filter({ hasText: 'Linked Project Alpha' })
  await selected.click()
  await syncLV(page)
  await expect(modal.locator('.identifier-picker-details h4')).toHaveText('Linked Project Alpha')
  await expect(modal.locator('.identifier-destination')).toHaveText('/project/linked-project-alpha')
  await expect(modal.locator('.modal-person')).toContainText('Creator')
  const alignment = await modal.locator('.modal-metadata').evaluate(el => {
    const values = [el.querySelector('dd > span'), el.querySelector('.modal-status > span')].map(e => e.getBoundingClientRect())
    return Math.abs(values[0].top - values[1].top)
  })
  expect(alignment).toBeLessThanOrEqual(0.1)
  const sidebar = modal.locator('.identifier-picker-details')
  await expect(sidebar.locator('.modal-metadata > div').last().locator('dd > time')).toHaveText(/\d{2}:\d{2}$/)
  await expect(sidebar.locator('.identifier-destination-heading')).toHaveCSS('gap', '4px')
  await expect(sidebar.locator('.modal-metadata')).toHaveCSS('margin-top', '16px')
  await expect(sidebar.locator('.person-copy')).toHaveCSS('gap', '8px')
  await modal.getByLabel('Link text', { exact: true }).fill('Featured project')
  await syncLV(page)
  await expect(modal.locator('.identifier-picker-details h4')).toHaveText('Linked Project Alpha')
  await capture(page, modal, testInfo, 'link-picker')
  await modal.getByRole('button', { name: 'Done', exact: true }).click()
  await page.getByTestId('submit').click()
  await expect(page).toHaveURL('/admin/config/navigation/menus')
  await page.goto('/admin/config/navigation/menus/update/1')
  await syncLV(page)
  await page.locator('#menu_items_0_link_0_identifier_id-field-base .link-preview').click()
  await expect(modal.getByLabel('Link text', { exact: true })).toHaveValue('Featured project')
  await expect(modal.locator('.identifier-picker-details h4')).toHaveText('Linked Project Alpha')
})

test('variable sections retain edits and Escape closes only the nested picker', async ({ page }, testInfo) => {
  await page.goto('/admin/config/content/modules')
  await page.getByRole('button', { name: 'Create new', exact: true }).click()
  await syncLV(page)
  await page.getByRole('tab', { name: /^Variables/ }).click()
  await page.getByRole('button', { name: 'Add variable', exact: true }).click()
  await page.getByRole('button', { name: /^Link / }).click()
  const modal = page.locator('#module-default-var-0')
  await modal.getByLabel('Key', { exact: true }).fill('project_link')
  await modal.getByLabel('Label (English)', { exact: true }).fill('Project link')
  await syncLV(page)
  await capture(page, modal, testInfo, 'variable-editor')
  await modal.getByRole('tab', { name: 'Default value', exact: true }).click()
  const opener = modal.locator('.link-preview').filter({ visible: true })
  await opener.click()
  const nested = modal.locator('.modal--picker')
  await expect(nested).toBeVisible()
  await nested.getByRole('textbox', { name: 'URL', exact: true }).fill('https://example.com/project')
  await syncLV(page)
  await page.keyboard.press('Escape')
  await expect(nested).not.toBeVisible()
  await expect(modal).toBeVisible()
  await expect(opener).toBeFocused()
  await modal.getByRole('tab', { name: 'Definition', exact: true }).click()
  await expect(modal.getByLabel('Label (English)', { exact: true })).toHaveValue('Project link')
  const tab = modal.getByRole('tab', { name: 'Definition', exact: true })
  await tab.focus()
  await tab.press('ArrowDown')
  await expect(modal.getByRole('tab', { name: 'Default value', exact: true })).toBeFocused()
  await expect(modal.getByRole('tab', { name: 'Default value', exact: true })).toHaveAttribute('aria-selected', 'true')
  await opener.click()
  await expect(nested.getByRole('textbox', { name: 'URL', exact: true })).toHaveValue('https://example.com/project')
})

// Driven in Norwegian, at real speed: the modal closes before a slow server
// answers, and the fields keep their values when it is opened again.
test('block configuration keeps its fields through a local close and keeps advanced actions separate', async ({ page }, testInfo) => {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  await page.emulateMedia({ reducedMotion: 'no-preference' })
  const latency = await serverLatency(page)
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.getByRole('button', { name: 'Legg til blokk', exact: true }).last().click()
  await page.getByRole('button', { name: 'Konfigvariabler', exact: true }).click()
  await syncLV(page)
  await page.evaluate(() => document.body.removeAttribute('data-env'))
  const block = page.locator('.entry-block [data-block-uid]').first()
  const open = async () => {
    await block.locator('.block-action-dropdown > .block-action').first().click()
    await block.locator('.block-action-dropdown-content').getByRole('button', { name: 'Konfigurer', exact: true }).click()
  }
  await open()
  const modal = page.locator('.modal.visible')
  await modal.getByLabel('Beskrivelse av blokk', { exact: true }).fill('Keep this description')
  await modal.getByLabel('Config note', { exact: true }).fill('Keep this setting')
  await syncLV(page)
  await capture(page, modal, testInfo, 'block-configuration')
  await modal.getByRole('tab', { name: 'Avansert', exact: true }).click()
  await expect(modal.getByRole('button', { name: 'Hent manglende variabler', exact: true })).toBeVisible()
  await page.screenshot({ path: testInfo.outputPath('block-advanced-desktop.png') })
  await modal.getByRole('tab', { name: 'Innstillinger', exact: true }).click()
  await expect(modal.getByLabel('Config note', { exact: true })).toHaveValue('Keep this setting')

  latency.set(1500)
  await modal.getByRole('button', { name: 'Ferdig', exact: true }).click()
  await expect(modal).toBeHidden({ timeout: 700 })
  latency.set(0)
  await syncLV(page)
  await open()
  await expect(modal.getByLabel('Beskrivelse av blokk', { exact: true })).toHaveValue('Keep this description')
  await expect(modal.getByLabel('Config note', { exact: true })).toHaveValue('Keep this setting')
})

test('transfer summary keeps content and recipient visible on a shaded surface', async ({ page }, testInfo) => {
  const client = await page.request.post('/__e2e/db/factory', { data: { schema: 'E2eProject.Projects.Client', attributes: { name: 'Transfer client', slug: 'transfer-client', language: 'en', status: 'published' }, creator_id: 2, fields: ['id'] } })
  expect(client.ok(), await client.text()).toBeTruthy()
  const { id: clientId } = await client.json()
  for (const [schema, attributes] of [
    ['Brando.Pages.Page', { title: 'Transfer page', uri: 'transfer-page', language: 'en', status: 'draft' }],
    ['E2eProject.Projects.Project', { title: 'Transfer project', slug: 'transfer-project', client_id: clientId, language: 'en', status: 'draft' }]
  ]) {
    const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 2, fields: ['id'] } })
    expect(response.ok(), await response.text()).toBeTruthy()
  }
  await page.goto('/admin/users')
  await syncLV(page)
  const row = page.locator('.list-row').filter({ hasText: 'editor@brandocms.com' })
  await row.getByTestId('circle-dropdown-button').click()
  await row.getByRole('button', { name: 'Delete user', exact: true }).click()
  const modal = page.locator('#transfer-content-modal')
  await modal.getByRole('button', { name: 'Select user...' }).click()
  await modal.locator('.transfer-user-option').filter({ hasText: 'Brando Admin' }).click()
  await expect(modal.locator('.transfer-content-summary tbody tr')).toHaveCount(4)
  await expect(modal.locator('.transfer-content-summary tfoot')).toHaveText('Total5')
  await expect(modal.locator('.transfer-content-summary')).toHaveCSS('background-color', 'rgb(251, 252, 250)')
  await expect(modal.getByRole('button', { name: 'Transfer & Delete', exact: true })).toBeEnabled()
  await capture(page, modal, testInfo, 'transfer-delete')
  await modal.getByRole('button', { name: 'Cancel', exact: true }).click()
  await expect(modal).toBeHidden()
  await expect(row).toBeVisible()
  // This dialog stays mounted and the server opens it again. The previous
  // local exit must not leave a sticky hide over the next server open.
  await row.getByTestId('circle-dropdown-button').click()
  await row.getByRole('button', { name: 'Delete user', exact: true }).click()
  await expect(modal).toBeVisible()
  await modal.getByRole('button', { name: 'Cancel', exact: true }).click()
  await expect(modal).toBeHidden()
})

test('rich-text link picker applies, cancels and removes links', async ({ page }, testInfo) => {
  const client = await fixture(page, 'E2eProject.Projects.Client', { name: 'Modal client', slug: 'modal-client', status: 'published', language: 'en' })
  const project = await fixture(page, 'E2eProject.Projects.Project', { title: 'Link dialog', slug: 'link-dialog', introduction: '<p>View the project</p>', client_id: client.id, status: 'draft', language: 'en' })
  await page.goto(`/admin/projects/projects/update/${project.id}`)
  await syncLV(page)
  await linkDestination(page, client.id)
  const editor = page.locator('[data-footnote-field="introduction"] .tiptap[contenteditable=true]')
  await editor.click()
  await editor.press('ControlOrMeta+a')
  await page.getByRole('group', { name: 'Introduction', exact: true }).getByRole('button', { name: 'Link', exact: true }).click()
  const modal = page.locator('#tiptap-link-dialog')
  await modal.getByRole('textbox', { name: 'Destination', exact: true }).fill('https://example.com/project')
  await modal.getByRole('button', { name: 'Apply link', exact: true }).click()
  await expect(modal).not.toBeVisible()
  await expect(editor.locator('a')).toHaveAttribute('href', 'https://example.com/project')
  await page.getByRole('group', { name: 'Introduction', exact: true }).getByRole('button', { name: 'Link', exact: true }).click()
  await modal.getByRole('button', { name: 'Content', exact: true }).click()
  await modal.locator('.identifier-picker-nav button').filter({ hasText: 'Cases' }).click()
  await modal.locator('.identifier-options .identifier').filter({ hasText: 'Linked Project Alpha' }).click()
  await expect(modal.locator('.identifier-picker-details h4')).toHaveText('Linked Project Alpha')
  await expect(modal.locator('.identifier-destination')).toHaveText('/project/linked-project-alpha')
  await capture(page, modal, testInfo, 'rich-text-link')
  await modal.getByRole('button', { name: 'Cancel', exact: true }).click()
  await expect(editor.locator('a')).toHaveAttribute('href', 'https://example.com/project')
  await page.getByRole('group', { name: 'Introduction', exact: true }).getByRole('button', { name: 'Link', exact: true }).click()
  await expect(modal.getByRole('textbox', { name: 'Destination', exact: true })).toHaveValue('https://example.com/project')
  await modal.getByRole('button', { name: 'Remove link', exact: true }).click()
  await expect(editor.locator('a')).toHaveCount(0)
})
