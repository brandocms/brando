import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { seededMedia } from '../../test-support/seededMedia'
import { entrySaved, getPreviewFrame, syncLV, waitForPreviewReady } from '../../utils'

test.beforeEach(async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
})

async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', {
    data: { schema, attributes, creator_id: 1, fields: ['id'] },
  })
  expect(response.ok(), await response.text()).toBe(true)
  return response.json()
}

// Hold the actual replies in order. When the first one lands, the checkbox
// has changed already and its own validation is still outstanding (#4355).
test('a module keeps Multi switched on while the class change is in flight', async ({ page }) => {
  const socket = await replies(page)
  await page.goto('/admin/config/content/modules')
  await syncLV(page)
  await page.getByRole('button', { name: 'Opprett ny' }).click()
  await page.getByRole('tab', { name: 'Oversikt' }).click()
  await syncLV(page)
  const path = new URL(page.url()).pathname
  const css = page.getByRole('textbox', { name: 'CSS-klasse', exact: true })
  const multi = page.locator('#module_multi')
  const name = page.locator('input[name="module[name][en]"]')
  await expect(multi).not.toBeChecked()

  socket.hold()
  const sent = socket.sent(frame => frame.includes('"validate"') && frame.includes('module%5Bclass%5D=feature'))
  await css.fill('feature')
  await css.blur()
  await sent
  await page.locator('#module_multi-field-base .slider').click()
  await name.fill('Feature')
  await name.blur()
  await expect(multi).toBeChecked()
  socket.release()
  await syncLV(page)
  await expect(multi).toBeChecked()

  await page.getByTestId('submit').click()
  await page.getByRole('button', { name: 'Lagre likevel' }).click()
  await expect(page).toHaveURL('/admin/config/content/modules')
  await page.goto(path)
  await syncLV(page)
  await page.getByRole('tab', { name: 'Oversikt' }).click()
  await expect(name).toHaveValue('Feature')
  await expect(css).toHaveValue('feature')
  await expect(multi).toBeChecked()
})

test('inline rows keep their ticks while the title changes are in flight', async ({ page }) => {
  const socket = await replies(page)
  await page.goto('/admin/projects/clients/create')
  await syncLV(page)
  await page.getByRole('textbox', { name: 'Name' }).fill('Confirmed rows')
  const tab = page.getByRole('button', { name: 'Inline fields' })
  await tab.click()
  await syncLV(page)
  const table = page.locator('.subform--table')
  const rows = table.locator('.subform-table-body > .subform-entry')
  for (const count of [1, 2, 3]) {
    await table.getByRole('button', { name: 'Legg til rad' }).click()
    await expect(rows).toHaveCount(count)
    await syncLV(page)
  }

  const titles = ['First', 'Second', 'Third']
  const checked = table.getByRole('checkbox', { name: 'Confirmed', checked: true })
  socket.hold()
  for (const [i, title] of titles.entries()) {
    const row = rows.nth(i)
    const input = row.locator('input[name$="[title]"]')
    const sent = socket.sent(frame => frame.includes('"validate"') && frame.includes('%5Btitle%5D=' + title))
    await input.fill(title)
    await input.blur()
    await sent
    await row.getByRole('checkbox', { name: 'Confirmed' }).press('Space')
  }
  await expect(checked).toHaveCount(3)
  socket.release()
  await syncLV(page)
  await expect(checked).toHaveCount(3)

  await page.keyboard.press('ControlOrMeta+s')
  await expect(page).toHaveURL(/\/admin\/projects\/clients\/update\/\d+/)
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await tab.click()
  await expect(checked).toHaveCount(3)
  for (const [i, title] of titles.entries()) await expect(rows.nth(i).locator('input[name$="[title]"]')).toHaveValue(title)
})

