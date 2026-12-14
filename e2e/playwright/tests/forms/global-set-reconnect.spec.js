import { test, expect } from '../../test-support/setupAuth'
import { syncLV, routeLiveSocket, dropConnection, restoreConnection } from '../../utils'

// A global set's unsaved value comes back from a lost connection: the open
// set is in the address, so LiveView's rejoin renders that set's stored form
// and replays it, and the form shows what the editor typed. A save then
// writes it. The set edited is the second of two, which a fresh mount does
// not open without the address.

// Resolves when the form next sends a `validate`
function watchValidates(page) {
  let waiting = []
  page.on('websocket', ws => ws.on('framesent', frame => {
    if (!String(frame.payload).includes('"event":"validate"')) return
    waiting.forEach(resolve => resolve())
    waiting = []
  }))
  return () => new Promise(resolve => waiting.push(resolve))
}

test('a global set’s typed value survives a lost connection and saves', async ({ page }) => {
  expect((await page.request.post('/e2e/setup_fixtures/global-set')).ok()).toBe(true)
  const nextValidate = watchValidates(page)
  await routeLiveSocket(page)

  await page.goto('/admin/globals')
  await syncLV(page)
  await expect(page.getByRole('region', { name: 'Address', exact: true })).toBeVisible()
  const tab = page.getByRole('button', { name: 'Opening hours', exact: true })
  await tab.click()
  await expect(page).toHaveURL(/\/admin\/globals\?set=opening_hours$/)
  await syncLV(page)

  const set = page.getByRole('region', { name: 'Opening hours', exact: true })
  const weekdays = set.getByLabel('Weekdays', { exact: true })
  await expect(weekdays).toHaveValue('09–17')

  const sent = nextValidate()
  await weekdays.fill('10–18')
  await sent
  // Out of the input, so the rejoin's patch is free to change it
  await weekdays.blur()
  await syncLV(page)

  await dropConnection(page)
  await restoreConnection(page)

  await expect(tab).toHaveAttribute('aria-pressed', 'true')
  await expect(weekdays).toHaveValue('10–18')

  await set.getByRole('button', { name: 'Save', exact: true }).click()
  await syncLV(page)
  // The saved set stays open
  await expect(tab).toHaveAttribute('aria-pressed', 'true')
  await expect(weekdays).toHaveValue('10–18')

  await page.reload()
  await syncLV(page)
  await expect(page.getByRole('region', { name: 'Opening hours', exact: true }).getByLabel('Weekdays', { exact: true })).toHaveValue('10–18')
})

test('two editors choose between their own and the latest saved value, including after a reconnect', async ({
  page,
  secondUserPage: other,
}) => {
  expect((await page.request.post('/e2e/setup_fixtures/global-set')).ok()).toBe(true)
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  const nextValidate = watchValidates(page)
  await routeLiveSocket(page)

  for (const editor of [page, other]) {
    await editor.goto('/admin/globals?set=opening_hours')
    await syncLV(editor)
  }

  const mine = page.getByLabel('Weekdays', { exact: true })
  const theirs = other.getByLabel('Weekdays', { exact: true })
  const save = page.getByRole('button', { name: 'Lagre', exact: true })
  const conflict = page.getByRole('group', { name: /Weekdays/ })
  const saveOther = async value => {
    await theirs.fill(value)
    await other.getByRole('button', { name: 'Save', exact: true }).click()
    await syncLV(other)
  }

  // A focused but untouched input must receive the change too.
  await mine.focus()
  await saveOther('08–16')
  await expect(mine).toHaveValue('08–16')
  const sent = nextValidate()
  await mine.fill('10–18')
  await sent
  await mine.blur()
  await syncLV(page)

  await dropConnection(page)
  await saveOther('09–16')
  await restoreConnection(page)
  await expect(conflict).toContainText('09–16')
  await expect(conflict).toContainText('10–18')
  await expect(mine).toHaveValue('10–18')
  await expect(save).toBeDisabled()
  await conflict.getByRole('button', { name: 'Behold min verdi' }).click()
  await expect(save).toBeEnabled()

  await saveOther('09–18')
  await expect(conflict).toContainText('09–18')
  await expect(save).toBeDisabled()
  await conflict.getByRole('button', { name: 'Behold min verdi' }).click()
  await save.click()
  await expect(theirs).toHaveValue('10–18')
  await page.reload()
  await syncLV(page)
  await expect(mine).toHaveValue('10–18')
})

test('a save during the input debounce still asks which value to keep', async ({ page, secondUserPage: other }) => {
  expect((await page.request.post('/e2e/setup_fixtures/global-set')).ok()).toBe(true)
  const nextValidate = watchValidates(page)
  const received = new Promise(resolve => {
    page.on('websocket', socket => socket.on('framereceived', frame => {
      if (String(frame.payload).includes('Early hours')) resolve()
    }))
  })
  await page.clock.install()
  for (const editor of [page, other]) {
    await editor.goto('/admin/globals?set=opening_hours')
    await syncLV(editor)
  }

  // Hold this input's debounce until the other save reaches the page.
  const mine = page.getByLabel('Weekdays', { exact: true })
  await page.clock.pauseAt(await page.evaluate(() => Date.now() + 500))
  const sent = nextValidate()
  await mine.fill('Later hours')
  await other.getByLabel('Weekdays', { exact: true }).fill('Early hours')
  await other.getByRole('button', { name: 'Save', exact: true }).click()
  await received
  await page.clock.resume()
  await sent
  await expect(mine).toHaveValue('Later hours')
  await expect(page.getByRole('button', { name: 'Save', exact: true })).toBeDisabled()
  await page.getByRole('button', { name: 'Use saved value' }).click()
  await expect(mine).toHaveValue('Early hours')
  await page.getByRole('button', { name: 'Save', exact: true }).click()
  await syncLV(page)
  await page.reload()
  await syncLV(page)
  await expect(mine).toHaveValue('Early hours')
})
