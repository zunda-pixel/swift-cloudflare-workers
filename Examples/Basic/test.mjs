import assert from "node:assert/strict";
import { createServer, get } from "node:http";
import { createServer as createTCPServer } from "node:net";
import { crc32, deflateSync } from "node:zlib";
import { unstable_dev } from "wrangler";

let openGate;
const gate = new Promise((resolve) => { openGate = resolve; });
const upstream = createServer((request, response) => {
  if (request.url === "/page") {
    const page = '<title>A &amp; 健康</title><!--c--><h1>Hi</h1><script>x</script><b>bold</b><i>i</i><a id="x" href="/y&amp;z">link</a>';
    return response.writeHead(200, { "Content-Type": "text/html", "Content-Length": Buffer.byteLength(page) }).end(page);
  }
  if (request.url === "/never") return;
  if (request.url === "/half") return response.writeHead(200, { "Content-Length": 10 }).write("half");
  if (request.url === "/gate") return gate.then(() => response.end(" second"));
  if (request.url === "/redirect") return response.writeHead(302, { Location: "/" }).end();
  setTimeout(() => {
    response.writeHead(200, [["Set-Cookie", "a=1"], ["Set-Cookie", "b=2"]].flat());
    response.end(`upstream ${request.url}`);
  }, 50);
});
await new Promise((resolve) => upstream.listen(0, "127.0.0.1", resolve));
const tcp = createTCPServer({ allowHalfOpen: true }, (socket) => {
  socket.on("data", (data) => socket.write(data.map((byte) => byte ^ 1))).on("end", () => socket.end("bye")).on("error", () => {});
});
await new Promise((resolve) => tcp.listen(0, "127.0.0.1", resolve));
const origin = `http://127.0.0.1:${upstream.address().port}`;
const worker = await unstable_dev("worker/index.js", { config: "wrangler.jsonc", persist: false, experimental: { disableExperimentalWarning: true } });
const proxy = (path) => worker.fetch(`/proxy?url=${encodeURIComponent(origin + path)}`, { redirect: "manual" });

