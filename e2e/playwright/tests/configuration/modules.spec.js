import { test, expect } from '../../test-support/setupAuth'
import { seededMedia } from '../../test-support/seededMedia'
import { syncLV } from '../../utils'
import { replies } from '../../test-support/latency'

async function openNewModule(page) {
  await page.goto('/admin/config/content/modules')
  await page.getByRole('button', { name: 'Create new' }).click()
  await syncLV(page)
  await expect(page.getByRole('heading', { name: 'Edit module' })).toBeVisible()
}

// The module editor splits its form across tabs; a panel's fields are hidden
// until its tab is selected.
// Retry until the tab is genuinely selected: a click that lands while the
// LiveView is patching (e.g. right after a var delete re-renders the form) is
// swallowed, and `to_tab/1` silently falls back to :template.
async function openModuleTab(page, name) {
  const tab = page.getByRole('tab', { name: new RegExp(`^${name}`) })
  await expect(async () => {
    await tab.click()
    await expect(tab).toHaveAttribute('aria-selected', 'true')
  }).toPass({ timeout: 15000 })
  await syncLV(page)
}

// Click a line, not the editor box: the page has more than one CodeMirror
// (the SVG field is one too), and a click in the empty area below a short
// document leaves focus on <body>, so the typed replacement goes nowhere.
async function replaceModuleCode(page, code) {
  await openModuleTab(page, 'Template')
  const editor = page.locator('#module_code-code .cm-editor')
  await editor.locator('.cm-line').first().click()
  await expect(editor.locator('.cm-content')).toBeFocused()
  await page.keyboard.down('ControlOrMeta')
  await page.keyboard.press('A')
  await page.keyboard.up('ControlOrMeta')
  await page.keyboard.press('Backspace')
  await page.keyboard.type(code)
}

test('code goes on from where one writes when the answer to what was written first comes late', async ({ page }) => {
  const server = await replies(page)
  await openNewModule(page)
  await replaceModuleCode(page, '<p>One')
  await syncLV(page)
  const code = page.locator('#module_code-code .cm-content')
  // CodeMirror writes the end tag
  await expect(code).toHaveText('<p>One</p>')

  const holds = text => server.received(message => message.includes('phx_reply') && message.includes(text))
  for (const late of [true, false]) {
    server.hold()
    const first = holds(', two')
    await page.keyboard.type(', two')
    await first
    const second = holds(', three')
    await page.keyboard.type(', three')
    // Before the second has been sent, or after it
    if (late) await second
    server.release()
    await expect(page.locator('#module_code-code')).toHaveAttribute('data-value', /, three<\/p>$/)
    await page.keyboard.type(' and on')
    await expect(code).toHaveText(late ? '<p>One, two, three and on</p>' : '<p>One, two, three and on, two, three and on</p>')
    await syncLV(page)
  }
})

