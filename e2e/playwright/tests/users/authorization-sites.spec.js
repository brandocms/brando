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
  await fixture(sandboxUserAgent, 'revoke', { group_id: data.alpha_group_id })
  // What they were writing stays on the screen, closed
  await expect(editor.getByTestId('closed-notice')).toBeVisible()
  await expect(editor).toHaveURL('/admin/pages/update/1')
  const revoked = await editor.request.get(previewURL)
  expect(revoked.status()).toBe(403)
})
