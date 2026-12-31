import { test, expect } from '../../test-support/setupAuth'
import { syncLV, routeLiveSocket, dropConnection, workStored } from '../../utils'

const look = async (page, label, names) => {
  const out = await page.evaluate(names => names.map(selector => {
    const els = [...document.querySelectorAll(selector)]
    const el = els[0]
    if (!el) return `${selector}: none`
    if (el.type === 'radio') return `radio: shows ${els.find(e => e.checked)?.value}, default ${els.find(e => e.defaultChecked)?.value}`
    if (el.type === 'checkbox') return `checkbox: shows ${el.checked}, default ${el.defaultChecked}`
    if (el.options) return `select: shows ${el.value}, default ${[...el.options].find(o => o.defaultSelected)?.value}`
    return `${el.tagName}/${el.type} ${el.name.slice(-28)}: shows ${JSON.stringify(el.value.slice(0, 40))}, default ${JSON.stringify(el.defaultValue.slice(0, 40))}`
  }), names)
  console.log(`ZZ ${label}\n${out.map(l => `ZZ      ${l}`).join('\n')}`)
}

test('page', async ({ page, secondUserPage: peer }) => {
  test.setTimeout(120000)
  const response = await page.request.post('/e2e/drafts/long-page', { data: { count: 2 } })
  const { id } = await response.json()
  await routeLiveSocket(page)
  for (const on of [page, peer]) { await on.goto(`/admin/pages/update/${id}`); await expect(on.locator('.header-block textarea')).toHaveCount(2, { timeout: 30000 }); await syncLV(on) }
  const sel = ['[name="page[title]"]', '.header-block textarea', '[name="page[meta_description]"]']
  await look(page, '0 loaded', sel)
  for (const [i, s] of sel.entries()) {
    const mine = page.locator(s).first(), theirs = peer.locator(s).first()
    if (!await mine.count() || !await mine.isVisible()) { console.log('ZZ skip', s); continue }
    await mine.click(); await mine.pressSequentially(' mine'); await workStored(page); await syncLV(page)
    await look(page, `1 typed, stored, focused`, [s])
    await mine.blur(); await syncLV(page)
    await look(page, `2 left`, [s])
    await theirs.fill('Bob one'); await theirs.blur(); await workStored(peer); await syncLV(peer); await expect(mine).toHaveValue('Bob one')
    await look(page, `3 Bob changed it, seen`, [s])
    await mine.focus(); await syncLV(page)
    await peer.evaluate(s => { const el = document.querySelector(s); el.value = 'Bob two'; el.dispatchEvent(new Event('input', { bubbles: true })) }, s)
    await workStored(peer); await syncLV(peer); await syncLV(page)
    await look(page, `4 Bob changed it again while Ann is in it`, [s])
    await mine.blur(); await syncLV(page)
    await look(page, `4b Ann left`, [s])
    // emptied, and filled again by Bob
    await theirs.fill(''); await theirs.blur(); await workStored(peer); await expect(mine).toHaveValue('')
    await look(page, `5 Bob emptied it`, [s])
    await theirs.fill('Bob three'); await theirs.blur(); await workStored(peer); await expect(mine).toHaveValue('Bob three')
    await look(page, `6 Bob filled it`, [s])
  }
  await dropConnection(page)
  for (const s of sel) { const el = page.locator(s).first(); if (await el.isVisible()) await el.fill('Offline') }
  await look(page, '7 typed offline', sel)
})

test('project', async ({ page, secondUserPage: peer }) => {
  test.setTimeout(120000)
  const factory = async (schema, attributes) => (await page.request.post('/__e2e/db/factory', { data: { schema, attributes, creator_id: 1, fields: ['id'] } })).json()
  const client = await factory('E2eProject.Projects.Client', { name: 'A client', slug: 'a-client', status: 'published', language: 'en' })
  const project = await factory('E2eProject.Projects.Project', { title: 'A project', slug: 'a-project', client_id: client.id, introduction: '<p>Saved.</p>', status: 'draft', language: 'en', full_case: false })
  await routeLiveSocket(page)
  for (const on of [page, peer]) { await on.goto(`/admin/projects/projects/update/${project.id}`); await syncLV(on) }
  const inputs = await page.evaluate(() => [...document.querySelectorAll('.brando-form form [name^="project["]')].map(e => `${e.tagName}/${e.type} ${e.name}`))
  console.log('ZZ INPUTS ' + [...new Set(inputs)].join(' | '))
  const sel = ['input[type=checkbox][name="project[full_case]"]', 'input[type=radio][name="project[status]"]', '[name="project[introduction]"]']
  await look(page, '0 loaded', sel)
  await page.locator(sel[0]).evaluate(e => e.click()); await workStored(page); await syncLV(page)
  await look(page, '1 Ann ticked it, stored', [sel[0]])
  const editor = on => on.getByRole('textbox', { name: 'Introduction', exact: true })
  await editor(page).fill('Mine'); await workStored(page); await syncLV(page)
  await look(page, '1 Ann typed, stored', [sel[2]])
  await page.locator('[name="project[title]"]').focus(); await syncLV(page)
  await look(page, '2 left', [sel[2]])
  await editor(peer).fill('Bob'); await peer.locator('[name="project[title]"]').focus(); await workStored(peer); await expect(editor(page)).toHaveText('Bob')
  await look(page, '3 Bob changed it, seen', [sel[2]])
  await peer.locator(sel[1]).nth(1).evaluate(e => e.click()); await workStored(peer); await syncLV(page)
  await look(page, '3 Bob chose another status', [sel[1]])
  await dropConnection(page)
  await editor(page).fill('Offline')
  await page.locator(sel[1]).nth(2).evaluate(e => e.click())
  await page.locator(sel[0]).evaluate(e => e.click())
  await look(page, '7 changed offline', sel)
})