test('a toggle switched while a refused save is in flight stays switched', async ({ page }) => {
  const socket = await replies(page)
  await page.goto('/admin/projects/projects/create')
  await syncLV(page)
  const toggle = page.locator('#project_full_case')
  await expect(toggle).not.toBeChecked()

  // Required fields are empty. Wait for the save to leave the browser.
  socket.hold()
  const sent = socket.sent(frame => frame.includes('"save_form"'))
  await page.keyboard.press('ControlOrMeta+s')
  await sent
  await page.locator('#project_full_case-field-base .slider').click()
  await expect(toggle).toBeChecked()
  socket.release()
  await page.locator('dialog.admin-dialog').getByRole('button', { name: 'OK', exact: true }).click()
  await syncLV(page)
  await expect(toggle).toBeChecked()
})

test('leaving after a clean save gives no unsaved changes warning', async ({ page }) => {
  const { id } = await factory(page, 'E2eProject.Projects.Client', {
    name: 'Clean save', slug: 'clean-save', status: 'draft', language: 'en',
    inline_rows: [{ title: 'First', sequence: 0, status: 'draft' }],
  })
  await page.goto(`/admin/projects/clients/update/${id}`)
  await syncLV(page)
  const name = page.getByRole('textbox', { name: 'Name' })
  await name.fill('Clean save edited')
  await name.blur()
  await syncLV(page)
  const saved = entrySaved(page)
  await page.keyboard.press('ControlOrMeta+s')
  await saved
  await syncLV(page)
  await expect(page.locator('.draft-pending')).toHaveCount(0)

  const dialogs = []
  page.on('dialog', dialog => { dialogs.push(dialog.type()); return dialog.accept() })
  await page.reload()
  expect(dialogs).toEqual([])
  await syncLV(page)
  await expect(name).toHaveValue('Clean save edited')
})

async function addMediaBlock(page, choices, code) {
  await factory(page, 'Brando.Content.Module', {
    name: { en: 'Media choices', no: 'Media choices' },
    namespace: { en: 'PICKERS', no: 'PICKERS' },
    help_text: { en: 'Preview field choices' },
    class: 'media-choices', type: 'liquid', multi: false, datasource: false, refs: [],
    code,
    vars: choices.map((item, sequence) => ({
      ...item, sequence, label: item.key, placement: 'content', width: 'full',
    })),
  })

  await page.setViewportSize({ width: 1440, height: 1800 })
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await page.locator('#page_title').fill('Media choices')
  await page.locator('#page_uri').fill('media-choices')
  await page.getByRole('button', { name: 'Legg til blokk', exact: true }).click()
  await page.getByRole('button', { name: /^PICKERS\b/ }).click()
  await page.getByRole('button', { name: 'Media choices', exact: true }).click()
  await syncLV(page)
}

test('a block keeps both an image pick and a switch changed before the picker replied', async ({ page }) => {
  const socket = await replies(page)
  const { id } = await seededMedia(page, 'image', 'default', ['image.jpg'])
  await addMediaBlock(page, [
    { type: 'image', key: 'photo' },
    { type: 'boolean', key: 'featured', value_boolean: false },
  ], '<div>{{ photo.id }} {{ featured }}</div>')
  await page.keyboard.press('ControlOrMeta+s')
  await expect(page).toHaveURL(/\/admin\/pages\/update\/\d+/)
  await syncLV(page)
  const path = new URL(page.url()).pathname
  await page.reload()
  await syncLV(page)

  const vars = page.locator('.block-vars')
  const toggle = vars.locator('input[type="checkbox"][name$="[value_boolean]"]')
  const photo = vars.locator('input[phx-hook="Brando.PublishInput"][name$="[image_id]"]')
  await expect(toggle).not.toBeChecked()
  await expect(photo).toHaveValue('')
  await vars.getByRole('button', { name: 'Legg til', exact: true }).click()
  await vars.getByRole('button', { name: 'Velg bilde', exact: true }).click()
  const pick = page.locator(`#image-picker .image-picker__image[phx-value-id="${id}"]`)
  await expect(pick).toBeVisible()
  await syncLV(page)

  // A loop of alternating validations can show both correct values between
  // replies. Check what the hidden input actually sends as well.
  await photo.evaluate(input => {
    window.imagePublications = []
    input.addEventListener('input', () => {
      const toggle = input.form.querySelector('input[type=checkbox][name$="[value_boolean]"]')
      window.imagePublications.push([input.value, toggle.checked])
    })
  })
  socket.hold()
  const picked = socket.sent(frame => frame.includes('"select_image"'))
  await pick.click()
  await picked
  const switched = socket.sent(frame => frame.includes('"validate_block"') && frame.includes('%5Bvalue_boolean%5D=true'))
  await vars.locator('.boolean-control .slider').click()
  await switched
  await expect(toggle).toBeChecked()
  await expect(photo).toHaveValue('')
  socket.release()
  await syncLV(page)
  await expect(toggle).toBeChecked()
  await expect(photo).toHaveValue(String(id))
  expect(await page.evaluate(() => window.imagePublications)).toEqual([[String(id), true]])

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/admin\/pages$/)
  await page.goto(path)
  await syncLV(page)
  await expect(toggle).toBeChecked()
  await expect(photo).toHaveValue(String(id))
})

