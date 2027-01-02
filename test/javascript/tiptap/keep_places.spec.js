const path = require('node:path')
const { test, expect } = require('../../../e2e/playwright/node_modules/@playwright/test')

// A list on a LiveView page while an editor writes in one of its rows, with the admin's
// own LiveSocket. The test is the server: it answers the join and sends the patches.
const source = path.resolve(__dirname, '../../../assets/src/initializeLiveSocket.js')

const fields = {
  'rich text': id => `<div id="${id}-text" phx-update="ignore"><div class="text" contenteditable="true">A quiet harbour</div></div>`,
  'text input': () => '<input class="text" type="text" value="A quiet harbour">',
  textarea: () => '<textarea class="text">A quiet harbour</textarea>',
}

// What is between the rows: nothing, the whitespace of a template, or the comments
// LiveView puts around each component in development
const between = {
  'side by side': row => row,
  'with whitespace': row => `\n  ${row}\n`,
  'with comments': row => `<!-- @caller --><!-- <MyApp.row> -->${row}<!-- </MyApp.row> -->\n`,
}

const row = (id, field = fields['rich text']) => `<div id="${id}" class="row"><b>${id}</b>${field(id)}</div>`
const list = (ids, { id = 'list', attrs = 'data-sortable-id="rows"', render = row, wrap = between['side by side'] } = {}) =>
  `<div id="${id}" class="list" ${attrs}>${[...ids].map(each => wrap(render(each))).join('')}</div>`

async function open(page, html) {
  let socket, topic
  let revision = 0
  const pushed = []
  await page.routeWebSocket('**/live/websocket*', ws => {
    socket = ws
    ws.onMessage(message => {
      const [join, ref, on, event] = JSON.parse(message)
      const reply = response => ws.send(JSON.stringify([join, ref, on, 'phx_reply', { status: 'ok', response }]))
      if (event === 'phx_join') {
        topic = on
        reply({ rendered: { s: ['', ''], 0: html + drawn(revision) }, liveview_version: '1.2.16' })
      } else if (event === 'event') pushed.push(reply)
      else reply({})
    })
  })
  const drawn = number => `<output id="drawn">${number}</output>`
  await page.goto('/tiptap.html')
  await page.evaluate(async source => {
    // Room to scroll above the first row and below the last
    document.head.insertAdjacentHTML('beforeend', '<style>#phx-page{padding:2000px 0}.row{height:150px}</style>')
    document.getElementById('fixture').innerHTML = '<div id="phx-page" data-phx-main data-phx-session="session" data-phx-static="static"></div>'
    const { default: initializeLiveSocket } = await import(source)
    window.heard = []
    const hear = event => function () {
      const ids = [...this.el.closest('.list').children].map(el => el.id).join('')
      window.heard.push(`${event} ${this.el.dataset.name} in ${ids}`)
    }
    window.live = initializeLiveSocket({
      Told: { mounted: hear('mounted'), destroyed() { window.heard.push(`destroyed ${this.el.dataset.name}`) } },
      Pushes: { mounted() { this.el.addEventListener('ask', () => this.pushEvent('ask', {})) } },
    })
  }, `/@fs${source}`)
  await expect(page.locator('#drawn')).toHaveText('0')
  return {
    send: html => socket.send(JSON.stringify([null, null, topic, 'diff', { 0: html + drawn(++revision) }])),
    show: async function (html) {
      this.send(html)
      await expect(page.locator('#drawn')).toHaveText(String(revision))
    },
    // The connection breaks, and the page is drawn with `next` when it is back
    rejoin: async next => {
      html = next
      revision++
      await socket.close({ code: 4001 })
      await expect(page.locator('#drawn')).toHaveText(String(revision))
    },
    pushed,
  }
}

// Which of the rows there are by now are taken out of the page, or moved in it
async function watchRows(page) {
  await page.evaluate(() => {
    window.taken = new Set()
    const rows = new Set(document.querySelectorAll('.row'))
    const watch = new MutationObserver(all => all.forEach(({ removedNodes }) => removedNodes.forEach(node => rows.has(node) && window.taken.add(node.id))))
    document.querySelectorAll('.list').forEach(list => watch.observe(list, { childList: true }))
  })
  return () => page.evaluate(() => [...window.taken].sort().join(''))
}

