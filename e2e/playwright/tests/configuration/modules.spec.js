import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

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
// module_editor_live_test.exs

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