// A page without the entry form's hook: its set hears of a pick from the input alone
test('a global set keeps the media picked and a switch changed before the picker replied', async ({ page }) => {
  const socket = await replies(page)
  const picks = [
    { type: 'image', action: 'Velg bilde', file: 'image.jpg' },
    { type: 'video', action: 'Velg video', file: 'video.mp4' },
    { type: 'file', action: 'Velg fil', file: 'test.pdf', config_target: 'file:E2eProject.Projects.Project:cover_file' },
  ]
  for (const pick of picks) pick.id = (await seededMedia(page, pick.type, pick.config_target ?? 'default', [pick.file])).id
  await factory(page, 'Brando.Sites.GlobalSet', {
    label: 'Picks', key: 'picks', language: 'en',
    vars: picks.flatMap(({ type, config_target }, n) => [
      { type, key: type, label: type, sequence: n * 2, config_target },
      { type: 'boolean', key: `with_${type}`, label: `With ${type}`, sequence: n * 2 + 1, value_boolean: false },
    ]),
  })
  await page.goto('/admin/globals')
  await syncLV(page)
  const switches = page.locator('.global-tabs input[type="checkbox"][name$="[value_boolean]"]')
  const shown = async () => {
    for (const [n, { type, id }] of picks.entries()) {
      await expect(page.locator(`.global-tabs input[name$="[${type}_id]"]`)).toHaveValue(String(id))
      await expect(switches.nth(n)).toBeChecked()
    }
  }

  for (const [n, { type, action, id }] of picks.entries()) {
    const field = page.locator(`.media-field[data-var-key="${type}"]`)
    await field.getByRole('button', { name: 'Legg til', exact: true }).click()
    await field.getByRole('button', { name: action, exact: true }).click()
    const pick = page.locator(`#${type}-picker .${type}-picker__${type}[phx-value-id="${id}"]`)
    await expect(pick).toBeVisible()
    await syncLV(page)
    socket.hold()
    const picked = socket.sent(frame => frame.includes(`"select_${type}"`))
    await pick.click()
    await picked
    const switched = socket.sent(frame => frame.includes('"validate"'))
    await page.locator('.global-tabs .slider').nth(n).click()
    await switched
    socket.release()
    await expect(field.locator(`input[name$="[${type}_id]"]`)).toHaveValue(String(id))
    await syncLV(page)
  }
  await shown()

  await page.getByRole('region', { name: 'Picks', exact: true }).getByRole('button', { name: 'Lagre', exact: true }).click()
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await shown()
})