test('create a simple text module', async ({ page }) => {
  await openNewModule(page)

  await openModuleTab(page, 'Overview')
  await page.locator('input[name="module[name][en]"]').fill('New text module')
  await page.locator('input[name="module[namespace][en]"]').fill('general')
  await page.locator('textarea[name="module[help_text][en]"]').fill('Helpful text')

  await openModuleTab(page, 'References')
  await page.getByRole('button', { name: 'Add reference' }).click()
  await page.getByRole('button', { name: 'Text Rich, editable body content' }).click()

  const refModal = page.locator('#module-default-ref-0')
  await expect(refModal).toBeVisible()
  await refModal.getByLabel('Template name').fill('text')
  await refModal.getByRole('textbox', { name: 'Default text and preview', exact: true }).fill('Tekst')
  const extensions = refModal.locator('[id$="extensions-field-wrapper"]')
  await extensions.getByRole('button', { name: 'Select', exact: true }).click()
  const options = page.getByRole('dialog', { name: 'Select options', exact: true })
  await options.getByRole('checkbox', { name: /Color$/ }).click()
  await options.getByRole('button', { name: 'OK', exact: true }).click()
  // `open` on <details> is client state, so a patch arriving after the summary
  // click re-renders the element closed and the presets never appear. Let the
  // extension selection settle first, then confirm the list actually opened.
  await syncLV(page)
  await refModal.getByText('Add preset…', { exact: true }).click()
  const basicPreset = refModal.getByRole('button', { name: /^Basic/ })
  await expect(basicPreset).toBeVisible()
  await basicPreset.click()
  await expect(refModal.getByRole('button', { name: 'Bold', exact: true })).toBeVisible()
  const configured = await refModal.locator('input[name$="[extensions][]"]').evaluateAll(nodes => nodes.map(node => node.value))
  expect(configured).toContain('color')
  expect(configured).toContain('orderedList')
  expect(configured).not.toContain('blockquote')
  await expect(refModal.getByRole('textbox', { name: 'Default text and preview', exact: true })).toHaveText('Tekst')
  await refModal.getByRole('button', { name: 'Done' }).click()

  await replaceModuleCode(page, '{% ref refs.text %}')
  await page.getByTestId('submit').click()

  await expect(page).toHaveURL('/admin/config/content/modules')
  await syncLV(page)
  await expect(page.getByRole('link', { name: 'New text module', exact: true })).toBeVisible()
  await expect(page.getByText('Helpful text', { exact: true })).toBeVisible()
})

