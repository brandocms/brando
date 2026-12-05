import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'

// A comment ref is a note to the editors, drawn in the editors' notes amber
// (--brando-note) rather than a content block's white, in a module of any
// colour: the module colours have ref rules of their own (Block.css).

async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', {
    data: { schema, attributes, creator_id: 1, fields: ['id'] },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

test('a comment ref takes the note colours in a blue module and in a pink one', async ({ page }) => {
  const colors = ['blue', 'pink']
  for (const color of colors) {
    await factory(page, 'Brando.Content.Module', {
      name: { en: `Editor note ${color}` },
      namespace: { en: 'Notes' },
      help_text: { en: 'A note' },
      class: `editor-note-${color}`,
      type: 'liquid',
      color,
      code: '<div>{% ref refs.note %}{% ref refs.body %}</div>',
      refs: [
        { name: 'note', description: 'Note', uid: `comment-note-${color}`, data: { type: 'comment', data: { text: 'Arranged under Works.' } } },
        { name: 'body', description: 'Text', uid: `comment-body-${color}`, data: { type: 'text', data: { text: '<p>Content</p>', extensions: ['p'], type: 'paragraph' } } },
      ],
      vars: [],
      multi: false,
      datasource: false,
    })
  }
  const client = await factory(page, 'E2eProject.Projects.Client', {
    name: 'Note owner', slug: 'note-owner', status: 'published', language: 'en',
  })
  const project = await factory(page, 'E2eProject.Projects.Project', {
    title: 'Noted', slug: 'noted', client_id: client.id, introduction: '<p>Intro</p>', status: 'draft', language: 'en',
  })

  await page.setViewportSize({ width: 1440, height: 900 })
  await page.goto(`/admin/projects/projects/update/${project.id}`)
  await syncLV(page)
  const blocks = page.locator('.entry-block')
  for (const [index, color] of colors.entries()) {
    await page.getByRole('button', { name: 'Add block', exact: true }).last().click()
    await page.getByRole('button', { name: /^Notes \d+$/ }).click()
    await page.getByRole('button', { name: `Editor note ${color}`, exact: true }).click()
    await expect(blocks).toHaveCount(index + 1)
  }

  const token = name => page.evaluate(name => {
    const probe = document.createElement('div')
    probe.style.color = `var(${name})`
    document.body.append(probe)
    const value = getComputedStyle(probe).color
    probe.remove()
    return value
  }, name)
  const note = await token('--brando-note')
  const line = await token('--brando-note-line')
  const ink = await token('--brando-note-ink')

  for (const [index, color] of colors.entries()) {
    await expect(blocks.nth(index).locator(`[data-block-uid][data-color="${color}"]`)).toHaveCount(1)
    const comment = blocks.nth(index).locator(".ref_block[data-block-type='comment']")
    await expect(comment).toContainText('Arranged under Works.')
    await expect(comment).toHaveCSS('background-color', note)
    await expect(comment.locator('.block-content')).toHaveCSS('border-top-color', line)
    await expect(comment.locator('.block-actions .block-action').first()).toHaveCSS('color', ink)
    // The text block beside it keeps the white writing surface
    await expect(blocks.nth(index).locator(".ref_block[data-block-type='text']")).not.toHaveCSS('background-color', note)
  }
})