// LiveView's own (`keepAnswered` in assets/src/initializeLiveSocket.js)
test('an input that is answered before its form is done loading', async ({ page }) => {
  const socket = await replies(page)
  await factory(page, 'Brando.Sites.GlobalSet', {
    label: 'Switches', key: 'switches', language: 'en',
    vars: ['one', 'two', 'three'].map((key, sequence) => ({ type: 'boolean', key, label: key, sequence, value_boolean: false })),
  })
  await page.goto('/admin/globals')
  await syncLV(page)
  const switches = page.locator('.global-tabs .slider')
  await switches.nth(2).click()
  await syncLV(page)

  // The save's answer draws the form while the first switch and the form wait for theirs,
  // and the second switch holds the form on when the first is answered
  socket.hold()
  const saved = socket.sent(frame => frame.includes('"submit"'))
  await page.locator('.global-save-actions').getByRole('button', { name: 'Lagre', exact: true }).click()
  await saved
  for (const n of [0, 1]) {
    const switched = socket.sent(frame => frame.includes('"validate"'))
    await switches.nth(n).click()
    await switched
  }
  socket.release()
  await expect(page.locator('.global-tabs input:checked')).toHaveCount(3)
  await expect(page.locator('.global-tabs [data-phx-ref-lock]')).toHaveCount(0)
  await expect(page.locator('.global-tabs [data-phx-ref-loading]')).toHaveCount(0)
})

test('select and media choices reach the form and the open preview', async ({ page }) => {
  const fileTarget = 'file:E2eProject.Projects.Project:cover_file'
  const choices = [
    { type: 'select', key: 'layout', value: 'grid', options: [{ label: 'Grid', value: 'grid' }, { label: 'List', value: 'list' }] },
    { type: 'image', key: 'photo' },
    { type: 'video', key: 'film' },
    { type: 'file', key: 'document', config_target: fileTarget },
    { type: 'gallery', key: 'album', gallery_allowed_types: ['image'] },
  ]
  const ids = {
    image: (await seededMedia(page, 'image', 'default', ['image.jpg'])).id,
    video: (await seededMedia(page, 'video', 'default', ['video.mp4'])).id,
    file: (await seededMedia(page, 'file', fileTarget, ['test.pdf'])).id,
  }
  await addMediaBlock(page, choices, `<div b-tpl="media-choices" data-choice="{{ layout }}" data-image="{{ photo.id }}"
               data-video="{{ film.id }}" data-file="{{ document.id }}" data-gallery="{{ album.id }}"></div>`)
  await page.getByRole('button', { name: 'Direkte forhåndsvisning', exact: true }).click()
  await page.getByRole('button', { name: /^Page Full page/ }).click()
  await waitForPreviewReady(page)
  const preview = getPreviewFrame(page).locator('[b-tpl="media-choices"]')
  await expect(preview).toHaveAttribute('data-choice', 'grid')

  const vars = page.locator('.block-vars')
  await vars.getByRole('button', { name: 'Velg', exact: true }).click()
  await page.getByRole('button', { name: 'List', exact: true }).click()
  await expect(vars.locator('input[phx-hook="Brando.PublishInput"][name$="[value]"]')).toHaveValue('list')
  await expect(preview).toHaveAttribute('data-choice', 'list')

  const pick = type => page.locator(`#${type}-picker .${type}-picker__${type}[phx-value-id="${ids[type]}"]`).click()
  const actions = { image: 'Velg bilde', video: 'Velg video', file: 'Velg fil' }
  for (const [type, action] of Object.entries(actions)) {
    const field = vars.locator(`[data-kind="block_var"][id$="-${type}-media"]`)
    await field.getByRole('button', { name: 'Legg til', exact: true }).click()
    await field.getByRole('button', { name: action, exact: true }).click()
    await pick(type)
    await expect(field.locator(`input[name$="[${type}_id]"]`)).toHaveValue(String(ids[type]))
    await expect(preview).toHaveAttribute(`data-${type}`, String(ids[type]))
  }

  const gallery = vars.locator('.media-gallery[data-kind="block_var_gallery"]')
  await gallery.getByRole('button', { name: 'Legg til', exact: true }).click()
  await gallery.getByRole('button', { name: 'Konfigurer', exact: true }).click()
  await page.locator('.media-gallery--variable').getByRole('button', { name: 'Velg bilder', exact: true }).click()
  await pick('image')
  const input = gallery.locator('input[name$="[gallery_id]"]')
  await expect(input).toHaveValue(/^\d+$/)
  await expect(preview).toHaveAttribute('data-gallery', await input.inputValue())
})
