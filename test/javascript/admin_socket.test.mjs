import assert from 'node:assert/strict'
import test from 'node:test'
import AdminSocket from '../../assets/src/adminSocket.js'

// Exercise the installed Phoenix channels, replies and push timeouts. Only
// the WebSocket is absent. Capture before serialization so we can check bytes.
function fixture(t) {
  t.mock.timers.enable({ apis: ['setTimeout'] })
  class Transport {
    readyState = 1
    extensions = 'permessage-deflate; client_max_window_bits=15'
  }
  const socket = new AdminSocket('ws://example.org/live', { transport: Transport, sessionStorage: {} })
  const sent = []
  socket.send = message => sent.push(message)
  socket.connect()

  function reply({ join_ref, ref, topic }, status = 'ok', response = {}) {
    socket.conn.onmessage({ data: JSON.stringify([join_ref, ref, topic, 'phx_reply', { status, response }]) })
  }

  function close({ join_ref, topic }) {
    socket.conn.onmessage({ data: JSON.stringify([join_ref, null, topic, 'phx_close', {}]) })
  }

  function join(topic) {
    const channel = socket.channel(topic, { token: 'upload-token' })
    channel.join()
    const message = sent.pop()
    assert.equal(message.event, 'phx_join')
    assert.deepEqual(message.payload, { token: 'upload-token' })
    reply(message)
    return channel
  }
  return { socket, sent, join, reply, close }
}

function observe(push) {
  const received = []
  const chained = push
    .receive('ok', data => received.push(['ok', data]))
    .receive('error', data => received.push(['error', data]))
    .receive('timeout', data => received.push(['timeout', data]))
  assert.equal(chained, push)
  return received
}

test('all parts of a LiveView chunk go out in order before any ack, then complete once', t => {
  const { join, sent, reply } = fixture(t)
  const channel = join('lvu:0')
  const bytes = Uint8Array.from({ length: 64_000 }, (_, i) => i % 251)
  const push = channel.push('chunk', bytes.buffer, 150)
  const received = observe(push)
  assert.equal(sent.length, 32)
  assert.ok(sent.every(m => m.topic === 'lvu:0' && m.event === 'chunk' && m.payload.byteLength === 2_000))
  assert.deepEqual(Buffer.concat(sent.map(m => Buffer.from(m.payload))), Buffer.from(bytes))
  const first = sent.shift()
  for (const part of sent.reverse()) reply(part)
  reply(sent[0]) // duplicate reply
  assert.deepEqual(received, [])
  reply(first, 'ok', { accepted: true })
  t.mock.timers.tick(200)
  assert.deepEqual(received, [['ok', { accepted: true }]])
  assert.deepEqual(observe(push), received)
})

test('an error settles only its own upload, even when other parts succeed or time out later', t => {
  const { join, sent, reply } = fixture(t)
  const one = join('lvu:1')
  const two = join('lvu:2')
  const failed = one.push('chunk', new ArrayBuffer(6_001), 100)
  const received = observe(failed)
  const success = observe(two.push('chunk', new ArrayBuffer(2_001), 100))
  assert.deepEqual(sent.map(m => m.payload.byteLength), [2_000, 2_000, 2_000, 1, 2_000, 1])
  reply(sent[0])
  reply(sent[4])
  reply(sent[1], 'error', { reason: 'writer_error' })
  reply(sent[2], 'error', { reason: 'closed' })
  reply(sent[5])
  t.mock.timers.tick(100)
  assert.deepEqual(received, [['error', { reason: 'writer_error' }]])
  assert.deepEqual(observe(failed), received)
  assert.deepEqual(success, [['ok', {}]])
})

test('one missing reply times out the whole chunk at the supplied timeout, even for late receivers', t => {
  const { join, sent, reply } = fixture(t)
  const push = join('lvu:1').push('chunk', new ArrayBuffer(4_000), 75)
  const received = observe(push)
  reply(sent[1])
  t.mock.timers.tick(74)
  assert.deepEqual(received, [])
  t.mock.timers.tick(1)
  reply(sent[0])
  assert.deepEqual(received, [['timeout', {}]])
  assert.deepEqual(observe(push), received)
})

