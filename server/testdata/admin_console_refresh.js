const page = readFile(arguments[0]);
const scenario = arguments[1];
const revision = page.match(/data-revision="([^"]+)"/)[1];
let now = 0;
let reloads = 0;
let stream;
const timers = [];
const documentListeners = new Map();
const submitButton = { tagName: "BUTTON", closest: () => null };
const eventLink = { tagName: "A", closest: selector => selector === "a[href]" ? eventLink : null };
let pressedControl;

class EventSource {
  constructor(url) {
    if (url !== "/events") throw new Error("Unexpected stream: " + url);
    stream = this;
  }
  close() {
    this.readyState = EventSource.CLOSED;
  }
}
EventSource.CLOSED = 2;

const document = {
  body: { dataset: { revision } },
  querySelectorAll: () => [],
  querySelector: selector => {
    if (selector === "button:active, a[href]:active") return pressedControl || null;
    return page.includes('class="' + selector.slice(1) + '"') ? {} : null;
  },
  addEventListener: (type, listener) => documentListeners.set(type, listener),
};
const location = { reload: () => { reloads++; } };
const performance = { now: () => now };
const setTimeout = (callback, delay) => {
  const timer = { callback, at: now + delay };
  timers.push(timer);
  return timer;
};

function advance(to) {
  timers.sort((a, b) => a.at - b.at);
  while (timers.length && timers[0].at <= to) {
    const timer = timers.shift();
    now = timer.at;
    timer.callback();
  }
  now = to;
}

function expectReloads(expected) {
  if (reloads !== expected) throw new Error(`${scenario} at ${now} ms: expected ${expected} reloads, got ${reloads}`);
}

for (const [, script] of page.matchAll(/<script>([\s\S]*?)<\/script>/g)) eval(script);

switch (scenario) {
  case "notice":
    advance(10000);
    stream.onmessage({ data: revision + "-new" });
    expectReloads(0);
    advance(20000);
    stream.onmessage({ data: revision + "-newer" });
    advance(29999);
    expectReloads(0);
    advance(30000);
    expectReloads(1);
    advance(60000);
    expectReloads(1);
    break;
  case "no pending update":
    stream.onmessage({ data: revision });
    advance(30000);
    expectReloads(0);
    stream.onmessage({ data: revision + "-new" });
    expectReloads(1);
    break;
  case "stream closes":
    advance(10000);
    stream.onerror();
    expectReloads(0);
    advance(20000);
    stream.close();
    stream.onerror();
    advance(29999);
    expectReloads(0);
    advance(30000);
    expectReloads(1);
    break;
  case "no notice":
    document.activeElement = { tagName: "INPUT" };
    stream.onmessage({ data: revision + "-new" });
    expectReloads(0);
    document.activeElement = null;
    stream.onmessage({ data: revision + "-newer" });
    expectReloads(1);
    break;
  case "no notice stream closes":
    stream.onerror();
    expectReloads(0);
    stream.close();
    stream.onerror();
    expectReloads(1);
    break;
  case "typing at deadline":
    advance(10000);
    stream.onmessage({ data: revision + "-new" });
    document.activeElement = { tagName: "INPUT" };
    advance(30000);
    expectReloads(0);
    documentListeners.get("focusout")?.();
    document.activeElement = { tagName: "INPUT" };
    advance(31000);
    expectReloads(0);
    documentListeners.get("focusout")?.();
    document.activeElement = document.body;
    advance(32000);
    expectReloads(1);
    break;
  case "submit canceled":
  case "submit accepted":
  case "open events": {
    const control = scenario === "open events" ? eventLink : submitButton;
    advance(10000);
    stream.onmessage({ data: revision + "-new" });
    document.activeElement = { tagName: "INPUT" };
    advance(30000);
    expectReloads(0);
    pressedControl = control;
    documentListeners.get("focusout")?.();
    document.activeElement = control;
    advance(31000);
    expectReloads(0);
    pressedControl = null;
    documentListeners.get("click")?.({ target: control, button: 0 });
    const canceled = scenario === "submit canceled";
    if (control === submitButton) documentListeners.get("submit")?.({ defaultPrevented: canceled });
    advance(32000);
    expectReloads(canceled ? 1 : 0);
    break;
  }
  default:
    throw new Error("Unexpected scenario: " + scenario);
}
