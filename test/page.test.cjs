// Unit tests for docs/app.js, against fake servers. Run: node --test test/page.test.cjs (needs Foundry's cast)
"use strict";
const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const crypto = require("node:crypto");
const { execFileSync } = require("node:child_process");
const page = require(process.env.PAGE || "../docs/app.js");

const docs = path.join(__dirname, "../docs");
const addr = (n) => "0x" + n.toString(16).padStart(40, "0");
const [A, B, C, D, SAFE] = [0xa1, 0xb1, 0xc1, 0xd1, 0x5afe].map(addr);
const word = (x) => BigInt(x).toString(16).padStart(64, "0");
const encodeList = (l) => "0x" + word(32) + word(l.length) + l.map(word).join("");
const hex = (n) => "0x" + n.toString(16);
const [ETH, BASE, UNI] = page.CHAINS;

const now = () => Math.floor(Date.now() / 1000);
const answer = (result) => ({ status: 200, json: async () => ({ jsonrpc: "2.0", id: 1, result }) });

/// A chain with one Safe. `versions` is [[from block, owners], ...]; the first entry is the block it was created in.
function fakeChain(chain, versions, { head = 1000, threshold = 1, age = 5, fail = () => null } = {}) {
  const fetchFn = async (_, init) => {
    const { method, params } = JSON.parse(init.body);
    const reply = (x) => ({ status: 200, json: async () => ({ jsonrpc: "2.0", id: 1, ...x }) });
    const tag = method === "eth_getBlockByNumber" ? params[0] : params[1];
    const block = tag === "latest" ? head : Number(tag || 0);
    const error = fail({ method, block, params, tag });
    if (error) return reply({ error });
    const live = versions.filter(([from]) => from <= block).at(-1);
    if (method === "eth_chainId") return reply({ result: "0x" + chain.id.toString(16) });
    if (method === "eth_blockNumber") return reply({ result: "0x" + head.toString(16) });
    if (method === "eth_getCode") return reply({ result: live ? "0x60" : "0x" });
    if (method === "eth_getBlockByNumber") {
      return reply({ result: { number: hex(block), timestamp: hex(block === head ? now() - age : 0x65920080) } }); // history: 2024-01-01
    }
    if (!live) return reply({ result: "0x" });
    if (params[0].data === page.SEL["getOwners()"]) return reply({ result: encodeList(live[1]) });
    if (params[0].data === page.SEL["getThreshold()"]) return reply({ result: "0x" + word(threshold) });
    return reply({ error: { code: 3, message: "execution reverted" } });
  };
  return { rpc: page.client(chain, ["https://rpc.example/"], fetchFn), fetchFn };
}

const safe = (chain, owners, more = {}) => ({ chain, address: SAFE, state: "safe", owners, threshold: 1, ...more });
const other = (chain, state) => ({ chain, address: SAFE, state, error: "down" });
const read = (seen = {}, more = {}) => ({ past: { seen, checks: 16, ...more } });

test("selectors and event topics match their signatures", () => {
  for (const [sig, selector] of Object.entries(page.SEL)) assert.equal(execFileSync("cast", ["sig", sig]).toString().trim(), selector);
  const src = fs.readFileSync(path.join(__dirname, "../src/OffboardModule.sol"), "utf8");
  for (const [topic, [name]] of Object.entries(page.OUTCOMES)) {
    const types = src.match(new RegExp("event " + name + "\\((.*?)\\)"))[1].split(",").map((p) => p.trim().split(" ")[0]);
    assert.equal(execFileSync("cast", ["keccak", name + "(" + types + ")"]).toString().trim(), topic);
  }
});

