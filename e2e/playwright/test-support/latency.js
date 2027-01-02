// Holds back LiveView frames from the server, in order, so a test can see what
// the page shows before the server has answered. Locally every round trip is a
// few milliseconds, which hides whether an interaction waits for one.
//
//   const latency = await serverLatency(page) // before page.goto
//   latency.set(1500)
//
// Must be installed before the page opens its socket. Frames to the server are
// forwarded untouched, and so is the server closing the socket, which can
// therefore overtake frames still held.
export async function serverLatency(page) {
  let delay = 0

  await page.routeWebSocket('**/live/websocket*', (socket) => {
    const server = socket.connectToServer()
    // One queue, sent from its head: a frame never overtakes one held before
    // it, when the delay is lowered or when timers fall due together (a timer
    // per frame does not fire in the order the timers were set, and a reply
    // that overtakes its channel's close is dropped).
    const held = []
    const release = () => {
      // A closed page takes no frames: drop what is held and set no more timers
      if (page.isClosed()) {
        held.length = 0
        return
      }
      while (held.length && held[0].at <= performance.now()) socket.send(held.shift().message)
      if (held.length) setTimeout(release, held[0].at - performance.now())
    }

    server.onMessage((message) => {
      held.push({ message, at: performance.now() + delay })
      if (held.length === 1) setTimeout(release, delay)
    })
  })

  return {
    set(ms) {
      delay = ms
    },
  }
}

// Holds the server's frames from `hold()` until `release()`, in order, and
// resolves `sent(predicate)` / `received(predicate)` with the next matching
// frame going to / coming from the server, including a held reply.
// releaseThrough(predicate) delivers through the first matching held frame
// while leaving later replies on hold. replyTo(event) matches the server
// reply to the next push of that event, even if other replies interleave.
export const replies = async page => {
  const sockets = []
  const outgoing = [], incoming = []
  const notify = (waiting, message) => {
    for (const wait of waiting.splice(0)) wait.predicate(String(message)) ? wait.resolve() : waiting.push(wait)
  }
  let holding = false
  const sent = predicate => new Promise(resolve => outgoing.push({ predicate, resolve }))
  await page.routeWebSocket('**/live/websocket*', socket => {
    const entry = { socket, held: [] }
    sockets.push(entry)
    const server = socket.connectToServer()
    server.onMessage(message => {
      notify(incoming, message)
      if (holding) entry.held.push(message)
      else socket.send(message)
    })
    socket.onMessage(message => {
      server.send(message)
      notify(outgoing, message)
    })
  })
  return {
    hold: () => { holding = true },
    releaseThrough: predicate => {
      for (const entry of sockets) {
        const last = entry.held.findIndex(message => predicate(String(message)))
        if (last >= 0) entry.held.splice(0, last + 1).forEach(message => entry.socket.send(message))
      }
    },
    release: () => {
      holding = false
      for (const entry of sockets) entry.held.splice(0).forEach(message => entry.socket.send(message))
    },
    sent,
    received: predicate => new Promise(resolve => incoming.push({ predicate, resolve })),
    replyTo(event) {
      let ref
      sent(message => {
        const [, id, , type, frame] = JSON.parse(message)
        if (type !== 'event' || frame.event !== event) return false
        ref = id
        return true
      })
      return message => {
        const [, id, , type] = JSON.parse(message)
        return type === 'phx_reply' && id === ref
      }
    },
  }
}

// A line that hangs, as on a train: what either side sends waits until it is back, in
// order, a new connection doesn't open, and neither side is told. What waits on a
// connection that the page gives up is lost. Install before the page opens its socket.
export const hangingLine = async page => {
  let back = null
  let waiting = []
  await page.routeWebSocket('**/live/websocket*', async socket => {
    await back?.promise
    const server = socket.connectToServer()
    const pass = send => (back ? waiting.push({ socket, send }) : send())
    socket.onMessage(message => pass(() => server.send(message)))
    server.onMessage(message => pass(() => socket.send(message)))
    server.onClose((code, reason) => pass(() => socket.close({ code, reason })))
    socket.onClose((code, reason) => {
      waiting = waiting.filter(sent => sent.socket !== socket)
      pass(() => server.close({ code, reason }))
    })
  })
  return {
    hang() { back = Promise.withResolvers() },
    release() {
      const { resolve } = back
      back = null
      waiting.splice(0).forEach(({ send }) => send())
      resolve()
    },
  }
}
