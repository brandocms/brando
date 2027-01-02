import { test, expect } from '../../test-support/setupAuth'
import { syncLV, toggleLivePreview } from '../../utils'
import { e2eUrl } from '../../test-support/e2eUrl'

test.skip(process.env.BRANDO_AUTHORIZATION_MODE !== 'groups' || !['multi', 'single'].includes(process.env.BRANDO_TENANCY_MODE), 'Requires tenant group mode')

async function fixture(userAgent, action, params = {}) {
  const response = await fetch(e2eUrl(`/e2e/authorization-sites/${action}`), {
    method: 'POST', headers: { 'user-agent': userAgent, 'content-type': 'application/json' }, body: JSON.stringify(params)
  })
  expect(response.ok, await response.clone().text()).toBe(true)
  return response.json()
}

// Roles, membership, reads and writes across sites and environments, and two
// editors in two environments, are LiveView tests in
// test/brando_admin/live/authorization_sites_live_test.exs. This one needs a
// browser: the preview iframe.

test('private previews reject other accounts and close after site access is revoked', async ({ page: owner, secondUserPage: editor, sandboxUserAgent }) => {
  const data = await fixture(sandboxUserAgent, 'setup')
  await editor.goto('/admin/pages/update/1')
  await syncLV(editor)
  // Use the real preview flow, including unsaved rendering and its socket.
  await toggleLivePreview(editor)
  const frame = editor.locator('iframe[src*="/__livepreview?"]')
  await expect(frame).toBeVisible()
  const previewURL = await frame.getAttribute('src')
  await expect(editor.frameLocator('iframe[src*="/__livepreview?"]').locator('main')).toBeVisible()
  const denied = await owner.request.get(previewURL)
  expect(denied.status()).toBe(403)
  const allowed = await editor.request.get(previewURL)
  expect(allowed.status()).toBe(200)
  // One in the page, and one in a window of its own
  const opened = editor.waitForEvent('popup')
  await editor.locator('.live-preview-blank').click()
  const previews = [editor.frameLocator('iframe[src*="/__livepreview?"]'), await opened]
  const shown = () => Promise.all(previews.map(preview => preview.locator('main').innerText()))
  const title = on => on.getByLabel('Title', { exact: true })
  await title(editor).fill('Written in time')
  for (const preview of previews) await expect(preview.locator('#lp-connection-status')).toHaveCount(0)
  await syncLV(editor)
  await fixture(sandboxUserAgent, 'revoke', { group_id: data.alpha_group_id })
  // What they were writing stays on the screen, closed
  await expect(editor.getByTestId('closed-notice')).toBeVisible()
  await expect(editor).toHaveURL('/admin/pages/update/1')
  // Both stay as they were, say that they are closed, and get nothing that comes after
  for (const preview of previews) await expect(preview.locator('#lp-connection-status')).toBeVisible()
  const before = await shown()
  await owner.goto('/admin/pages/update/1')
  await syncLV(owner)
  await title(owner).fill('Written since')
  await syncLV(owner)
  await owner.keyboard.press('ControlOrMeta+s')
  await expect(owner.locator('.draft-save-label')).toContainText('Saved')
  expect(await shown()).toEqual(before)
  const revoked = await editor.request.get(previewURL)
  expect(revoked.status()).toBe(403)
})