test("the page's security policy covers its style, and nothing loads from elsewhere", () => {
  const html = fs.readFileSync(path.join(docs, "index.html"), "utf8");
  const css = html.match(/<style>([\s\S]*?)<\/style>/)[1];
  assert.ok(html.includes("'sha256-" + crypto.createHash("sha256").update(css).digest("base64") + "'"), "update the style hash");
  const link = '<a href="https://github.com/apeirs/offboard">'; // the one link out: followed on a click, never loaded
  assert.equal(html.split(link).length, 2);
  assert.doesNotMatch(html.replace(link, ""), /(src|href)="(https?:)?\/\//);
  assert.doesNotMatch(html, /unsafe-|\son\w+=|\sstyle=/);
  const js = fs.readFileSync(path.join(docs, "app.js"), "utf8");
  assert.doesNotMatch(js, /innerHTML|outerHTML|insertAdjacent|document\.write|eval\(|eth_send|personal_|localStorage|window\.ethereum/);
  assert.ok(html.includes("checks up to 16 moments") && js.includes("EVEN_CHECKS = 12") && js.includes("NEW_CHECKS = 4"));
});

test("a signer seen earlier on the chain that lacks them is marked removed, and sorted first", () => {
  const r = page.compare([safe(BASE, [A, B], read({ [C]: { block: 5, date: "2026-01-01" } })), safe(UNI, [A, B, C], read())]);
  assert.equal(r.level, "removed");
  assert.match(r.text, /^1 signer who was removed on one chain is still an owner on another\. This can be intended\.$/);
  assert.deepEqual(r.rows.map((x) => [x.owner, x.flag]), [[C, "removed"], [A, "same"], [B, "same"]]);
  assert.deepEqual(r.rows[0].cells.map((c) => c.kind), ["removed", "owner"]);
});

test("without proof of a removal it is only a difference", () => {
  const r = page.compare([safe(BASE, [A], read()), safe(UNI, [A, C], read()), safe(ETH, [A], read())]);
  assert.equal(r.level, "differs");
  assert.match(r.text, /1 signer is an owner on some chains only, with no proof of a removal/);
  assert.deepEqual(r.rows[0].cells.map((c) => c.checks), [16, undefined, 16]);
});

test("removed and merely different signers are counted apart", () => {
  const r = page.compare([safe(BASE, [A], read({ [B]: { block: 1 } })), safe(UNI, [A, B, C, D], read())]);
  assert.match(r.text, /^1 signer who was removed .* another\. 2 more signers are owners on some chains only/);
});

test("same owners in another order are the same; a threshold difference is reported", () => {
  const same = page.compare([safe(BASE, [A, B]), safe(UNI, [B, A])]);
  assert.equal(same.level, "same");
  assert.equal(same.text, "The Safes on Base and Unichain have the same owners.");
  assert.match(page.compare([safe(BASE, [A, B]), safe(UNI, [B, A], { threshold: 2 })]).text, /The thresholds differ/);
});

test("an unread chain is never 'no difference'", () => {
  const two = page.compare([safe(BASE, [A]), safe(UNI, [A]), other(ETH, "unread")]);
  assert.notEqual(two.level, "same");
  assert.match(two.text, /Not read, so not compared: Ethereum\./);
  assert.equal(two.rows[0].cells[2].kind, "unread");
  const one = page.compare([safe(BASE, [A]), other(UNI, "unread")]);
  assert.equal(one.level, "none");
  assert.match(one.text, /^Nothing to compare: only one Safe was read, on Base\. Not read, so not compared: Unichain\.$/);
  assert.match(page.compare([other(BASE, "unread")]).text, /no Safe was read/);
});

test("no Safe and not a Safe are not compared", () => {
  const r = page.compare([safe(BASE, [A]), other(UNI, "nocode"), other(ETH, "notsafe")]);
  assert.equal(r.level, "none");
  assert.match(r.text, /Nothing to compare/);
  assert.deepEqual(r.rows[0].cells.map((c) => c.kind), ["owner", "nosafe", "nosafe"]);
});

test("reading a Safe: found, empty address, other contract, bad threshold", async () => {
  const ok = await page.readSafe(fakeChain(BASE, [[10, [A, B]]], { threshold: 2 }).rpc, SAFE);
  assert.deepEqual([ok.state, ok.owners, ok.threshold], ["safe", [A, B], 2]);
  assert.equal((await page.readSafe(fakeChain(BASE, []).rpc, SAFE)).state, "nocode");
  const reverting = fakeChain(BASE, [[10, [A]]], { fail: ({ method }) => method === "eth_call" && { code: 3, message: "execution reverted" } });
  assert.equal((await page.readSafe(reverting.rpc, SAFE)).state, "notsafe");
});

test("a server error at any step is 'unread', not 'no Safe'", async () => {
  for (const bad of ["eth_chainId", "eth_getBlockByNumber", "eth_getCode", "eth_call"]) {
    const c = fakeChain(BASE, [[10, [A]]], { fail: ({ method }) => method === bad && { code: -32005, message: "rate limit exceeded" } });
    const s = await page.readSafe(c.rpc, SAFE);
    assert.equal(s.state, "unread", bad);
    assert.match(s.error, /rate limit/);
  }
});

test("a server for another chain is refused, a dead server is skipped", async () => {
  const wrong = page.client(UNI, ["https://rpc.example/"], async () => ({ status: 200, json: async () => ({ result: "0x1" }) }));
  const s = await page.readSafe(wrong, SAFE);
  assert.equal(s.state, "unread");
  assert.match(s.error, /for chain 1, not 130/);
  const skip = page.client(UNI, ["https://dead.example/", "https://ok.example/"], async (url, init) => {
    if (url.includes("dead")) throw new TypeError("failed to fetch");
    return answer({ eth_chainId: "0x82", eth_getBlockByNumber: { number: "0x7", timestamp: hex(now()) } }[JSON.parse(init.body).method]);
  });
  assert.equal((await skip.head()).number, 7);
});

test("a rate-limited call gets one more round", async () => {
  let n = 0;
  const c = fakeChain(BASE, [[10, [A]]], { fail: ({ method }) => method === "eth_getCode" && n++ === 0 && { code: -32005, message: "rate limit exceeded" } });
  assert.equal((await page.readSafe(c.rpc, SAFE)).state, "safe");
});

test("history: finds a first owner who was removed, and doesn't invent one", async () => {
  const c = fakeChain(BASE, [[437, [A, C]], [500, [A]]]);
  const past = await page.readPast(c.rpc, await page.readSafe(c.rpc, SAFE), [C, D]);
  assert.deepEqual(Object.keys(past.seen), [C]);
  assert.ok(past.seen[C].block >= 437 && past.seen[C].block < 500);
  assert.equal(past.seen[C].date, "2024-01-01");
  assert.equal(past.checks, 16);
  assert.ok(!("error" in past));
});

test("history: an owner present only at the creation block is found", async () => {
  const c = fakeChain(BASE, [[437, [A, C]], [438, [A]]]);
  assert.equal((await page.readPast(c.rpc, await page.readSafe(c.rpc, SAFE), [C])).seen[C].block, 437);
});

test("history: a server without old state proves nothing and says so", async () => {
  const c = fakeChain(BASE, [[437, [A, C]], [500, [A]]], { fail: ({ method, block }) => /call|Code/.test(method) && block < 990 && { code: -32000, message: "missing trie node" } });
  const past = await page.readPast(c.rpc, await page.readSafe(c.rpc, SAFE), [C]);
  assert.deepEqual([past.seen, past.checks], [{}, 0]);
  assert.match(past.error, /missing trie node/);
});

test("history: the checks are within the Safe's life, without repeats", () => {
  for (const [created, head] of [[10, 1000], [437, 437], [437, 438], [437, 440], [1, 5e8]]) {
    const blocks = page.pastBlocks(created, head);
    assert.equal(new Set(blocks).size, blocks.length);
    assert.ok(blocks.length <= 16 && blocks.at(-1) === created && blocks[0] <= Math.max(created, head - 1));
  }
});

// Independent review of 2026-12-25, one test per finding.

test("review 1: an unusable owner list is not read, never green, and named", async () => {
  const good = await page.readSafe(fakeChain(BASE, [[10, [A]]]).rpc, SAFE);
  const truncated = encodeList([A, B]).slice(0, -64);
  const long = encodeList(Array.from({ length: 501 }, (_, i) => 100 + i));
  for (const list of [truncated, "0x", long, encodeList([])]) {
    const rpc = page.client(UNI, ["https://rpc.example/"], async (_, init) => {
      const { method, params } = JSON.parse(init.body);
      if (method === "eth_call") return answer(params[0].data === page.SEL["getOwners()"] ? list : "0x" + word(1));
      return answer({ eth_chainId: "0x82", eth_blockNumber: "0x3e8", eth_getCode: "0x60", eth_getBlockByNumber: { number: "0x3e8", timestamp: hex(now()) } }[method]);
    });
    const odd = await page.readSafe(rpc, SAFE);
    assert.equal(odd.state, "unread");
    const r = page.compare([good, safe(ETH, [A]), odd]);
    assert.notEqual(r.level, "same");
    assert.match(r.text, /Not read, so not compared: Unichain\./);
  }
  const r = page.compare([good, safe(ETH, [A]), other(UNI, "notsafe")]);
  assert.notEqual(r.level, "same");
  assert.match(r.text, /Not a Safe, so not compared: Unichain\./);
});

test("review 2: a server with an old newest block is refused, and the next one is asked", async () => {
  const old = fakeChain(BASE, [[10, [A]]], { age: 11 * 60 });
  const s = await page.readSafe(old.rpc, SAFE);
  assert.equal(s.state, "unread");
  assert.match(s.error, /newest block is 11 minutes older/);
  const chains = { "https://old.example/": old, "https://new.example/": fakeChain(BASE, [[10, [A]], [900, [A, B]]]) };
  const both = page.client(BASE, Object.keys(chains), (url, init) => chains[url].fetchFn(url, init));
  const fresh = await page.readSafe(both, SAFE);
  assert.deepEqual(fresh.owners, [A, B]);
  assert.ok(Math.abs(fresh.time - now()) < 60);
});

test("review 3: a lagging backend behind the same address can't make a new signer look removed", async () => {
  // B is added at block 900. A backend that stopped at 850 answers "latest" from there, and doesn't know block 1000.
  const build = (lagging) => {
    let n = 0;
    const fresh = fakeChain(BASE, [[10, [A]], [900, [A, B]]]);
    const behind = fakeChain(BASE, [[10, [A]]], { head: 850, fail: ({ block }) => block > 850 && { code: -32000, message: "header not found" } });
    return page.client(BASE, ["https://rpc.example/"], (url, init) => {
      const { method, params } = JSON.parse(init.body);
      const now = method === "eth_call" && (params[1] === "latest" || Number(params[1]) === 1000);
      return (now && lagging(n++) ? behind : fresh).fetchFn(url, init);
    });
  };
  const once = await page.readSafe(build((n) => n === 0), SAFE);
  assert.deepEqual(once.owners, [A, B]);
  const always = await page.readSafe(build(() => true), SAFE);
  assert.equal(always.state, "unread");
  assert.match(always.error, /header not found/);
});

test("review 4: nothing is said about proof while the history is still being read", () => {
  const r = page.compare([safe(BASE, [A]), safe(UNI, [A, B])]);
  assert.doesNotMatch(r.text, /no proof/);
  assert.match(r.text, /Still checking the history on Base\./);
  assert.equal(r.rows[0].cells[0].pending, true);
});

test("review 5: a chain whose history was not read is named in the verdict", () => {
  const gap = { past: { state: "unread", seen: {}, checks: 0, error: "missing trie node" } };
  const r = page.compare([safe(BASE, [A], gap), safe(UNI, [A, B], read())]);
  assert.doesNotMatch(r.text, /no proof/);
  assert.match(r.text, /history on Base was not fully read, so a removal there may not show/);
  // Not a gap if every signer missing there is already proven removed.
  assert.doesNotMatch(page.compare([safe(BASE, [A], read({ [B]: { block: 5 } }, { error: "x" })), safe(UNI, [A, B])]).text, /history/);
});

test("review 6: failed history reads are not counted, and leave the other proofs standing", async () => {
  const versions = [[437, [A, C]], [600, [A]]];
  const bad = (from, to) => ({ fail: ({ method, block }) => method === "eth_call" && block >= from && block < to && { code: -32000, message: "missing trie node" } });
  const one = fakeChain(BASE, versions, bad(700, 750));
  const past = await page.readPast(one.rpc, await page.readSafe(one.rpc, SAFE), [C, D]);
  assert.deepEqual(Object.keys(past.seen), [C]);
  assert.equal(past.checks, 15);
  assert.match(past.error, /missing trie node/);
  const none = fakeChain(BASE, versions, bad(0, 1000));
  assert.equal((await page.readPast(none.rpc, await page.readSafe(none.rpc, SAFE), [C])).checks, 0);
  const date = fakeChain(BASE, versions, { fail: ({ method, block }) => method === "eth_getBlockByNumber" && block < 1000 && { code: 1, message: "no" } });
  assert.equal((await page.readPast(date.rpc, await page.readSafe(date.rpc, SAFE), [C])).seen[C].date, null);
});

test("review 7: a signer added and removed in the newest stretch is found", async () => {
  for (const [added, removed] of [[950, 965], [980, 996]]) {
    const c = fakeChain(BASE, [[10, [A]], [added, [A, C]], [removed, [A]]]);
    const past = await page.readPast(c.rpc, await page.readSafe(c.rpc, SAFE), [C]);
    assert.deepEqual(Object.keys(past.seen), [C]);
  }
});

test("review 8: the example shows a removed signer and is marked as made up", () => {
  const r = page.compare(page.example());
  assert.equal(r.level, "removed");
  assert.deepEqual(r.rows.map((x) => x.flag), ["removed", "differs", "same", "same"]);
  assert.match(fs.readFileSync(path.join(docs, "app.js"), "utf8"), /clear\("Made-up example, not read from a chain"\);\n\s*showComparison\(example\(\)\)/);
});

test("Offboard: reads debt, floor and the newest outcome; a dead destination is 'unread'", async () => {
  const src = fs.readFileSync(path.join(docs, "app.js"), "utf8");
  assert.ok(src.includes("LOOKBACK = 45000") && src.includes("LOG_STEP = 9000"));
  const [MOD, PROVIDER] = [0x33, 0x44].map(addr);
  const blocked = Object.keys(page.OUTCOMES).find((t) => page.OUTCOMES[t][0] === "BlockedByFloor");
  const answers = {
    "HOME_CHAIN_ID()": word(8453), "HOME_SAFE()": word(SAFE), "SAFE()": word(SAFE), "floor()": word(1), "getThreshold()": word(2),
    "isModuleEnabled(address)": word(0), "_SERVICE_PROVIDER()": word(PROVIDER), "debt(address)": word(7), "reserves(address)": word(9),
    "destinations()": word(32) + word(2) + word(130) + word(MOD) + word(1) + word(MOD),
  };
  const ranges = [];
  const make = (chain) => page.client(chain, ["https://rpc.example/"], async (_, init) => {
    const { method, params } = JSON.parse(init.body);
    if (chain === ETH) throw new TypeError("failed to fetch");
    let result = "0x" + chain.id.toString(16);
    if (method === "eth_call") result = "0x" + answers[Object.keys(page.SEL).find((k) => params[0].data.startsWith(page.SEL[k]))];
    if (method === "eth_getBalance") result = "0x5";
    if (method === "eth_getBlockByNumber") result = { number: hex(100000), timestamp: hex(now()) };
    if (method === "eth_getLogs") {
      const [from, to] = [Number(params[0].fromBlock), Number(params[0].toBlock)];
      ranges.push([from, to]);
      const log = (topics) => ({ topics, transactionHash: "0xabc" });
      result = from <= 85000 && to >= 85000 ? [log(["0x1", "0x2", "0x" + word(A)]), log([blocked, "0x2", "0x" + word(C)]), log(["0x9"])] : [];
    }
    return { status: 200, json: async () => ({ result }) };
  });
  const clients = new Map([ETH, UNI, page.REACTIVE].map((c) => [c.id, make(c)]));
  const o = await page.readOffboard(addr(0x55), (id) => clients.get(id));
  assert.equal(o.state, "read");
  assert.deepEqual(o.home, { chainId: 8453, safe: SAFE });
  const [uni, eth] = o.destinations;
  assert.deepEqual([uni.enabled, uni.floor, uni.threshold, uni.fees], [false, 1n, 2n, { debt: 7n, deposit: 9n, balance: 5n }]);
  assert.deepEqual([uni.outcome.name, uni.outcome.signer], ["BlockedByFloor", C]);
  assert.deepEqual(ranges, [[91001, 100000], [82001, 91000]]);
  assert.equal(eth.state, "unread");
});

test("odd owner lists are refused", () => {
  assert.deepEqual(page.decodeOwners(encodeList([A, B])), [A, B]);
  const bad = ["0x", "0x" + word(1), encodeList([]), encodeList([A, A]), encodeList([0]), encodeList([1]), encodeList([A]) + word(0),
    encodeList([1n << 160n]), "0x" + word(64) + word(1) + word(A), "0x" + word(32) + word(1n << 255n), "<b>", null];
  for (const data of bad) assert.throws(() => page.decodeOwners(data), page.BadAnswer, String(data));
});

test("RPC addresses: https, or http on this machine only", () => {
  for (const ok of ["https://rpc.example/key", "http://127.0.0.1:8545", "http://localhost:8545"]) assert.ok(page.checkRpcUrl(ok));
  for (const bad of ["http://rpc.example", "javascript:alert(1)", "rpc.example", "https://a:b@rpc.example", "http://127.0.0.1.example"]) {
    assert.throws(() => page.checkRpcUrl(bad), undefined, bad);
  }
});

test("amounts are printed in full", () => {
  assert.equal(page.formatUnits(49950374388713n, "ETH"), "0.000049950374388713 ETH");
  assert.equal(page.formatUnits(5n * 10n ** 18n, "REACT"), "5 REACT");
  assert.equal(page.formatUnits(0n, "ETH"), "0 ETH");
});
