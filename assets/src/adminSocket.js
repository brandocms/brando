import { Socket } from 'phoenix'

// LiveView's EntryUploader reads 64,000 bytes at a time. With permessage-deflate
// a run of identical readings can expand well past Bandit's 200:1 limit. Keep
// these messages small even with context takeover (about 101:1 in Chromium).
const PART_SIZE = 2_000
const DEFLATE_WINDOW = 32_768 // RFC 1951, section 3.2.5
const PERMESSAGE_DEFLATE = /(?:^|,)\s*permessage-deflate\s*(?:;|,|$)/i
const timedOut = new WeakSet()
// How long a connection has to open, and the next after one that hung, as the line can be slow
const OPENING_MS = 15_000
const NEXT_OPENING_MS = 30_000

// Keep ordinary large binary chunks in a single push. Past DEFLATE's maximum
// lookback, a byte pair new to this chunk cannot lie inside a back-reference.
// Each such pair forces a separate code boundary, costing at least one bit.
// One per 16 bytes bounds expansion at 128:1, with room for Phoenix's header.
function fitsInOneMessage(chunk) {
  if (chunk.byteLength <= PART_SIZE) return true
  if (chunk.byteLength <= DEFLATE_WINDOW) return false

  const bytes = new Uint8Array(chunk)
  const seen = new Uint8Array(65_536)
  let needed = Math.ceil(bytes.length / 16)
  for (let i = 1; i < bytes.length; i++) {
    const pair = (bytes[i - 1] << 8) | bytes[i]
    if (seen[pair]) continue
    seen[pair] = 1
    if (i > DEFLATE_WINDOW && --needed === 0) return true
  }
  return false
}

// The ordered channel writes each part independently. Send them together so
// EntryUploader still waits one round trip per read and advances only once.
function pushParts(channel, send, chunk, timeout) {
  const connection = channel.socket.conn
  const callbacks = []
  let remaining = Math.ceil(chunk.byteLength / PART_SIZE)
  let result

  function settle(status, response) {
    // Phoenix push timers can outlive a cancelled channel or a disconnect.
    if (result || !channel.isJoined() || channel.socket.conn !== connection) return
    result = { status, response }
    for (const hook of callbacks) {
      if (hook.status === status) hook.callback(response)
    }
    callbacks.length = 0
  }

  for (let start = 0; start < chunk.byteLength && !result; start += PART_SIZE) {
    send(chunk.slice(start, start + PART_SIZE), timeout)
      .receive('ok', response => {
        if (--remaining === 0) settle('ok', response)
      })
      .receive('error', response => settle('error', response))
      .receive('timeout', response => settle('timeout', response))
  }

  return {
    receive(status, callback) {
      if (!result) callbacks.push({ status, callback })
      else if (result.status === status) callback(result.response)
      return this
    },
  }
}

function submittingInput(entryRef) {
  const inputs = document.querySelectorAll('form.phx-submit-loading input[data-phx-active-refs]')
  return Array.from(inputs).find(input => input.dataset.phxActiveRefs.split(',').includes(entryRef))
}

export default class AdminSocket extends Socket {
  channel(topic, params) {
    const channel = super.channel(topic, params)
    if (!topic.startsWith('lvu:')) return channel

    const push = channel.push.bind(channel)
    // Phoenix cancels the join timer on leave, but outstanding data pushes
    // can still time out and report an error for a file the editor cancelled.
    const pending = new Set()
    const connection = this.conn
    const entryRef = topic.slice(4)
    let acknowledged = 0
    // A locked submit cannot see the diff removing a timed-out upload.
    // Notify the uploader before Phoenix closes the channel. A local leave
    // is already in state leaving.
    channel.onMessage = (event, payload) => {
      if (event !== 'phx_close' || !channel.isJoined() ||
          !this.isConnected() || this.conn !== connection) return payload

      const input = submittingInput(entryRef)
      if (!input) return payload
      if (pending.size) {
        pending.values().next().value.trigger('timeout', {})
      } else {
        // Between FileReader calls there is no push to time out. Don't
        // fail the normal close after the last chunk was acknowledged.
        const file = input.phxPrivate?.files?.find(file => file._phxRef === entryRef)
        if (file && acknowledged < file.size) channel.trigger('phx_error', 'timeout')
      }
      return payload
    }
    channel.onClose(() => {
      for (const part of pending) part.cancelTimeout()
      pending.clear()
    })
    function send(payload, timeout) {
      const part = push('chunk', payload, timeout)
      pending.add(part)
      const done = () => pending.delete(part)
      return part.receive('ok', done).receive('error', done).receive('timeout', done)
    }

    channel.push = (event, payload, timeout) => {
      if (event !== 'chunk' || !(payload instanceof ArrayBuffer)) return push(event, payload, timeout)

      const compressed = this.isConnected() && PERMESSAGE_DEFLATE.test(this.conn.extensions)
      const request = compressed && !fitsInOneMessage(payload)
        ? pushParts(channel, send, payload, timeout)
        : send(payload, timeout)
      return request
        .receive('ok', () => { acknowledged += payload.byteLength })
        .receive('timeout', () => timedOut.add(channel))
    }
    return channel
  }

  push(message, channel) {
    // EntryUploader leaves on timeout. Phoenix closes that channel with
    // :left, which kills its owning LiveView. Let the queue cancel it with
    // :closed instead. Channel.leave() still closes the local subscription.
    if (message.event === 'phx_leave' && timedOut.delete(channel)) {
      if (globalThis.BrandoUploads?._hook?.timeoutEntry?.(message.topic.slice(4))) return
    }
    super.push(message, channel)
    if (this.isConnected()) this.onSent?.()
  }

  // One that is begun while the line is quiet can hang for minutes after that is back
  transportConnect() {
    super.transportConnect()
    const begun = this.connection
    clearTimeout(this.opening)
    this.opening = setTimeout(() => {
      this.hung = this.connection === begun && begun.isConnecting()
      if (this.hung) this.breakOff()
    }, this.hung ? NEXT_OPENING_MS : OPENING_MS)
  }

  // The browser has a network again: the line is another
  online() {
    this.hung = false
    this.handleVisibilityChange()
  }

  // Gives up a connection that has gone quiet and makes a new one, as Phoenix does when
  // a heartbeat has no answer.
  breakOff() {
    this.pendingHeartbeatRef ||= this.makeRef()
    this.heartbeatTimeout()
  }
}
