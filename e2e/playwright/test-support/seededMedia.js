import { expect } from '@playwright/test'

// Media as an upload leaves it once processed (E2EFixtureController's
// seeded_media), for tests whose subject is not the upload: processed images,
// an image gallery, video records with no file, or files in the file library,
// one per name in `files` from playwright/fixtures. A gallery given a name
// twice holds that image twice. With `entry`
// ({ schema, id }), the asset field the config target names takes the image,
// the video or the gallery.
//
//   await seededMedia(page, 'image', 'image:E2eProject.Projects.Project:listing_image', ['image.jpg'],
//     { schema: 'E2eProject.Projects.Project', id: 3 })
export async function seededMedia(page, type, configTarget, files, entry) {
  const response = await page.request.post('/e2e/seeded-media', {
    data: { type, config_target: configTarget, files, entry },
  })
  expect(response.ok(), await response.text()).toBeTruthy()
  return response.json()
}