// Puts the caret after "A quiet", and says later whether all is as it was
async function writeIn(page, id) {
  await page.locator(`#${id} .text`).evaluate(el => {
    el.scrollIntoView({ block: 'center' })
    el.focus({ preventScroll: true })
    if (el.setSelectionRange) el.setSelectionRange(7, 7)
    else getSelection().collapse(el.firstChild, 7)
    window.writing = el
    window.top0 = el.getBoundingClientRect().top
  })
  return () => page.evaluate(() => {
    const el = window.writing
    return {
      focused: document.activeElement === el,
      caret: el.setSelectionRange ? el.selectionStart : getSelection().anchorOffset,
      moved: Math.round(el.getBoundingClientRect().top - window.top0),
    }
  })
}
const kept = { focused: true, caret: 7, moved: 0 }

const order = (page, id = 'list') => page.locator(`#${id}`).evaluate(el => [...el.children].map(({ id }) => id).join(''))

// What a colleague does to rows A–E, the row one writes in, and the rows that may move
const changes = [
  ['a row is added above', 'ABC', 'NABC', 'B', ''],
  ['a row is added right above', 'ABC', 'ANBC', 'B', ''],
  ['two rows are added above', 'ABC', 'NMABC', 'B', ''],
  ['rows are added on both sides', 'ABC', 'NAMBOC', 'B', ''],
  ['a row below goes to the top', 'ABCD', 'DABC', 'B', 'D'],
  ['a row above goes to the end', 'ABCD', 'BCDA', 'C', 'A'],
  ['two rows above change places', 'ABCD', 'BACD', 'D', '[AB]'],
  ['the row itself goes up', 'ABCD', 'CABD', 'C', 'AB'],
  ['the row itself goes down', 'ABCD', 'BCAD', 'A', 'BC'],
  ['the order is turned round', 'ABCDE', 'EDCBA', 'C', 'ABDE'],
  ['two rows above are removed', 'ABCD', 'CD', 'C', 'AB'],
  ['rows on both sides are removed', 'ABCDE', 'C', 'C', 'ABDE'],
  ['a removal above is undone', 'CD', 'ABCD', 'C', ''],
  ['it all happens at once', 'ABCDE', 'NEBDM', 'D', 'ACE'],
]

for (const [spacing, wrap] of Object.entries(between)) {
  for (const [name, field] of Object.entries(fields)) {
    test(`the caret stays in a ${name}, rows ${spacing}`, async ({ page }) => {
      const render = id => row(id, field)
      const server = await open(page, '')
      for (const [change, before, after, writing, moving] of changes) {
        await test.step(change, async () => {
          await server.show('')
          await server.show(list(before, { render, wrap }))
          const taken = await watchRows(page)
          const now = await writeIn(page, writing)
          await server.show(list(after, { render, wrap }))
          expect(await now()).toEqual(kept)
          expect(await order(page)).toBe(after)
          expect(await taken()).toMatch(new RegExp(`^${moving}$`))
          // No trace of what stood in for the new ones
          expect(await page.locator('#list').evaluate(el => [...el.childNodes].filter(node => node.nodeType === 8 && !node.data).length)).toBe(0)
        })
      }
    })
  }
}

test('a new row is mounted in its place, and no other again', async ({ page }) => {
  const told = id => `<div id="${id}" class="row" phx-hook="Told" data-name="${id}" phx-mounted='[["add_class",{"names":["is-here"]}]]'>
    <i id="${id}-in" phx-hook="Told" data-name="${id}-in"></i>${fields['rich text'](id)}</div>`
  const server = await open(page, list('ABC', { render: told }))
  const now = await writeIn(page, 'B')
  await page.evaluate(() => {
    window.heard.length = 0
    document.getElementById('B').classList.add('is-written-in')
    window.live.js().addClass(document.getElementById('B'), 'is-held')
  })
  await server.show(list('NAMB', { render: told }))
  expect(await page.evaluate(() => window.heard)).toEqual([
    'mounted N in NAMB', 'mounted N-in in NAMB', 'mounted M in NAMB', 'mounted M-in in NAMB', 'destroyed C-in', 'destroyed C',
  ])
  await expect(page.locator('#N')).toHaveClass(/is-here/)
  await expect(page.locator('#B')).toHaveClass(/is-held/)
  expect(await now()).toEqual(kept)
})

