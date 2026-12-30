// What a page pushes, and what of it locks an element with blocks in it: a hook's
// push locks the hook's element until the server answers, and a block that moves
// meanwhile is drawn without its fields (`assets/src/hooks/PushSource`).
//
//   const locks = await blockLocks(page) // or a frame, once it is loaded
//   ...
//   const { sent, around } = await locks()
//
// `sent` are the names of the events, `around` those that locked blocks, with
// the element they locked.
export const blockLocks = async page => {
  await page.evaluate(() => {
    window.blockLocks = { sent: [], around: [] }
    document.addEventListener('phx:push', ({ detail }) => {
      window.blockLocks.sent.push(detail.event)
      for (const el of document.querySelectorAll('[data-phx-ref-lock]')) {
        if (!el.querySelector('.block[data-block-uid]:not(.ref_block)')) continue
        window.blockLocks.around.push(`${detail.event}: ${el.classList[0]}`)
      }
    })
  })
  return () => page.evaluate(() => window.blockLocks)
}