test('a timed-out manager upload leaves locally and lets the queue close its channel', t => {
  const { join, sent, socket } = fixture(t)
  const previous = globalThis.BrandoUploads
  t.after(() => { globalThis.BrandoUploads = previous })
  const entries = []
  globalThis.BrandoUploads = { _hook: { timeoutEntry: ref => {
    entries.push(ref)
    return ref === '7'
  } } }

  for (const extensions of ['permessage-deflate', '']) {
    socket.conn.extensions = extensions
    for (const ref of ['7', '8']) {
      const channel = join('lvu:' + ref)
      channel.push('chunk', new ArrayBuffer(4_000), 55).receive('timeout', () => channel.leave())
      sent.length = 0
      t.mock.timers.tick(55)
      assert.ok(!socket.channels.includes(channel))
      assert.deepEqual(sent.map(m => m.event), ref === '7' ? [] : ['phx_leave'])
      sent.length = 0
    }
  }
  assert.deepEqual(entries, ['7', '8', '7', '8'])
})

test('a replacement connection cannot complete an earlier chunk', t => {
  const { join, socket, sent, reply } = fixture(t)
  const upload = join('lvu:1')
  const received = observe(upload.push('chunk', new ArrayBuffer(6_000), 20))
  reply(sent[0])
  socket.connection.transport = { ...socket.conn, extensions: '' }
  reply(sent[1])
  t.mock.timers.tick(20)
  assert.deepEqual(received, [])
})

test('leaving cancels outstanding progress, including late responses and timeouts', t => {
  const { join, socket, sent, reply } = fixture(t)
  for (const extensions of ['permessage-deflate', '']) {
    socket.conn.extensions = extensions
    const channel = join('lvu:1')
    const received = observe(channel.push('chunk', new ArrayBuffer(4_000), 10))
    const last = sent.pop()
    if (sent.length) reply(sent.pop())
    channel.leave()
    sent.length = 0
    reply(last)
    t.mock.timers.tick(100)
    assert.deepEqual(received, [])
  }
})

test('a remote close fails only a pending submit on this connection, once', t => {
  const { join, socket, sent, reply, close } = fixture(t)
  const previous = globalThis.document
  t.after(() => { globalThis.document = previous })
  const input = { dataset: { phxActiveRefs: '1,2' } }
  let locked
  globalThis.document = { querySelectorAll: () => locked }

  for (const extensions of ['permessage-deflate', '']) {
    for (const state of ['pending', 'cancelled', 'unmounted', 'unrelated', 'disconnected', 'replaced']) {
      locked = [input]
      socket.conn.extensions = extensions
      socket.conn.readyState = 1
      const channel = join(state === 'unrelated' ? 'lvu:12' : 'lvu:2')
      const request = channel.push('chunk', new ArrayBuffer(6_000), 50)
      const received = observe(request)
      const last = sent.pop()
      if (sent.length) reply(sent.pop())
      if (state === 'cancelled') channel.leave()
      if (state === 'unmounted') locked = []
      if (state === 'disconnected') socket.conn.readyState = 3
      if (state === 'replaced') socket.connection.transport = { ...socket.conn }
      close(last)
      reply(last)
      t.mock.timers.tick(100)
      assert.deepEqual(received, state === 'pending' ? [['timeout', {}]] : [], state)
      assert.deepEqual(observe(request), received)
      sent.length = 0
    }
  }
})

test('a close between reads fails the submitted file only while bytes remain', t => {
  const { join, socket, sent, reply, close } = fixture(t)
  const previous = globalThis.document
  t.after(() => { globalThis.document = previous })
  const files = [{ _phxRef: '1', size: 8_000 }, { _phxRef: '2', size: 4_000 }]
  const input = { dataset: { phxActiveRefs: '1,2' }, phxPrivate: { files } }
  globalThis.document = { querySelectorAll: () => [input] }

  for (const extensions of ['permessage-deflate', '']) {
    socket.conn.extensions = extensions
    for (const file of files) {
      const channel = join('lvu:' + file._phxRef)
      const errors = []
      channel.onError(reason => errors.push(reason))
      channel.push('chunk', new ArrayBuffer(4_000))
      const messages = sent.splice(0)
      for (const part of messages) reply(part)
      close(messages[0])
      assert.deepEqual(errors, file.size > 4_000 ? ['timeout'] : [])
    }
  }
})