test('an embed in a row below goes on', async ({ page }) => {
  const embed = id => row(id, id === 'C' ? () => '<iframe srcdoc="A film"></iframe>' : fields['text input'])
  const server = await open(page, list('ABCDE', { render: embed }))
  const now = await writeIn(page, 'B')
  const film = () => page.locator('#C iframe').evaluate(el => el.contentWindow.playing === true)
  await page.locator('#C iframe').evaluate(el => { el.contentWindow.playing = true })
  for (const rows of ['NABCDE', 'ENABCD', 'DABCM']) {
    await server.show(list(rows, { render: embed }))
    expect(await order(page)).toBe(rows)
    expect(await film()).toBe(true)
    expect(await now()).toEqual(kept)
  }
})

// As `inputs_for` draws the rows of a table: the ids are the row's, the names tell its place
test('a row whose inputs are named by its place keeps its text, and gets the names of its new one', async ({ page }) => {
  const table = ids => `<form id="form">${list(ids, { render: id => `<div id="${id}" class="row"><input type="hidden" name="rows[${ids.indexOf(id)}][key]" value="${id}"><input type="hidden" name="sort[]" value="${ids.indexOf(id)}">${['name', 'role'].map(field => `<input class="${field === 'name' ? 'text' : ''}" type="text" id="${id}-${field}" name="rows[${ids.indexOf(id)}][${field}]" value="${id} ${field}">`).join('')}</div>` })}</form>`
  const server = await open(page, table('ABC'))
  const now = await writeIn(page, 'B')
  const moves = [['a row is added above', 'NABC'], ['hers goes to the top', 'BNAC'], ['and to the end', 'NACB'], ['what is above goes', 'CB']]
  for (const [change, rows] of moves) {
    await test.step(change, async () => {
      await page.keyboard.type('!')
      await server.show(table(rows))
      const at = rows.indexOf('B')
      expect(await page.evaluate(at => {
        const data = new FormData(document.getElementById('form'))
        return [`rows[${at}][key]`, `rows[${at}][role]`].map(name => data.get(name))
      }, at)).toEqual(['B', 'B role'])
      await expect(page.locator('#B-name')).toHaveAttribute('name', `rows[${at}][name]`)
      expect(await now()).toMatchObject({ focused: true, moved: 0 })
    })
  }
  await expect(page.locator('#B-name')).toHaveValue('B name'.slice(0, 7) + '!!!!')
})

test('a row goes to another list', async ({ page }) => {
  const lists = (one, other) => list(one, { id: 'list' }) + list(other, { id: 'other' })
  const server = await open(page, lists('ABC', 'DEF'))
  const now = await writeIn(page, 'E')
  await server.show(lists('AC', 'NBDMEF'))
  expect([await order(page), await order(page, 'other')]).toEqual(['AC', 'NBDMEF'])
  await server.show(lists('DACN', 'BEMF'))
  expect([await order(page), await order(page, 'other')]).toEqual(['DACN', 'BEMF'])
  await expect(page.locator('.row')).toHaveCount(8)
  expect(await now()).toEqual(kept)
})

test('a list that waits for an answer', async ({ page }) => {
  const asking = ids => list(ids, { attrs: 'data-sortable-id="rows" phx-hook="Pushes"' })
  const server = await open(page, asking('ABC'))
  const now = await writeIn(page, 'B')
  await page.locator('#list').evaluate(el => el.dispatchEvent(new Event('ask')))
  await expect.poll(() => server.pushed.length).toBe(1)
  await server.show(asking('NCAB'))
  expect(await order(page)).toBe('ABC')
  server.pushed[0]({})
  await expect.poll(() => order(page)).toBe('NCAB')
  expect(await now()).toEqual(kept)
})

