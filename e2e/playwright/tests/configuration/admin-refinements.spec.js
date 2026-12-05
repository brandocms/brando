import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'
import { writeFile } from 'node:fs/promises'

async function screenshot(page, testInfo, name) {
  await page.evaluate(() => window.scrollTo(0, 0))
  await page.screenshot({ path: testInfo.outputPath(name + '.png'), fullPage: true })
  const measurements = await page.evaluate(() => {
    const selectors = ['.workspace-heading', '.content-list .list-row']
    return Object.fromEntries(selectors.map(selector => [selector, [...document.querySelectorAll(selector)].map(el => {
      const css = getComputedStyle(el)
      const box = el.getBoundingClientRect()
      return { text: el.textContent.trim().slice(0, 90), x: box.x, y: box.y, width: box.width, height: box.height,
        font: css.fontSize, lineHeight: css.lineHeight, marginTop: css.marginTop, marginBottom: css.marginBottom,
        paddingTop: css.paddingTop, paddingBottom: css.paddingBottom, borderTop: css.borderTopWidth, borderBottom: css.borderBottomWidth }
    })]))
  })
  await writeFile(testInfo.outputPath(name + '.json'), JSON.stringify(measurements, null, 2))
  const detail = { 'galleries-desktop': '.galleries-workspace' }[name]
  if (detail && await page.locator(detail).count()) {
    await page.locator(detail).screenshot({ path: testInfo.outputPath(name + '-detail.png') })
  }
}
async function narrow(page) {
  await page.setViewportSize({ width: 390, height: 844 })
  await page.waitForTimeout(650)
  await expect.poll(() => page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390)
}
async function norwegian(page) {
  expect((await page.request.post('/e2e/setup_fixtures/norwegian-admin-user')).ok()).toBeTruthy()
}

test('galleries share the resource listing design', async ({ page }, testInfo) => {
  await page.setViewportSize({ width: 1440, height: 1000 })
  await page.request.post('/e2e/setup_fixtures/gallery-preview')
  await norwegian(page)
  await page.goto('/admin/assets/galleries')
  await syncLV(page)
  await expect(page.getByRole('heading', { name: 'Gallerier', exact: true })).toBeVisible()
  // The only tool is the usage filter, translated.
  await expect(page.locator('.list-tools-wrapper')).toContainText('Ikke i bruk')
  await expect(page.locator('.content-list .list-row')).toHaveCount(2)
  await screenshot(page, testInfo, 'galleries-desktop')
  await narrow(page)
  const firstRow = page.locator('.content-list .list-row').first()
  const cover = await firstRow.locator('.cover').boundingBox()
  const title = await firstRow.locator('.main-content > div:has(> .entry-link)').boundingBox()
  expect(title.x - (cover.x + cover.width)).toBeGreaterThanOrEqual(8)
  expect(title.width).toBeGreaterThan(180)
  await screenshot(page, testInfo, 'galleries-mobile')
})
