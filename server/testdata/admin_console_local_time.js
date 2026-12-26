// Run the actual console script in JavaScriptCore with the rendered timestamp elements.
function run([activePage, offlinePage, timeZone, accountTime]) {
  const format = new Intl.DateTimeFormat("zh-CN", {
    timeZone, year: "numeric", month: "numeric", day: "numeric",
    hour: "2-digit", minute: "2-digit", second: "2-digit", hour12: false
  });
  const expected = at => format.format(new Date(at));
  const assert = (condition, message) => {
    if (!condition) throw new Error(message);
  };

  function runPage(page) {
    const times = Array.from(page.matchAll(/<time datetime="([^"]+)" data-at>([^<]+)<\/time>/g),
      ({1: dateTime, 2: textContent, index}) => ({dateTime, textContent, index}));
    const disconnects = Array.from(page.matchAll(/<td data-column="disconnect" title="([^"]+)" data-at="([^"]+)">([^<]+)<\/td>/g),
      ({1: title, 2: at, 3: textContent, index}) => ({title, dataset: {at}, textContent, index}));
    const selectors = {"time[data-at]": times, "td[data-at]": disconnects};
    const document = {querySelectorAll: selector => selectors[selector] || []};
    const EventSource = class {};
    const [, script] = page.match(/<script>([\s\S]*?)<\/script>/);
    Function("document", "EventSource", script)(document, EventSource);
    return {times, disconnects};
  }

  const active = runPage(activePage);
  const offline = runPage(offlinePage);
  const accountAt = "2026-11-29T00:00:00.000Z";
  const account = active.times.find(time => time.dateTime === accountAt);
  assert(account && account.textContent === accountTime, "account creation time does not use the browser zone");
  const session = active.times.find(time => time.dateTime !== accountAt);
  assert(session && session.textContent === expected(session.dateTime), "session time does not use the browser zone");
  const hostRow = /<tr>\s*<td>Mac mini<\/td>[\s\S]*?<\/tr>/.exec(offlinePage);
  assert(hostRow, "offline host row is missing");
  const inHostRow = element => element.index >= hostRow.index && element.index < hostRow.index + hostRow[0].length;
  const disconnect = offline.disconnects.find(inHostRow);
  assert(disconnect && disconnect.textContent === "网络中断" && disconnect.title === expected(disconnect.dataset.at),
    "disconnect reason or localized tooltip is missing");
  const lastSeen = offline.times.find(inHostRow);
  assert(lastSeen && lastSeen.textContent === expected(lastSeen.dateTime), "last seen does not use the browser zone");
}
