import { test, expect } from '../../test-support/setupAuth'
import { syncLV } from '../../utils'
import { seededMedia } from '../../test-support/seededMedia'

const SCHEMA = 'E2eProject.Projects.Project'

async function factory(page, schema, attributes) {
  const response = await page.request.post('/__e2e/db/factory', {
    data: { schema, attributes, creator_id: 1, fields: ['id'] },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}

// A gallery can hold one image twice, and each is dragged by itself: the order
// the drag sends names the pictures, not their images. An alt text on one tells
// the two apart.
test('an image used twice is dragged one use at a time, and both editors see it', async ({ page, secondUserPage }) => {
  const client = await factory(page, 'E2eProject.Projects.Client', {
    name: 'Harbour',
    slug: 'harbour',
    status: 'published',
    language: 'en',
  })
  const project = await factory(page, SCHEMA, {
    title: 'Harbour',
    slug: 'harbour',
    client_id: client.id,
    introduction: '<p>Intro</p>',
    status: 'published',
    language: 'en',
  })
  const files = ['image.jpg', 'image2.jpg', 'image.jpg']
  const target = `gallery:${SCHEMA}:project_gallery`
  const { assets } = await seededMedia(page, 'gallery', target, files, { schema: SCHEMA, id: project.id })

  const pages = [page, secondUserPage]
  const pictures = view => view.locator('.gallery-input .gallery-object')
  const images = view => pictures(view).evaluateAll(nodes => nodes.map(node => Number(node.dataset.id)))
  const described = view => pictures(view).evaluateAll(nodes => nodes.map(node => !!node.querySelector('button[aria-label="Alt text"]')))

  // Each picture by its image and whether it has an alt text here
  const shows = async (view, expected) => {
    await expect.poll(async () => [await images(view), await described(view)]).toEqual([
      expected.map(([image]) => image),
      expected.map(([, alt]) => alt),
    ])
  }

  const drag = async (view, from, to) => {
    await pictures(view).nth(to).scrollIntoViewIfNeeded()
    const source = await pictures(view).nth(from).locator('img').boundingBox()
    const target = await pictures(view).nth(to).locator('img').boundingBox()
    await view.mouse.move(source.x + source.width / 2, source.y + source.height / 2)
    await view.mouse.down()
    await view.mouse.move(source.x + source.width / 2 + 12, source.y + source.height / 2, { steps: 4 })
    await view.mouse.move(target.x + (to < from ? 4 : target.width - 4), target.y + target.height / 2, { steps: 25 })
    await view.mouse.up()
    await syncLV(view)
  }

  const [quay, ferry] = assets.map(asset => asset.id)
  const first = [quay, false]
  const other = [ferry, false]
  const last = [quay, true]

  for (const view of pages) {
    await view.goto(`/admin/projects/projects/update/${project.id}`)
    await syncLV(view)
    await shows(view, [first, other, [quay, false]])
  }

  await pictures(page).nth(2).getByRole('button', { name: 'No alt text' }).click()
  const alt = page.locator('.gallery-input textarea.gallery-text-editor-input')
  await alt.fill('Again')
  await alt.press('Enter')
  for (const view of pages) await shows(view, [first, other, last])

  await drag(page, 2, 0)
  for (const view of pages) await shows(view, [last, first, other])

  // The other use, by the other editor
  await drag(secondUserPage, 1, 2)
  for (const view of pages) await shows(view, [last, other, first])

  await page.getByTestId('submit').click()
  await expect(page).toHaveURL(/\/projects\/projects$/, { timeout: 30000 })
  await page.goto(`/admin/projects/projects/update/${project.id}`)
  await syncLV(page)
  await shows(page, [last, other, first])
})
