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
// resolves `sent(predicate)` with the next frame to the server it matches.
export const replies = async page => {
  const sockets = []
  const waiting = []
  let holding = false
  await page.routeWebSocket('**/live/websocket*', socket => {
    const entry = { socket, held: [] }
    sockets.push(entry)
    const server = socket.connectToServer()
    server.onMessage(message => (holding ? entry.held.push(message) : socket.send(message)))
    socket.onMessage(message => {
      server.send(message)
      for (const wait of waiting.splice(0)) wait.predicate(String(message)) ? wait.resolve() : waiting.push(wait)
    })
  })
  return {
    hold: () => { holding = true },
    release: () => {
      holding = false
      for (const entry of sockets) entry.held.splice(0).forEach(message => entry.socket.send(message))
    },
    sent: predicate => new Promise(resolve => waiting.push({ predicate, resolve })),
  }
}
