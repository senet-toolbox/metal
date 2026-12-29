// Runs in every page `metal vapor run` serves: shows what metal is doing, and
// reloads the page when there is a newer build than the one it `loaded`.
(function (loaded) {
  // Asks metal, and tells the page. In a worker, as a browser all but stops
  // the timers of a tab that is not seen. The server closes a connection that
  // is quiet for a minute, so asking also keeps it open.
  function askMetal(address) {
    let socket = null;
    let unanswered = 0;
    let ticks = 0;

    function connect() {
      const made = new WebSocket(address);
      socket = made;
      unanswered = 0;
      made.onopen = () => made.send("?");
      made.onmessage = (event) => {
        unanswered = 0;
        postMessage(event.data);
      };
      // Also when it could not connect.
      made.onclose = () => {
        if (made !== socket) return;
        socket = null;
        postMessage("");
      };
    }

    setInterval(() => {
      ticks += 1;
      if (!socket) {
        // The browser reports every failed attempt in the console, so fewer.
        if (ticks % 4 === 0) connect();
      } else if (unanswered > 6) {
        // The computer slept, or metal hangs.
        const old = socket;
        socket = null;
        old.close();
      } else if (socket.readyState === WebSocket.OPEN) {
        unanswered += 1;
        socket.send("?");
      }
    }, 500);
    connect();
  }

  let since = 0;
  let note = null;

  function show(text) {
    if (!note) {
      note = document.createElement("div");
      note.id = "metal-status";
      note.setAttribute("role", "status");
      note.style.cssText =
        "position:fixed;top:16px;right:16px;z-index:2147483647;padding:8px 12px;" +
        "background:#111;color:#fff;font:13px/1.4 ui-monospace,Menlo,monospace;pointer-events:none";
    }
    if (note.textContent !== text) note.textContent = text;
    // The app may have replaced everything in the body.
    if (!note.isConnected) document.body.append(note);
  }

  const address = (location.protocol === "https:" ? "wss://" : "ws://") + location.host;
  const source = "(" + askMetal + ")(" + JSON.stringify(address) + ")";
  const worker = new Worker(URL.createObjectURL(new Blob([source], { type: "text/javascript" })));

  // "<this run of metal>.<how many builds it made> <state>", or nothing when
  // there is no metal.
  worker.onmessage = (event) => {
    const [build, state] = event.data.split(" ");
    if (state === "building") {
      since = since || performance.now();
      return show("Building… " + ((performance.now() - since) / 1000).toFixed(1) + "s");
    }
    since = 0;
    if (!state) {
      show("metal is not running. This page reloads when it is back.");
    } else if (build !== loaded) {
      worker.terminate();
      show("Reloading…");
      window.location.reload();
    } else if (state === "failed") {
      show("Build failed, see the terminal. This is the last build that worked.");
    } else if (note) {
      note.remove();
    }
  };
})
