import { test, expect } from '../../test-support/setupAuth'
import { replies } from '../../test-support/latency'
import { setEntryStatus, syncLV } from '../../utils'

const sharing = async (page, action) => {
  const response = await page.request.post('/e2e/collaborative-text/' + action)
  expect(response.ok(), await response.text()).toBeTruthy()
}

const headline = page => page.locator('.entry-block').getByLabel('Headline', { exact: true })

async function openEntry(page) {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBe(true)
  await page.goto('/admin/pages/create')
  await syncLV(page)
  await setEntryStatus(page, 'published')
  await page.locator('#page_title').fill('Coastal gardens')
  await page.locator('#page_uri').fill('coastal-gardens')
  await page.getByRole('button', { name: 'Legg til blokk', exact: true }).last().click()
  await page.getByRole('button', { name: '05 LIVE PREVIEW TEST' }).click()
  await page.getByRole('button', { name: 'HEEx-paritet', exact: true }).click()
  await expect(headline(page)).toHaveValue('HEEx headline')
  await page.getByTestId('split-dropdown-button').click()
  await page.getByRole('button', { name: 'Lagre og redigér videre' }).click()
  await expect(page).toHaveURL(/\/update\//)

  await sharing(page, 'on')
  await page.reload()
  await syncLV(page)
  await page.locator('.brando-form[data-text-session]').evaluate(async el => { await el.brandoSession })
  await expect(headline(page)).toHaveValue('HEEx headline')
}

function observeSave(socket) {
  const order = []
  const written = socket.sent(message => {
    const [, , , type, frame] = JSON.parse(message)
    if (type !== 'event') return false
    if (frame.event === 'shared_text') {
      if (frame.value.bind) order.push('bind')
      if (frame.value.update) order.push('update')
    }
    if (frame.event === 'validate_block') order.push('validate')
    if (frame.event === 'save_form') order.push(frame.value.token == null ? 'collect' : 'write')
    return order.at(-1) === 'write'
  })
  return { order, written }
}

test.afterEach(async ({ page }) => sharing(page, 'off'))

for (const action of ['save and continue', 'save and close', 'save button']) {
  test(action + ' includes a block edit made before its shared text connected', async ({ page }) => {
    const socket = await replies(page)
    await openEntry(page)
    const input = headline(page)
    const { order, written } = observeSave(socket)

    // Hold the bind reply and all following frames in order. Release as soon
    // as the action was dispatched, so the edit can go out before collection.
    socket.hold()
    const stay = action === 'save and continue'
    await input.fill(stay ? 'Orchard' : 'Orchard gardens')
    expect(await input.evaluate(el => el.brandoText?.changed && !el.brandoText.binding)).toBe(true)
    if (stay) {
      await page.keyboard.press('ControlOrMeta+s')
      await page.keyboard.insertText(' gardens')
      await page.keyboard.press('ControlOrMeta+s')
    } else if (action === 'save button') {
      await page.getByTestId('submit').click()
    } else {
      await page.keyboard.press('ControlOrMeta+Shift+s')
    }
    socket.release()

    await written
    expect(order).toEqual(['bind', 'update', 'collect', 'write'])
    if (stay) {
      await expect(input).toBeFocused()
    } else {
      await expect(page).toHaveURL(/\/admin\/pages$/)
    }
    // Read the published value independently of the editor's shared document.
    await expect.poll(async () => {
      const response = await page.request.get('/coastal-gardens')
      expect(response.ok()).toBe(true)
      return response.text()
    }).toContain('<h2 class="heex-headline">Orchard gardens</h2>')
  })
}

test('a refused bind cancels the save and the next save keeps the edit', async ({ page }) => {
  const socket = await replies(page)
  await openEntry(page)
  const input = headline(page)
  // Request an unknown path once. The server refuses the binding and the
  // real input must return to ordinary block validation, even after blur.
  await input.evaluate(el => window.liveSocket.owner(el, view => {
    const hook = view.getHook(el.closest('.brando-form'))
    const push = hook.pushEventTo.bind(hook)
    hook.pushEventTo = (target, event, payload, reply) => {
      if (event === 'shared_text' && payload.bind) {
        hook.pushEventTo = push
        return push(target, event, { ...payload, path: ['unknown'] }, reply)
      }
      return push(target, event, payload, reply)
    }
  }))
  const { order, written } = observeSave(socket)
  socket.hold()
  await input.fill('Island gardens')
  await page.getByTestId('submit').click()
  socket.release()
  await expect.poll(() => order).toContain('validate')
  await syncLV(page)
  expect(order).toEqual(['bind', 'validate'])
  await expect(input).toHaveValue('Island gardens')
  await page.getByTestId('submit').click()
  await written
  expect(order).toEqual(['bind', 'validate', 'collect', 'write'])
  await expect(page).toHaveURL(/\/admin\/pages$/)
  await page.goto('/coastal-gardens')
  await expect(page.locator('.heex-headline')).toHaveText('Island gardens')
})