test('what stands beside the rows without an id stays, and comes and goes', async ({ page }) => {
  const beside = (ids, note) => `<div id="list" class="list" data-sortable-id="rows"><input type="hidden" name="drop[]">${note}${[...ids].map(id => row(id)).join('')}<p>${ids.length}</p></div>`
  const server = await open(page, beside('ABC', ''))
  const now = await writeIn(page, 'B')
  for (const [ids, note] of [['NABC', '<em>A note</em>'], ['CNAB', '<em>A note</em>'], ['AB', '']]) {
    await server.show(beside(ids, note))
    await expect(page.locator('#list')).toHaveText([note && 'A note', ...[...ids].map(id => `${id}A quiet harbour`), String(ids.length)].join(''))
    expect(await now()).toEqual(kept)
  }
})

test('one move puts a list nobody writes in in order', async ({ page }) => {
  const server = await open(page, list('ABCD'))
  const taken = await watchRows(page)
  await server.show(list('DABC'))
  expect(await order(page)).toBe('DABC')
  expect(await taken()).toBe('D')
})

test('a stream keeps its own order', async ({ page }) => {
  await open(page, list('ABC', { attrs: 'phx-update="stream" data-sortable-id="rows"' }))
  const now = await writeIn(page, 'B')
  const same = await page.evaluate(async source => {
    const { keepPlaces } = await import(source)
    const list = document.getElementById('list')
    const to = list.cloneNode(true)
    to.prepend(to.lastElementChild)
    const sent = to.innerHTML
    keepPlaces(list, to)
    return sent === to.innerHTML
  }, `/@fs${source.replace('initializeLiveSocket', 'keepPlaces')}`)
  expect(same).toBe(true)
  expect(await order(page)).toBe('ABC')
  expect(await now()).toEqual(kept)
})

test('what is written in keeps its place in a drawer, and the page when it is out of view', async ({ page }) => {
  const drawer = ids => `<div id="drawer" style="position:fixed;inset:0 0 auto;height:400px;overflow:auto"><div style="padding:900px 0">${list(ids)}</div></div>`
  let server = await open(page, drawer('ABC'))
  let now = await writeIn(page, 'B')
  const scrolled = () => page.evaluate(() => window.scrollY)
  const before = await scrolled()
  await server.show(drawer('NABC'))
  expect(await now()).toEqual(kept)
  expect(await scrolled()).toBe(before)

  await page.unrouteAll()
  server = await open(page, list('ABC'))
  now = await writeIn(page, 'B')
  await page.evaluate(() => window.scrollTo({ top: 0, behavior: 'instant' }))
  await server.show(list('NABC'))
  expect(await scrolled()).toBe(0)
  expect(await now()).toMatchObject({ focused: true, caret: 7 })
})

// The browser holds nothing there
test('what is written in keeps its place while the page is at its very top', async ({ page }) => {
  const top = ids => `<div style="margin-top:-2000px">${list(ids)}</div>`
  const server = await open(page, top('ABC'))
  const now = await writeIn(page, 'B')
  expect(await page.evaluate(() => window.scrollY)).toBe(0)
  await server.show(top('ANBC'))
  expect(await now()).toEqual(kept)
})

test('the page stays when a colleague hides what is written in', async ({ page }) => {
  const server = await open(page, list('ABC'))
  await writeIn(page, 'B')
  const before = await page.evaluate(() => window.scrollY)
  await server.show(list('ABC', { render: id => row(id).replace('class="row"', `class="row"${id === 'B' ? ' hidden' : ''}`) }))
  await expect(page.locator('#B')).toBeHidden()
  await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
  expect(await page.evaluate(() => window.scrollY)).toBe(before)
})