test('ordinary pushes retain the native API and compression is checked on each connection', t => {
  const { join, socket, sent, reply } = fixture(t)
  const upload = join('lvu:0')
  const view = join('lv:main')
  const bytes = new ArrayBuffer(64_000)
  function unchanged(channel, event, payload) {
    const push = channel.push(event, payload, 55)
    assert.equal(push.channel, channel)
    assert.equal(push.timeout, 55)
    assert.equal(sent.length, 1)
    const message = sent.pop()
    assert.equal(message.payload, payload)
    reply(message)
  }
  unchanged(view, 'chunk', bytes)
  unchanged(view, 'event', { value: 'x'.repeat(64_000) })
  unchanged(upload, 'event', bytes)
  unchanged(upload, 'chunk', { value: bytes })
  unchanged(upload, 'chunk', new ArrayBuffer(2_000))
  for (const extensions of ['', undefined, 'x-permessage-deflate', 'permessage-deflate-other']) {
    socket.connection.transport = { ...socket.conn, extensions }
    unchanged(upload, 'chunk', bytes)
  }
  socket.connection.transport = { ...socket.conn, extensions: 'other, permessage-deflate; client_max_window_bits=15' }
  upload.push('chunk', bytes)
  assert.equal(sent.length, 32)
})

test('binary data with many new byte pairs stays whole, a repeated window still splits', t => {
  const { join, sent, reply } = fixture(t)
  const channel = join('lvu:1')
  const bytes = Uint16Array.from({ length: 32_000 }, (_, i) => i)
  channel.push('chunk', bytes.buffer)
  assert.equal(sent.length, 1)
  assert.equal(sent[0].payload, bytes.buffer)
  reply(sent.pop())

  // Entropy in the first half cannot prove anything if the socket retained
  // those bytes from an earlier message. The second half is all copies.
  bytes.copyWithin(16_000, 0, 16_000)
  channel.push('chunk', bytes.buffer)
  assert.equal(sent.length, 32)
})

test('a connection that has gone quiet is given up, and its channels join over a new one', t => {
  const { socket, sent, join, reply } = fixture(t)
  t.mock.method(socket, 'waitForBufferDone', (_transport, done) => done())
  t.mock.method(socket, 'waitForSocketClosed', (_transport, done) => done())
  const channel = join('lv:page')
  const [quiet, errors] = [socket.conn, []]
  let closed = 0
  quiet.close = () => closed++
  channel.onError(reason => errors.push(reason.reason ?? reason))
  socket.breakOff()
  assert.deepEqual([closed, errors.length, socket.isConnected()], [1, 1, false])

  t.mock.timers.tick(50)
  assert.notEqual(socket.conn, quiet)
  socket.conn.onopen()
  const message = sent.findLast(({ event }) => event === 'phx_join')
  reply(message)
  assert.equal(channel.isJoined(), true)
})

test('the page is told of what goes out, and not of what waits for a connection', t => {
  const { socket } = fixture(t)
  let out = 0
  socket.onSent = () => out++
  socket.push({ topic: 'lv:page', event: 'event', payload: {} })
  assert.equal(out, 1)
  socket.conn.readyState = 3
  socket.push({ topic: 'lv:page', event: 'event', payload: {} })
  assert.equal(out, 1)
})

test('a connection that does not open in time is given up for a new one', t => {
  const { socket } = fixture(t)
  // The next attempt, after the connection that there is has gone
  const begin = () => {
    t.mock.timers.tick(3000)
    Object.assign(socket.conn, { readyState: 3, close() {} })
    socket.breakOff()
    t.mock.timers.tick(3000)
    const attempt = socket.conn
    attempt.readyState = 0
    let closed = 0
    attempt.close = () => { closed++; attempt.readyState = 3 }
    return { attempt, closed: () => closed }
  }
  const hangs = begin()
  t.mock.timers.tick(10000)
  assert.deepEqual([hangs.closed(), socket.conn === hangs.attempt], [0, true])
  t.mock.timers.tick(10000)
  assert.equal(hangs.closed(), 1)
  assert.notEqual(socket.conn, hangs.attempt)

  // The next have longer
  for (const slow of [begin, begin]) {
    const { closed } = slow()
    t.mock.timers.tick(25000)
    assert.equal(closed(), 0)
    t.mock.timers.tick(5000)
    assert.equal(closed(), 1)
  }

  // The line is another when the browser says that there is one
  const gone = begin()
  socket.online()
  t.mock.timers.tick(3000)
  const again = socket.conn
  assert.notEqual(again, gone.attempt)
  again.readyState = 0
  again.close = () => { again.readyState = 3 }
  t.mock.timers.tick(15000)
  assert.equal(again.readyState, 3)

  const opens = begin()
  opens.attempt.readyState = 1
  opens.attempt.onopen()
  t.mock.timers.tick(70000)
  assert.equal(socket.conn, opens.attempt)
})