// A `{% ref %}` inside `{% if %}`/`{% unless %}`/`{% for %}`/`{% hide %}` never
// gets an input in the block editor, because those regions are stripped before
// the code is split into slots. The editor says so instead of staying silent.
// The ref-in-conditional lint: var_label_translations_test.exs
// Creating, duplicating, saving and deleting vars and refs:
// module_editor_live_test.exs. What needs a browser: a delete asks first, in
// the admin's dialog, and the confirmed click (confirm.js clicks again) must
// still carry the button's drop param into the form's change.
test('deletes a var and a ref through their confirmation dialogs', async ({ page }) => {
  const name = 'Vars and refs to delete'
  const variable = key => ({ type: 'string', key, label: key, placement: 'content', width: 'full' })
  const ref = refName => ({ name: refName, description: refName, uid: `delete-${refName}`, data: { type: 'text', data: { text: refName } } })
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'Brando.Content.Module', creator_id: 1, fields: ['id'],
      attributes: {
        name: { en: name, no: name }, namespace: { en: 'general', no: 'general' }, help_text: { en: name },
        class: 'vars-and-refs', type: 'liquid', code: '<div>{{ theme }}{% ref refs.intro_text %}</div>',
        vars: [variable('theme'), variable('theme_copy')], refs: [ref('intro_text'), ref('intro_text_copy')],
        multi: false, datasource: false,
      },
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  const { id } = await response.json()
  await page.goto(`/admin/config/content/modules/update/${id}`)
  await syncLV(page)

  // A var chip's actions take clicks only while the chip is hovered
  await openModuleTab(page, 'Variables')
  const deleteVarButton = page.getByRole('button', { name: 'Delete variable theme_copy', exact: true })
  const deleteVar = page.getByRole('dialog', { name: 'Delete variable theme_copy?' })
  await expect(async () => {
    if (await deleteVar.isVisible()) return
    await page.locator('.var-chip').filter({ has: deleteVarButton }).hover()
    await deleteVarButton.click({ timeout: 2000 })
    await expect(deleteVar).toBeVisible({ timeout: 2000 })
  }).toPass({ timeout: 15000 })
  await deleteVar.getByRole('button', { name: 'Delete variable', exact: true }).click()
  await expect(page.getByRole('button', { name: 'Edit variable theme_copy', exact: true })).toHaveCount(0)

  await openModuleTab(page, 'References')
  await page.getByRole('button', { name: 'Delete reference intro_text_copy', exact: true }).click()
  await page
    .getByRole('dialog', { name: 'Delete reference intro_text_copy?' })
    .getByRole('button', { name: 'Delete reference', exact: true })
    .click()
  await expect(page.getByRole('button', { name: 'Edit reference intro_text_copy', exact: true })).toHaveCount(0)

  await page.getByTestId('submit').click()
  await page.locator('#module-destructive-modal').getByRole('button', { name: 'Save anyway' }).click()
  await expect(page).toHaveURL('/admin/config/content/modules')
  await page.goto(`/admin/config/content/modules/update/${id}`)
  await syncLV(page)

  await openModuleTab(page, 'Variables')
  await expect(page.getByRole('button', { name: 'Edit variable theme', exact: true })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Edit variable theme_copy', exact: true })).toHaveCount(0)
  await openModuleTab(page, 'References')
  await expect(page.getByRole('button', { name: 'Edit reference intro_text', exact: true })).toBeVisible()
  await expect(page.getByRole('button', { name: 'Edit reference intro_text_copy', exact: true })).toHaveCount(0)
})

test("a variable's default media is picked from the library", async ({ page }) => {
  const picks = [
    { type: 'image', file: 'image.jpg' },
    { type: 'video', file: 'video.mp4' },
    { type: 'file', file: 'test.pdf', config_target: 'file:E2eProject.Projects.Project:cover_file' },
  ]
  for (const pick of picks) pick.id = (await seededMedia(page, pick.type, pick.config_target ?? 'default', [pick.file])).id
  const response = await page.request.post('/__e2e/db/factory', {
    data: {
      schema: 'Brando.Content.Module', creator_id: 1, fields: ['id'],
      attributes: {
        name: { en: 'Default media' }, namespace: { en: 'general' }, help_text: { en: 'Default media' }, class: 'default-media',
        type: 'liquid', code: '<p>{{ image.id }}</p>', refs: [], multi: false, datasource: false,
        vars: picks.map(({ type, config_target }, sequence) => (
          { type, key: type, label: type, sequence, placement: 'content', width: 'full', config_target }
        )),
      },
    },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  const path = `/admin/config/content/modules/update/${(await response.json()).id}`
  await page.goto(path)
  await syncLV(page)
  await openModuleTab(page, 'Variables')
  for (const { type, id } of picks) {
    await page.getByRole('button', { name: `Edit variable ${type}`, exact: true }).click()
    const modal = page.getByRole('dialog', { name: 'Edit variable' })
    await modal.getByRole('tab', { name: 'Default value', exact: true }).click()
    await modal.getByRole('button', { name: `Select ${type}`, exact: true }).click()
    await page.locator(`#${type}-picker .${type}-picker__${type}[phx-value-id="${id}"]`).click()
    await expect(modal.locator(`input[name$="[${type}_id]"]`)).toHaveValue(String(id))
    await modal.getByRole('button', { name: 'Done', exact: true }).click()
    await expect(modal).toBeHidden()
  }

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL('/admin/config/content/modules')
  await page.goto(path)
  await syncLV(page)
  for (const [n, { type, id }] of picks.entries()) await expect(page.locator(`#module_vars_${n}_${type}_id`)).toHaveValue(String(id))
})

// A module that pages use can't go to the trash: the seeded Index pages use
// Example module, so its Delete names them, linked, and offers only OK (#3882).
test('Delete on a module pages use lists them and deletes nothing', async ({ page }) => {
  await page.goto('/admin/config/content/modules')
  await syncLV(page)

  const row = page.locator('.list-row').filter({ hasText: 'Example module' }).first()
  await row.getByTestId('circle-dropdown-button').click()
  await row.getByRole('button', { name: 'Delete', exact: true }).click()

  const dialog = page.getByRole('dialog', { name: 'Module in use' })
  await expect(dialog.getByRole('link').first()).toHaveAttribute('href', /^\/admin\/pages\/update\/\d+$/)
  await expect(dialog.getByRole('button', { name: 'Delete', exact: true })).toHaveCount(0)
  await dialog.getByRole('button', { name: 'OK', exact: true }).click()
  await expect(dialog).toBeHidden()

  await page.reload()
  await syncLV(page)
  await expect(page.locator('.list-row').filter({ hasText: 'Example module' }).first()).toBeVisible()
})