test('a code field that scrolls in itself is held by its box', async ({ page }) => {
  const code = id => `<div id="${id}-code" phx-update="ignore"><div class="cm-editor"><div class="cm-scroller" style="height:100px;overflow:auto"><div class="text cm-content" contenteditable="true" style="height:900px">A quiet harbour</div></div></div></div>`
  const server = await open(page, list('ABC', { render: id => row(id, code) }))
  await writeIn(page, 'B')
  const box = () => page.locator('#B .cm-editor').evaluate(el => [Math.round(el.getBoundingClientRect().top), el.firstChild.scrollTop])
  await page.locator('#B .cm-scroller').evaluate(el => { el.scrollTop = 200 })
  const before = await box()
  await server.show(list('NABC', { render: id => row(id, code) }))
  expect(await box()).toEqual(before)
})

test('what the editor scrolls in the same frame stays', async ({ page }) => {
  const drawer = ids => `<div id="drawer" style="position:fixed;inset:0 0 auto;height:400px;overflow:auto"><div style="padding:900px 0">${list(ids)}</div></div>`
  const server = await open(page, drawer('ABC'))
  await writeIn(page, 'B')
  const scrolled = () => page.locator('#drawer').evaluate(el => el.scrollTop)
  const before = await scrolled()
  await page.evaluate(() => window.addEventListener('phx:update', () => requestAnimationFrame(() => { document.getElementById('drawer').scrollTop += 40 }), { once: true }))
  await server.show(drawer('NABC'))
  await page.evaluate(() => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))))
  expect(await scrolled()).toBe(before + 150 + 40)
})

// The root of a component has LiveView's own id (`data-phx-id`), if it has none itself
test('components without an id are told apart', async ({ page }) => {
  const parts = (names, count) => `<div id="list" class="list"><p id="head">${count}</p>${names.map(name => `<div data-phx-id="${name}" class="row"><b>${name}</b>${fields['rich text'](name.slice(0, 1))}</div>`).join('')}</div>`
  const server = await open(page, parts(['a1', 'b2', 'c3'], 3))
  await page.evaluate(() => document.querySelectorAll('.row').forEach(row => { row.querySelector('.text').name = row.textContent }))
  const write = () => page.locator('#b-text .text').evaluate(el => { el.focus(); getSelection().collapse(el.firstChild, 7); window.writing = el })
  const still = () => page.evaluate(() => [document.activeElement === window.writing, getSelection().anchorOffset])
  await write()
  await server.show(parts(['n9', 'a1', 'b2', 'c3'], 4))
  await expect(page.locator('#list b')).toHaveText(['n9', 'a1', 'b2', 'c3'])
  expect(await still()).toEqual([true, 7])
  await server.show(parts(['c3', 'b2', 'm8'], 3))
  await expect(page.locator('#list b')).toHaveText(['c3', 'b2', 'm8'])
  expect(await still()).toEqual([true, 7])
})

// LiveView has numbered them anew by then
test('a component without an id keeps the caret when LiveView joins again', async ({ page }) => {
  const parts = (ids, name) => `<div id="list" class="list">${[...ids].map(id => row(id)).join('')}<div data-phx-id="${name}" class="row">${fields['rich text']('own')}</div></div>`
  const server = await open(page, parts('A', 'c1'))
  await page.locator('#own-text .text').evaluate(el => { el.focus(); getSelection().collapse(el.firstChild, 7); window.writing = el })
  await server.rejoin(parts('NA', 'c9'))
  expect(await page.evaluate(() => [document.activeElement === window.writing, getSelection().anchorOffset])).toEqual([true, 7])
  await expect(page.locator('.row')).toHaveCount(3)
})

test('a text being composed goes on being composed', async ({ page }) => {
  const server = await open(page, list('ABC'))
  const now = await writeIn(page, 'B')
  const ime = await page.context().newCDPSession(page)
  await ime.send('Input.imeSetComposition', { text: 'ご', selectionStart: 1, selectionEnd: 1 })
  await server.show(list('CNAB'))
  await ime.send('Input.insertText', { text: '語' })
  await page.keyboard.type('!')
  await expect(page.locator('#B .text')).toHaveText('A quiet語! harbour')
  expect(await now()).toEqual({ ...kept, caret: 9 })
})
