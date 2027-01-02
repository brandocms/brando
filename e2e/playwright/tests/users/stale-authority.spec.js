import { test, expect } from '../../test-support/setupAuth'
import { baseURL, e2eUrl } from '../../test-support/e2eUrl'
import { syncLV } from '../../utils'

// A lowered role reaches a page that is already open: its view ends, the client
// rejoins, and the view mounts at the stored role with the form recovering
// what was typed. LiveViewTest has no transport, so this needs a browser.
// With groups, a role decides nothing.
test.skip(process.env.BRANDO_AUTHORIZATION_MODE === 'groups', 'Legacy roles')

// The fixtures run in this test's SQL sandbox, picked by the user agent.
const fixture = async (userAgent, action, body = {}) => {
  const response = await fetch(e2eUrl(`/e2e/two-factor/${action}`), {
    method: 'POST',
    headers: { 'user-agent': userAgent, 'content-type': 'application/json' },
    body: JSON.stringify(body),
  })
  expect(response.ok).toBe(true)
  return response.json()
}

const logIn = async (page, email, password) => {
  await page.goto('/admin/login')
  await syncLV(page)
  await page.getByTestId('email').fill(email)
  await page.getByTestId('password').fill(password)
  await page.getByTestId('login-button').click()
  await expect(page).toHaveURL('/admin')
}

const signedIn = async (browser, userAgent, role) => {
  const user = await fixture(userAgent, 'user')
  await fixture(userAgent, 'set-role', { id: user.id, role })
  const context = await browser.newContext({ baseURL, userAgent })
  const page = await context.newPage()
  await logIn(page, user.email, user.password)
  return { user, context, page }
}

// A rejoin opens no new websocket: it is a join sent on the one that stays.
const countJoins = (page) => {
  const joins = { count: 0 }
  page.on('websocket', (socket) => {
    socket.on('framesent', ({ payload }) => {
      if (String(payload).includes('"phx_join"') && String(payload).includes('"lv:')) joins.count += 1
    })
  })
  return joins
}

test('an entry form stays, with what was typed, when an administrator becomes an editor', async ({ browser, sandboxUserAgent }) => {
  const { user, context, page } = await signedIn(browser, sandboxUserAgent, 'admin')

  try {
    const joins = countJoins(page)

    await page.goto('/admin/pages/update/1')
    await syncLV(page)
    const title = page.getByLabel('Title', { exact: true })
    await title.fill('Typed before the demotion')
    await syncLV(page)
    const joinsBefore = joins.count
    // Gone if the page reloads, which would lose what was typed
    await page.evaluate(() => { window.staleAuthorityMarker = true })

    await fixture(sandboxUserAgent, 'set-role', { id: user.id, role: 'editor' })
    await expect.poll(() => joins.count).toBeGreaterThan(joinsBefore)
    await syncLV(page)

    expect(await page.evaluate(() => window.staleAuthorityMarker)).toBe(true)
    await expect(page).toHaveURL('/admin/pages/update/1')
    await expect(title).toHaveValue('Typed before the demotion')
  } finally {
    await context.close()
  }
})

// What is on the page can be text that is nowhere else. It stays, to be copied: nothing lies
// over it, and neither a lost connection nor the views around the form take the page away.
test('an entry form is closed, with what was typed, when its editor may change nothing any more', async ({ browser, sandboxUserAgent }) => {
  const { user, context, page } = await signedIn(browser, sandboxUserAgent, 'editor')

  try {
    const sockets = []
    await page.routeWebSocket(/\/live\/websocket/, socket => {
      sockets.push(socket)
      socket.connectToServer()
    })
    await page.goto('/admin/pages/update/1')
    await syncLV(page)
    const title = page.getByLabel('Title', { exact: true })
    await title.fill('Typed before the demotion')
    await syncLV(page)
    await page.evaluate(() => { window.staleAuthorityMarker = true })
    await page.locator('.form-tool-more-trigger').click()
    await page.getByRole('button', { name: 'Review changes' }).click()
    const review = page.getByRole('dialog', { name: 'Review changes' })
    await expect(review).toBeVisible()

    const place = () => title.evaluate(input => Math.round(input.getBoundingClientRect().top))
    const before = await place()

    await fixture(sandboxUserAgent, 'set-role', { id: user.id, role: 'user' })
    await expect(page.getByTestId('closed-notice')).toContainText('You can no longer change this entry.')
    await expect(review).toBeHidden()
    expect(await place()).toBe(before)

    await title.click()
    await page.keyboard.type('gas')
    await page.keyboard.press('ControlOrMeta+a')
    await expect(title).toHaveValue('Typed before the demotion')
    expect(await title.evaluate(input => input.value.slice(input.selectionStart, input.selectionEnd)))
      .toBe('Typed before the demotion')
    await expect(page.locator('.toast')).toHaveCount(0)

    // LiveView tries again 10, 50, 100, 150 and 200 ms after it has lost the connection
    const connections = sockets.length
    await sockets.at(-1).close({ code: 4001, reason: 'e2e: connection lost' })
    await page.waitForTimeout(1000)
    expect(sockets.length).toBe(connections)
    expect(await page.evaluate(() => window.staleAuthorityMarker)).toBe(true)
    await expect(title).toHaveValue('Typed before the demotion')
    await expect(page.locator('.toast')).toHaveCount(0)

    page.on('dialog', dialog => dialog.accept())
    await page.getByRole('link', { name: 'Pages & Sections' }).click()
    await expect(page).toHaveURL('/admin/pages')
  } finally {
    await context.close()
  }
})
