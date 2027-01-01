import { test } from 'node:test'
import assert from 'node:assert/strict'
import { agree, draw, drawn, valueOf, write } from '../../assets/src/Presence/drawn.js'

// What the server drew last in a control (`assets/src/Presence/drawn.js`). The controls
// are stand-ins that keep their defaults as a browser does.

const form = () => ({ elements: [] })

function control(owner, name, value, { type = 'text', on = false } = {}) {
  const el = { form: owner, name, type, checked: on, defaultChecked: on, closest: () => null }
  if (type === 'hidden') {
    // Its value is its default
    el.attribute = value
    for (const key of ['value', 'defaultValue']) {
      Object.defineProperty(el, key, { get: () => el.attribute, set: value => { el.attribute = `${value ?? ''}` } })
    }
  } else Object.assign(el, { value, defaultValue: value })
  owner.elements.push(el)
  return el
}

test('a text says what was drawn, whatever is typed in it, and what the server has of that', () => {
  const title = control(form(), 'page[title]', 'Drawn')
  title.value = 'Typed'
  assert.equal(drawn(title), 'Drawn')
  agree(title, 'Typed')
  assert.deepEqual([title.value, drawn(title)], ['Typed', 'Typed'])
  title.value = 'Typed on'
  agree(title, 'Typed')
  assert.deepEqual([title.value, drawn(title)], ['Typed on', 'Typed'])
  draw(title, 'Theirs')
  assert.deepEqual([title.value, drawn(title)], ['Theirs', 'Theirs'])
})

test('a radio is its group, and a checkbox one of its two values or a part of a list', () => {
  const main = form()
  const [draft, published, pending] = ['draft', 'published', 'pending']
    .map(value => control(main, 'page[status]', value, { type: 'radio', on: value === 'draft' }))
  const choose = chosen => { for (const radio of [draft, published, pending]) radio.checked = radio === chosen }
  choose(published)
  assert.deepEqual([valueOf(published), drawn(published)], ['published', 'draft'])
  choose(pending)
  agree(published, 'published')
  assert.deepEqual([valueOf(pending), drawn(pending)], ['pending', 'published'])

  control(main, 'page[on]', 'false', { type: 'hidden' })
  const on = control(main, 'page[on]', 'true', { type: 'checkbox' })
  on.checked = true
  assert.deepEqual([valueOf(on), drawn(on)], ['true', 'false'])
  agree(on, 'true')
  assert.equal(drawn(on), 'true')

  control(main, 'page[tags][]', '', { type: 'hidden' })
  const [a, b] = ['a', 'b'].map(value => control(main, 'page[tags][]', value, { type: 'checkbox', on: value === 'a' }))
  b.checked = true
  assert.deepEqual([valueOf(b), drawn(b)], [['', 'a', 'b'], ['', 'a']])
  agree(b, ['', 'a', 'b'])
  assert.deepEqual([drawn(a), a.checked], [['', 'a', 'b'], true])
})

test('a select says which option was drawn as chosen, or the first', () => {
  const options = ['', 'a', 'b'].map(value => ({ value, selected: value === '', defaultSelected: false }))
  const select = { type: 'select-one', name: 'page[kind]', form: form(), options, value: '', closest: () => null }
  const choose = value => { for (const option of options) option.selected = option.value === value }
  choose('b')
  assert.deepEqual([valueOf(select), drawn(select)], ['b', ''])
  agree(select, 'b')
  choose('a')
  assert.deepEqual([valueOf(select), drawn(select)], ['a', 'b'])
})

test('what the server has is put in every control, with the editor in it or not', () => {
  const main = form()
  const radios = ['draft', 'published'].map(value => control(main, 'page[status]', value, { type: 'radio', on: value === 'draft' }))
  draw(radios[0], 'published')
  assert.deepEqual(radios.map(({ checked, defaultChecked }) => [checked, defaultChecked]), [[false, false], [true, true]])

  control(main, 'page[on]', 'false', { type: 'hidden' })
  const on = control(main, 'page[on]', 'true', { type: 'checkbox', on: true })
  draw(on, 'false')
  assert.deepEqual([on.checked, drawn(on)], [false, 'false'])

  control(main, 'page[tags][]', '', { type: 'hidden' })
  const tags = ['a', 'b'].map(value => control(main, 'page[tags][]', value, { type: 'checkbox', on: value === 'a' }))
  draw(tags[0], ['', 'b'])
  assert.deepEqual(tags.map(({ checked }) => checked), [false, true])

  const options = ['one', 'two'].map(value => ({ value, selected: value === 'one', defaultSelected: value === 'one' }))
  const select = { form: main, name: 'page[size]', type: 'select-one', options }
  draw(select, 'two')
  assert.deepEqual([valueOf(select), drawn(select)], ['two', 'two'])

  const year = control(main, 'page[year]', '1999', { type: 'number' })
  draw(year, '2001')
  assert.deepEqual([year.value, drawn(year)], ['2001', '2001'])
})

test('a hidden input says what a widget wrote over', () => {
  const text = control(form(), 'page[text]', '<p>Drawn</p>', { type: 'hidden' })
  write(text, '<p>Typed</p>')
  write(text, '<p>Typed on</p>')
  assert.deepEqual([text.value, drawn(text)], ['<p>Typed on</p>', '<p>Drawn</p>'])
  // The server's answer to the typing is the same
  text.value = '<p>Typed on</p>'
  assert.equal(drawn(text), '<p>Drawn</p>')
  // LiveView draws a colleague's
  text.value = '<p>Theirs</p>'
  write(text, '<p>Over theirs</p>')
  assert.equal(drawn(text), '<p>Theirs</p>')
  agree(text, '<p>Over theirs</p>')
  write(text, '<p>More</p>')
  assert.equal(drawn(text), '<p>Over theirs</p>')
})

// Its present value would say that the editor changed nothing
test('a hidden input that nobody said anything of is not known', () => {
  const colour = control(form(), 'page[colour]', '#fff', { type: 'hidden' })
  assert.equal(drawn(colour), undefined)
  colour.value = '#000'
  assert.equal(drawn(colour), undefined)
  agree(colour, '#000')
  colour.value = '#111'
  assert.equal(drawn(colour), undefined)
  assert.equal(drawn(control(form(), 'page[ids][]', '1', { type: 'hidden' })), undefined)
})

// The input of a new row with a `default:`, or a time the picker writes in its own way
test('what a widget shows is not what the server has when that is another', () => {
  const date = control(form(), 'page[date]', '2027-01-01', { type: 'hidden' })
  draw(date, date.value, '')
  assert.equal(drawn(date), '')
  write(date, '2027-02-02')
  assert.equal(drawn(date), '')
  const at = control(form(), 'page[at]', '2027-01-01T12:00:00Z', { type: 'hidden' })
  draw(at, '2027-01-01T12:00:00.000Z', '2027-01-01T12:00:00Z')
  write(at, '2027-01-02T12:00:00.000Z')
  assert.equal(drawn(at), '2027-01-01T12:00:00Z')
})

test('a library that writes the input itself is told of before and after', () => {
  const date = control(form(), 'page[date]', '2026-12-01', { type: 'hidden' })
  draw(date, date.value)
  date.value = '2026-12-02'
  write(date)
  assert.equal(drawn(date), '2026-12-01')
  date.value = '2026-12-03'
  write(date)
  assert.equal(drawn(date), '2026-12-01')
  const untold = control(form(), 'page[date]', '2026-12-02', { type: 'hidden' })
  write(untold)
  assert.equal(drawn(untold), undefined)
})
