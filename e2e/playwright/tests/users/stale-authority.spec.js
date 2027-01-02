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
    // By a link, as LiveView goes back in the page then
    await page.goto('/admin/pages')
    await syncLV(page)
    await page.locator('a[href="/admin/pages/update/1"]').first().click()
    await expect(page).toHaveURL('/admin/pages/update/1')
    await syncLV(page)
    const title = page.getByLabel('Title', { exact: true })
    await title.fill('Typed before the demotion')
    await syncLV(page)
    await page.evaluate(() => { window.staleAuthorityMarker = true })
    await page.locator('.form-tool-more-trigger').click()
    await page.getByRole('button', { name: 'Review changes' }).click()
    const review = page.getByRole('dialog', { name: 'Review changes' })
    await expect(review).toBeVisible()

    await fixture(sandboxUserAgent, 'set-role', { id: user.id, role: 'user' })
    await expect(page.getByTestId('closed-notice')).toContainText('You can no longer change this entry.')
    await expect(review).toBeHidden()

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
    await page.goBack()
    await expect(page.locator('.list-row').first()).toBeVisible()
    await expect(page).toHaveURL('/admin/pages')
  } finally {
    await context.close()
  }
})

test('what one reads stays where it is as the form is closed', async ({ browser, sandboxUserAgent }) => {
  const { user, context, page } = await signedIn(browser, sandboxUserAgent, 'editor')

  try {
    const response = await page.request.post('/e2e/drafts/long-page', { data: { count: 20, modules: [] } })
    await page.goto('/admin/pages/update/' + (await response.json()).id)
    await syncLV(page)
    const read = page.locator('.entry-block').nth(12)
    await read.scrollIntoViewIfNeeded()
    const place = () => read.evaluate(el => Math.round(el.getBoundingClientRect().top))
    const before = await place()

    await fixture(sandboxUserAgent, 'set-role', { id: user.id, role: 'user' })
    await expect(page.getByTestId('closed-notice')).toBeVisible()
    await expect.poll(async () => Math.abs(await place() - before)).toBeLessThanOrEqual(1)
  } finally {
    await context.close()
  }
})

// The text in it is the form's too, and the drawer needs no answer to open and close
test('a closed form keeps the drawer one was writing in', async ({ browser, sandboxUserAgent }) => {
  const { user, context, page } = await signedIn(browser, sandboxUserAgent, 'editor')

  try {
    await page.goto('/admin/pages/update/1')
    await syncLV(page)
    const meta = page.locator('[id$="-meta-drawer"]')
    const description = meta.locator('textarea[name="page[meta_description]"]')
    await page.locator('.form-tool-meta').click()
    await description.fill('Written in the drawer')
    await syncLV(page)

    await fixture(sandboxUserAgent, 'set-role', { id: user.id, role: 'user' })
    await expect(page.getByTestId('closed-notice')).toBeAttached()
    await expect(description).toBeVisible()
    await meta.locator('.drawer-close-button').click()
    await expect(meta).toBeHidden()
    await page.locator('.form-tool-meta').click()
    await expect(description).toHaveValue('Written in the drawer')
    await description.click()
    await page.keyboard.type('gas')
    await expect(description).toHaveValue('Written in the drawer')

    // It is asked before one leaves, when the text is stored nowhere else
    page.on('dialog', dialog => dialog.accept())
    await meta.locator('.drawer-close-button').click()
    await page.getByRole('link', { name: 'Pages & Sections' }).click()
    await expect(page).toHaveURL('/admin/pages')
  } finally {
    await context.close()
  }
})

// A push that comes as the process ends is never answered, and after 30 seconds LiveView
// loads the page anew for it
test('a letter on its way as a form is closed brings no other page', async ({ browser, sandboxUserAgent }) => {
  const { user, context, page } = await signedIn(browser, sandboxUserAgent, 'editor')

  try {
    const lost = []
    let losing = false
    await page.routeWebSocket(/\/live\/websocket/, socket => {
      const server = socket.connectToServer()
      socket.onMessage(message => {
        if (losing && String(message).includes('"event"')) lost.push(message)
        else server.send(message)
      })
    })
    await page.clock.install()
    await page.goto('/admin/pages/update/1')
    await syncLV(page)
    const title = page.getByLabel('Title', { exact: true })
    losing = true
    await title.pressSequentially('x')
    await expect.poll(() => lost.length).toBeGreaterThan(0)

    await fixture(sandboxUserAgent, 'set-role', { id: user.id, role: 'user' })
    await expect(page.getByTestId('closed-notice')).toBeVisible()
    await page.evaluate(() => { window.staleAuthorityMarker = true })
    // LiveView waits 30 seconds for the answer, and then up to 10 before it loads the page
    await page.clock.runFor(31000)
    await page.clock.runFor(11000)
    expect(await page.evaluate(() => window.staleAuthorityMarker)).toBe(true)
    await expect(page.getByTestId('closed-notice')).toBeVisible()
  } finally {
    await context.close()
  }
})

// Its panels are changed by the server, which has nobody to ask
test("a module's form that is closed shows all its panels", async ({ browser, sandboxUserAgent }) => {
  const { user, context, page } = await signedIn(browser, sandboxUserAgent, 'superuser')

  try {
    await page.goto('/admin/config/content/modules/update/1')
    await syncLV(page)
    const panels = page.locator('.module-panel')
    await expect(panels.filter({ visible: true })).toHaveCount(1)
    await fixture(sandboxUserAgent, 'set-role', { id: user.id, role: 'editor' })
    await expect(page.getByTestId('closed-notice')).toBeVisible()
    await expect(panels.filter({ visible: true })).toHaveCount(await panels.count())
  } finally {
    await context.close()
  }
})