try {
  assert.equal(await (await worker.fetch("/?name=%E5%81%A5%E5%BA%B7")).text(), "Hello, 健康");
  assert.equal(await (await worker.fetch("/?name=a%00b")).text(), "Hello, a\0b");

  assert.equal(await (await worker.fetch("/variables")).text(), "GREETING");

  assert.equal((await worker.fetch("/kv?key=a")).status, 404);
  assert.equal((await worker.fetch("/kv?key=a", { method: "PUT", body: "値" })).status, 204);
  assert.equal(await (await worker.fetch("/kv?key=a")).text(), "値");

  const bytes = Uint8Array.from({ length: 100_000 }, (_, i) => i % 256);
  const echoed = await worker.fetch("/echo", { method: "POST", body: bytes, headers: { "X-Test": "yes" } });
  assert.equal(echoed.headers.get("x-test"), "yes");
  assert.deepEqual(new Uint8Array(await echoed.arrayBuffer()), bytes);

  for (const path of ["/form", "/stream/form"]) {
    const form = new FormData();
    for (const [name, value] of [["tag", "一"], ["note", "a\r\nb&\0"], ["tag", "二"]]) form.append(name, value);
    form.append("photo", new File([bytes.subarray(0, 50_000)], '../"猫".png', { type: "image/png" }));
    form.append("photo", new File([], "", { type: "application/octet-stream" }));
    const read = async (body, headers) => {
      const response = await worker.fetch(path, { method: "POST", body, headers });
      return [response.status, await response.text()];
    };
    // `FormData` here and that of `worker.fetch` differ, so send the bytes.
    const encoded = new Response(form);
    const type = encoded.headers.get("content-type"), body = new Uint8Array(await encoded.arrayBuffer());
    assert.deepEqual(await read(body, { "Content-Type": type }), [
      200, ["tag text 一", "note text a\r\nb&\0", "tag text 二", "photo file ../%22猫%22.png image/png 50000 79", "photo text "].join("\n"),
    ]);
    const urlencoded = { "Content-Type": "application/x-www-form-urlencoded" };
    assert.deepEqual(await read("a=1&b=%E5%80%A4+%2B&a=2&c", urlencoded), [200, "a text 1\nb text 値 +\na text 2\nc text "]);
    assert.deepEqual(await read("", urlencoded), [200, ""]);
    // Unlike Node, the runtime drops the "%".
    assert.deepEqual(await read("a=100%", urlencoded), [200, "a text 100"]);
    assert.equal((await read("a&".repeat(1_001), urlencoded))[0], 413);
    assert.equal((await read("a=1", { "Content-Type": "text/plain" }))[0], 400);
    assert.equal((await read(body.subarray(0, 40_000), { "Content-Type": type }))[0], 400);
    assert.equal((await read(body, { "Content-Type": "multipart/form-data" }))[0], 400);
    assert.equal((await read("a=" + "b".repeat(100_000), urlencoded))[0], 413);
  }

  const large = Uint8Array.from({ length: 5_000_000 }, (_, i) => i % 251);
  const inverted = await worker.fetch("/stream/invert", { method: "POST", body: large });
  assert.deepEqual(Buffer.from(await inverted.arrayBuffer()), Buffer.from(large.map((byte) => ~byte)));
  const later = (await worker.fetch(`/stream/later?url=${encodeURIComponent(origin + "/gate")}`)).body.getReader();
  assert.equal(new TextDecoder().decode((await later.read()).value), "first");
  openGate();
  assert.equal(new TextDecoder().decode((await later.read()).value), " second");
  assert.equal((await later.read()).done, true);
  await assert.rejects(async () => (await worker.fetch("/stream/broken")).text());
  assert.equal(await (await worker.fetch("/stream/endless")).text(), "5000");
  assert.equal(await (await worker.fetch("/stream/file?size=5000000", { method: "PUT", body: large })).text(), "5000000 9");
  assert.equal(await (await worker.fetch("/stream/count", { method: "POST", body: large })).text(), "5000000");
  assert.equal(await (await worker.fetch("/stream/short")).text(), "failed");
  const left = (await worker.fetch("/stream/left")).body.getReader();
  await left.read();
  await left.cancel();
  const streamed = await worker.fetch("/stream/file?key=stream");
  assert.deepEqual(Buffer.from(await streamed.arrayBuffer()), Buffer.from(large));
  assert.equal(await (await worker.fetch("/stream/file?key=sized")).text(), "値値値");
  // `worker.fetch` hides this header.
  const sized = { host: worker.address, port: worker.port, path: "/stream/file?key=sized", headers: { "Accept-Encoding": "identity" } };
  const head = await new Promise((resolve, reject) => get(sized, (response) => resolve(response.resume().headers)).on("error", reject));
  assert.equal(head["content-length"], "9");

  const page = await worker.fetch(`/page?name=%3Cx%3E&url=${encodeURIComponent(origin + "/page")}`);
  assert.equal(page.headers.get("content-type"), "text/html");
  assert.equal(
    await page.text(),
    '<title>A &amp; 健康 &amp; more</title><!--c?--><h2>Hi &lt;&lt;x&gt;&gt;</h2>h2<p>from KV</p>bold<i>refused</i>' +
      '<a href="/y&amp;z?a=&quot;1&quot;" title="id=x href=/y&amp;amp;z" data-name="<x>&amp;#58;">link</a><!--end-->',
  );
  // The connection can end before or after the first byte.
  const brokenPage = await worker.fetch("/page/broken").then((response) => response.text()).catch(() => "");
  assert.ok(!brokenPage.includes("after"), brokenPage);
  assert.equal(await (await worker.fetch("/page/invalid")).text(), "refused");
  assert.equal(await (await worker.fetch("/page/empty")).text(), "end");

  assert.equal(
    await (await worker.fetch("/rpc")).text(),
    ["echo true true", "error NotFound no such thing", "unknown", "hidden", "count 7 rpc 7", "refused TypeError not a number"].join("\n"),
  );

  const chunk = (type, data) => {
    const body = Buffer.concat([Buffer.from(type), data]), ends = Buffer.alloc(8);
    ends.writeUInt32BE(data.length, 0), ends.writeUInt32BE(crc32(body), 4);
    return Buffer.concat([ends.subarray(0, 4), body, ends.subarray(4)]);
  };
  const png = Buffer.concat([
    Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]),
    chunk("IHDR", Buffer.from([0, 0, 0, 8, 0, 0, 0, 4, 8, 0, 0, 0, 0])),
    chunk("IDAT", deflateSync(Buffer.alloc(9 * 4))),
    chunk("IEND", Buffer.alloc(0)),
  ]);
  const image = await worker.fetch("/stream/image", { method: "POST", body: png });
  assert.deepEqual([image.status, image.headers.get("content-type"), image.headers.get("etag")], [200, "image/webp", '"image/png 8x4"']);
  assert.equal(Buffer.from(await image.arrayBuffer()).toString("latin1", 8, 12), "WEBP");
  assert.equal((await worker.fetch("/stream/image", { method: "POST", body: "no image" })).status, 500);

  assert.match((await (await worker.fetch("/browser")).text()).toLowerCase(), /kitesurf/);

  const { port } = tcp.address();
  const mask = (text) => Buffer.from(text).map((byte) => byte ^ 1).toString("latin1");
  const viaTCP = (path, body) => worker.fetch(`${path}?port=${port}`, { method: "POST", body });
  assert.equal(await (await viaTCP("/tcp", "hello")).text(), `${mask("hello")}${mask("end")}bye`);
  assert.equal(await (await viaTCP("/tcp/stream", "hello")).text(), `${mask("hello")}bye`);
  assert.equal(await (await worker.fetch("/tcp/refused")).text(), "read read failed");
  assert.equal((await worker.fetch("/tcp?port=1", { method: "POST", body: "a" })).status, 500);

  const connect = async (path) => {
    const socket = new WebSocket(`ws://${worker.address}:${worker.port}${path}`);
    socket.binaryType = "arraybuffer";
    const received = [], waiting = [];
    const push = (item) => (waiting.shift() ?? ((item) => received.push(item)))(item);
    socket.addEventListener("message", ({ data }) => push(typeof data === "string" ? data : [...new Uint8Array(data)]));
    socket.addEventListener("close", ({ code, reason }) => push({ code, reason }));
    await new Promise((resolve, reject) => { socket.addEventListener("open", resolve); socket.addEventListener("error", reject); });
    return { socket, next: async () => received.shift() ?? new Promise((resolve) => waiting.push(resolve)) };
  };
  const echo = await connect("/socket");
  for (const message of ["値", "", new Uint8Array([0, 255])]) echo.socket.send(message);
  assert.deepEqual([await echo.next(), await echo.next(), await echo.next()], ["値", "", [0, 255]]);
  echo.socket.close(4001, "終わり");
  assert.deepEqual(await echo.next(), { code: 4001, reason: "終わり" });
  for (const [message, code] of [["stop", 1000], ["fail", 1011]]) {
    const { socket, next } = await connect("/socket");
    socket.send(message);
    assert.equal((await next()).code, code);
  }
  assert.equal((await worker.fetch("/socket")).status, 426);
  assert.equal((await worker.fetch("/count/socket?name=room&user=%22")).status, 400);
  const self = encodeURIComponent(`http://${worker.address}:${worker.port}/socket`);
  assert.equal(await (await worker.fetch(`/socket/client?url=${self}`)).text(), "true 1000");
  assert.equal((await worker.fetch(`/socket/client?url=${encodeURIComponent(origin + "/")}`)).status, 500);

  const a = await connect("/count/socket?name=room&user=a");
  const b = await connect("/count/socket?name=room&user=b");
  a.socket.send("ping");
  assert.equal(await a.next(), "pong");
  a.socket.send("hi");
  assert.deepEqual([await a.next(), await b.next()], Array(2).fill('{"user":"a"} a hi 1'));
  a.socket.send("@b");
  assert.equal(await b.next(), "hello");
  a.socket.send(new Uint8Array([7]));
  assert.deepEqual(await a.next(), [7]);
  a.socket.close(4002, "bye");
  assert.deepEqual(await a.next(), { code: 4002, reason: "bye" });
  b.socket.send("close b");
  assert.equal((await b.next()).code, 4003);

  const cookies = await proxy("/cookies");
  assert.deepEqual(cookies.headers.getSetCookie(), ["a=1", "b=2"]);
  assert.equal((await proxy("/redirect")).status, 302);
  const followed = await worker.fetch(`/follow?url=${encodeURIComponent(origin + "/redirect")}`);
  assert.deepEqual([followed.status, await followed.text()], [200, "upstream /"]);
  assert.equal(await (await worker.fetch("/cache?key=a")).text(), "new true 206 2");
  assert.equal(await (await worker.fetch("/cache?key=a")).text(), "stored 値");
  assert.equal(await (await worker.fetch("/client")).text(), "true false");

  assert.equal((await worker.fetch("/fail")).status, 500);
  assert.equal((await worker.fetch("/missing")).status, 404);

  const ids = Array.from({ length: 40 }, (_, i) => i);
  const together = await Promise.all(
    ids.map(async (i) => {
      if (i % 2) return (await proxy(`/${i}`)).text();
      return (await worker.fetch(`/later?id=${i}`)).text();
    }),
  );
  assert.deepEqual(together, ids.map((i) => (i % 2 ? `upstream /${i}` : `accepted ${i}`)));
  for (const i of ids.filter((i) => i % 2 === 0)) {
    assert.equal(await (await worker.fetch(`/kv?key=later-${i}`)).text(), `done ${i}`);
  }

  const eventually = async (key) => {
    for (let i = 0; i < 40; i++) {
      const response = await worker.fetch(`/kv?key=${key}`);
      if (response.ok) return response.text();
      await response.text();
      await new Promise((resolve) => setTimeout(resolve, 250));
    }
    assert.fail(`${key} was never written`);
  };
  assert.equal(await eventually("stream-left"), "yes");
  assert.equal(
    await (await worker.fetch(`/abort?url=${encodeURIComponent(origin + "/")}&silent=${encodeURIComponent(origin + "/never")}&open=${encodeURIComponent(origin + "/half")}`)).text(),
    ["finished 200", "late TimeoutError", "aborted AbortError true 1", "already AbortError", "body AbortError"].join("\n"),
  );
  // Locally, the runtime notices only while the response is being sent.
  const watched = (await worker.fetch(`/watched?url=${encodeURIComponent(origin + "/never")}`)).body.getReader();
  await watched.read();
  await watched.cancel();
  assert.equal(await eventually("client-left"), "yes");
  assert.equal(await eventually("client-left-fetch"), "AbortError");
  assert.equal(await eventually("socket"), "4001 終わり");
  for (const job of ["steady", "flaky"]) {
    assert.equal((await worker.fetch("/jobs", { method: "POST", body: job })).status, 202);
  }
  assert.equal(await eventually("job-steady"), "attempt 1");
  assert.equal(await eventually("job-flaky"), "attempt 2");
  assert.equal((await worker.fetch("/jobs/batch", { method: "POST", body: "one,two" })).status, 202);
  assert.deepEqual([await eventually("job-one"), await eventually("job-two")], ["attempt 1", "attempt 1"]);
  assert.equal(
    await (await worker.fetch("/kv/metadata")).text(),
    [
      'text 値 {"owner":"健康"}',
      "bytes true true",
      "missing true",
      "many 3 値 true true",
      'many with metadata {"owner":"健康"}',
      'key meta/a 2000000000000 {"owner":"健康"}',
      "key meta/b 0 none",
      "key meta/c 0 none",
    ].join("\n"),
  );

  const count = async (path, method = "POST") => worker.fetch(path, { method });
  const counts = await Promise.all(ids.map(async () => Number(await (await count("/count?name=a")).text())));
  assert.deepEqual(counts.sort((a, b) => a - b), ids.map((i) => i + 1));
  assert.equal(await (await count("/count?name=b")).text(), "1");
  assert.equal((await count("/count/fail?name=b")).status, 500);
  assert.equal(await (await count("/count?name=b", "GET")).text(), "1");
  assert.equal((await count("/count/later?name=b")).status, 202);
  let total;
  for (let i = 0; i < 40 && total !== "1001"; i++) {
    total = await (await count("/count?name=b", "GET")).text();
    if (total !== "1001") await new Promise((resolve) => setTimeout(resolve, 100));
  }
  assert.equal(total, "1001");

  assert.equal(await (await worker.fetch("/count/ids")).text(), "true 64 true 0 true");
  assert.equal((await worker.fetch("/count/storage")).status, 200);
  assert.equal(
    await (await worker.fetch("/count/storage")).text(),
    [
      "id storage 64",
      "inserted 0 2",
      "row x' OR '1'='1 7 true integer",
      "join name,name true",
      "undone 2",
      'list 2 {"key":"list/a"} 1 list/c list/c',
      "deleted true false",
      "blocked before during after",
      "empty true 0 0 true",
    ].join("\n"),
  );

  assert.equal(
    await (await worker.fetch("/bindings")).text(),
    '{"size":3,"names":["一"]} true user app true 200 hello from an asset 404',
  );

  const signup = async (id, end) => {
    let status;
    for (let i = 0; i < 60 && !status?.startsWith(end); i++) {
      status = await (await worker.fetch(`/signup?id=${id}`)).text();
      await new Promise((resolve) => setTimeout(resolve, 100));
    }
    return status;
  };
  assert.equal(await (await worker.fetch("/signup?id=one", { method: "POST", body: "a" })).text(), "one");
  assert.equal((await worker.fetch("/signup/pause?id=one", { method: "POST" })).status, 200);
  assert.equal(await signup("one", "paused"), "paused - -");
  assert.equal((await worker.fetch("/signup/resume?id=one", { method: "POST" })).status, 200);
  assert.equal((await worker.fetch("/signup/confirm?id=one", { method: "POST" })).status, 200);
  assert.equal(await signup("one", "complete"), 'complete ["hello a",{"ok":true}] -');
  assert.equal((await worker.fetch("/signup?id=two", { method: "POST", body: "refuse" })).status, 202);
  assert.match(await signup("two", "errored"), /^errored - .*refused/);

  const statuses = [];
  for (let i = 0; i < 5; i++) statuses.push((await worker.fetch("/limited?key=x")).status);
  assert.ok(statuses.includes(200) && statuses.includes(429), String(statuses));
  assert.equal((await worker.fetch("/slow?url=" + encodeURIComponent(origin + "/slow"))).status, 500);
  assert.equal((await worker.fetch("/echo", { method: "POST", body: new Uint8Array(200_001) })).status, 413);

  assert.equal(
    await (await worker.fetch("/d1")).text(),
    [
      "inserted 1 true",
      "read 9007199254740991 true true true",
      "type integer",
      "empty 0",
      "batch 1,1,1 1",
      "batch 1,0,0 0",
      "refused true",
      "rolled back true",
      "bound 1 '); DROP TABLE accounts; --",
      "raw 1",
      "rows 1 2 true",
      "metadata true true true",
      "session true 5",
    ].join("\n"),
  );

  assert.equal(
    await (await worker.fetch("/r2")).text(),
    [
      "stored 健康/a 5 true true",
      "head true true 1798000000000 値",
      "missing true true",
      "body 0,255,7,8,9",
      "range 1..<3 255,7",
      "range 3..<5 8,9",
      "range 3..<5 8,9",
      "range 3..<5 8,9",
      "range 0..<2 0,255",
      "range 0..<5 0,255,7,8,9",
      "outside true",
      "limit bodyTooLarge(limit: 4) 4",
      "get if yes no no no yes no yes",
      "get if missing",
      "put if true true 一",
      "empty true",
      "list list/a,list/b,list/c/1 list/c/2 true true",
      "folders list/a,list/b list/c/ list/a",
      "parts true aend",
      "dropped true",
      "deleted list/c/2",
    ].join("\n"),
  );
  const file = (headers) => worker.fetch("/file", { headers });
  const whole = await file({});
  assert.deepEqual([whole.status, whole.headers.get("content-type"), await whole.text()], [200, "text/plain", "0123456789"]);
  assert.equal(whole.headers.get("x-content-type-options"), "nosniff");
  const part = await file({ Range: "bytes=2-4" });
  assert.deepEqual([part.status, part.headers.get("content-range"), await part.text()], [206, "bytes 2-4/10", "234"]);
  assert.deepEqual([whole.headers.get("content-disposition"), whole.headers.get("cache-control")], ["attachment", "max-age=60"]);
  const unchanged = await file({ "If-None-Match": whole.headers.get("etag") });
  assert.deepEqual([unchanged.status, unchanged.headers.get("cache-control")], [304, "max-age=60"]);
  for (const headers of [{ Range: "bytes=2-4", "If-Range": '"old"' }, { "If-None-Match": "abc" }, { "If-None-Match": '"old"' }]) {
    const response = await file(headers);
    assert.deepEqual([response.status, await response.text()], [200, "0123456789"]);
  }

  const email = (subject) =>
    worker.fetch("/cdn-cgi/handler/email?from=a%40example.com&to=b%40example.com", {
      method: "POST",
      body: `From: a@example.com\r\nTo: b@example.com\r\nMessage-ID: <1@example.com>\r\nSubject: ${subject}\r\n\r\n本文`,
    });
  assert.equal((await email("hello")).status, 200);
  assert.equal(await eventually("email"), "a@example.com b@example.com hello true true");
  assert.equal((await email("spam")).status, 200);
  assert.equal(await eventually("email"), "a@example.com b@example.com hello true true");
  assert.equal(await (await worker.fetch("/mail", { method: "POST", body: "本文" })).text(), "sent");

  const cron = await worker.fetch("/cdn-cgi/handler/scheduled?cron=*%2F5+*+*+*+*");
  assert.equal(cron.status, 200);
  assert.equal(await eventually("cron"), "*/5 * * * *");

  // The local runtime ends with the isolate, so requests fail until wrangler has started it again.
  const trapped = async (path, body) => {
    const before = await (await worker.fetch("/isolate")).text();
    const response = await worker.fetch(path, { method: "POST", body }).catch(() => undefined);
    for (let i = 0; i < 60; i++) {
      const next = await worker.fetch("/isolate").catch(() => undefined);
      if (next?.ok && (await next.text()) !== before) return response?.status;
      await new Promise((resolve) => setTimeout(resolve, 250));
    }
    assert.fail(`${path} did not lead to a new isolate`);
  };
  for (const path of ["/trap", "/trap?kind=later", "/trap?kind=error", "/count/trap?name=trap"]) {
    assert.notEqual(await trapped(path), 200, path);
  }
  assert.equal(await (await count("/count?name=trap")).text(), "1");
  // Locally, the workflow that trapped stays "running", because its engine ends too. Others must still run.
  await trapped("/signup?id=trap", "trap");
  assert.equal((await worker.fetch("/signup?id=three", { method: "POST", body: "refuse" })).status, 202);
  assert.match(await signup("three", "errored"), /^errored - .*refused/);
  console.log("ok");
} finally {
  await worker.stop();
  upstream.close();
  upstream.closeAllConnections();
  tcp.close();
}
