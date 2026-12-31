import { test, expect } from '../../test-support/setupAuth'
import { syncLV, workStored } from '../../utils'
test('an empty textarea', async ({ page, secondUserPage: peer }) => {
  test.setTimeout(60000)
  const { id } = await (await page.request.post('/e2e/drafts/long-page', { data: { count: 1 } })).json()
  for (const on of [page, peer]) { await on.goto(`/admin/pages/update/${id}`); await expect(on.locator('.header-block textarea')).toHaveCount(1, { timeout: 30000 }); await syncLV(on) }
  const s = '[name="page[meta_description]"]'
  const look = async l => console.log(`ZZ ${l} ` + await page.evaluate(s => { const e = document.querySelector(s); return JSON.stringify([e.value, e.defaultValue, e.childNodes.length]) }, s))
  await look('loaded')
  await peer.evaluate(s => { const e = document.querySelector(s); e.value = 'Bob'; e.dispatchEvent(new Event('input', { bubbles: true })); e.dispatchEvent(new Event('blur')) }, s)
  await workStored(peer); await expect(page.locator(s)).toHaveValue('Bob')
  await look('Bob filled it, seen')
  await page.keyboard.press('ControlOrMeta+s'); await syncLV(page)
})
