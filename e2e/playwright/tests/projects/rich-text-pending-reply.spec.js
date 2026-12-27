import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { getPreviewFrame, syncLV, waitForPreviewDocument } from '../../utils'

// The answer to an earlier event renders a rich text field's hidden input as
// the server had it then. Arriving while newer text still waits on the
// input's debounce, it put the older value back, the debounce sent
// that, and the editor went on showing text the form no longer had: a save
// lost it, and so did a recovery copy taken meanwhile.

async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

async function createProject(page) {
  const client = await factory(page, 'E2eProject.Projects.Client', { name: 'Reply client', slug: 'reply-client', status: 'published', language: 'en' })
  const project = await factory(page, 'E2eProject.Projects.Project', {
    title: 'Pending reply', slug: 'pending-reply', client_id: client.id, introduction: '<p>Saved.</p>', status: 'published', language: 'en',
  })
  return `/admin/projects/projects/update/${project.id}`
}

test('the preview button sends the focused rich text before opening without waiting for validation', async ({ page }) => {
  const socket = await replies(page)
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  const path = await createProject(page)
  await page.clock.install()
  await page.goto(path)
  await syncLV(page)
  const editor = page.getByRole('textbox', { name: 'Introduction', exact: true })
  await editor.focus()
  await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
  const order = []
  socket.hold()
  const opening = socket.sent(message => {
    const [, , , type, frame] = JSON.parse(message)
    if (type !== 'event') return false
    if (frame.event === 'validate' || frame.event === 'commit_tiptap' || frame.event === 'open_live_preview') {
      order.push(frame.event)
    }
    return frame.event === 'open_live_preview'
  })
  const first = waitForPreviewDocument(page)
  await editor.fill('Just typed.')
  await page.getByRole('button', { name: 'Direkte forhåndsvisning', exact: true }).click()
  await opening
  expect(order).toEqual(['commit_tiptap', 'open_live_preview'])
  socket.release()
  await page.clock.resume()
  expect(await first).toContain('<p>Just typed.</p>')
  await expect(getPreviewFrame(page).locator('.project-introduction')).toHaveText('Just typed.')
})

test('text typed while the answer to earlier text is on its way stays in the field and is saved', async ({ page }) => {
  const socket = await replies(page)
  const path = await createProject(page)
  // Page time runs as usual until paused below
  await page.clock.install()
  await page.goto(path)
  await syncLV(page)
  const editor = page.getByRole('textbox', { name: 'Introduction', exact: true })
  const introduction = page.locator('input[name="project[introduction]"]')

  // The debounce sends "First."; its answer waits while more is typed
  socket.hold()
  const first = socket.sent(frame => frame.includes('"validate"') && frame.includes('project%5Bintroduction%5D=%3Cp%3EFirst.%3C%2Fp%3E'))
  await editor.fill('First.')
  await first

  // With page time paused, the debounce of the newer text cannot fire before
  // the answer to "First." is applied, however slow the machine
  await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
  await editor.fill('First. Then more.')
  await expect(introduction).toHaveValue('<p>First. Then more.</p>')
  socket.release()
  await expect(page.locator('.phx-change-loading')).toHaveCount(0)
  await page.clock.resume()

  await syncLV(page)
  await expect(introduction).toHaveValue('<p>First. Then more.</p>')
  await expect(editor).toHaveText('First. Then more.')

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/projects\/projects$/)
  await page.goto(path)
  await syncLV(page)
  await expect(editor).toHaveText('First. Then more.')
})
