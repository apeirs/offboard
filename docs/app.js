"use strict";
// Offboard signer check. Read only: it calls eth_* read methods on public RPC servers and nothing else.
// Everything that comes from a chain or a server is untrusted and reaches the page through textContent only.

const CHAINS = [
  { id: 1, name: "Ethereum", unit: "ETH", rpcs: ["https://mainnet.gateway.tenderly.co", "https://rpc.mevblocker.io", "https://ethereum-rpc.publicnode.com"] },
  { id: 8453, name: "Base", unit: "ETH", rpcs: ["https://mainnet.base.org", "https://base.gateway.tenderly.co", "https://base.drpc.org", "https://base-rpc.publicnode.com"] },
  { id: 130, name: "Unichain", unit: "ETH", rpcs: ["https://unichain.gateway.tenderly.co", "https://mainnet.unichain.org", "https://unichain-rpc.publicnode.com"] },
  { id: 10, name: "OP Mainnet", unit: "ETH", rpcs: ["https://mainnet.optimism.io", "https://optimism.gateway.tenderly.co", "https://optimism-rpc.publicnode.com"] },
  { id: 42161, name: "Arbitrum One", unit: "ETH", rpcs: ["https://arb1.arbitrum.io/rpc", "https://arbitrum-one-rpc.publicnode.com"] },
];
const REACTIVE = { id: 1597, name: "Reactive", unit: "REACT", rpcs: ["https://mainnet-rpc.rnk.dev/"] };

const TIMEOUT_MS = 15000;
const RETRY_MS = 2500; // free servers limit bursts, so a refused call gets one more round
const MAX_AGE = 600; // seconds; a server whose newest block is older is not used
const EVEN_CHECKS = 12; // moments spread evenly over a Safe's life at which its owner list is read
const NEW_CHECKS = 4; // and more in the newest stretch, each half as far from now as the one before
const LOOKBACK = 45000; // blocks searched for the last Offboard outcome, as in tools/status.sh
const LOG_STEP = 9000;
const MAX_OWNERS = 500;

const SEL = {
  "getOwners()": "0xa0e67e2b",
  "getThreshold()": "0xe75235b8",
  "HOME_CHAIN_ID()": "0x8f65be85",
  "HOME_SAFE()": "0x8a916739",
  "destinations()": "0x8d17b383",
  "SAFE()": "0x885a1ffa",
  "floor()": "0x40695363",
  "isModuleEnabled(address)": "0x2d9ad53d",
  "_SERVICE_PROVIDER()": "0x257658ea",
  "debt(address)": "0x9b6c56ec",
  "reserves(address)": "0xd66bd524",
};

const OUTCOMES = {
  "0xb556e644b056c9f6127f294b566c3d3fa7f2ac6e02aab3883fde568a1cbd350d": ["Removed", "the signer was removed from this Safe"],
  "0x9e2dd530a45094e5753acc84767998a6f71703ea49b1606b4baf09f726255ff7": ["AlreadyGone", "the signer was not an owner of this Safe"],
  "0x9a3094da9e3a90604a49c17b9a2f2a0ad29750448f60da9e8c501807dbdcf8b2": ["BlockedByFloor", "NOT removed: the floor doesn't allow it, so the Safe must act itself"],
  "0xa60b0b9186b286c42d5833e450727588e1d9bc098b63e5e6db5b397a1ac23f67": ["SafeRefused", "NOT removed: the Safe refused the call"],
  "0x2d14271caa37b883d00fb360d2bbbb744ae91ae9364370a0f7022653ab972919": ["Replayed", "this removal had already been handled"],
};

// ---------------------------------------------------------------- decoding (strict: anything odd throws)

class BadAnswer extends Error {} // the server answered, but not with what this function returns on the contract we expect

const isAddress = (s) => typeof s === "string" && /^0x[0-9a-fA-F]{40}$/.test(s);
const hex = (n) => "0x" + n.toString(16);

function words(data) {
  if (typeof data !== "string" || !/^0x([0-9a-fA-F]{64})+$/.test(data)) throw new BadAnswer("unexpected answer");
  return data.slice(2).toLowerCase().match(/.{64}/g);
}

function wordToAddress(w) {
  if (!/^0{24}/.test(w)) throw new BadAnswer("not an address");
  return "0x" + w.slice(24);
}

function decodeUint(data) {
  const w = words(data);
  if (w.length !== 1) throw new BadAnswer("not a number");
  return BigInt("0x" + w[0]);
}

function decodeAddress(data) {
  const w = words(data);
  if (w.length !== 1) throw new BadAnswer("not an address");
  return wordToAddress(w[0]);
}

function decodeArray(data, width, max) {
  const w = words(data);
  if (w.length < 2 || BigInt("0x" + w[0]) !== 32n) throw new BadAnswer("not a list");
  const n = BigInt("0x" + w[1]);
  if (n > BigInt(max)) throw new BadAnswer("a list of more than " + max);
  if (w.length !== 2 + Number(n) * width) throw new BadAnswer("not a list");
  return Array.from({ length: Number(n) }, (_, i) => w.slice(2 + i * width, 2 + (i + 1) * width));
}

function decodeOwners(data) {
  const owners = decodeArray(data, 1, MAX_OWNERS).map(([w]) => wordToAddress(w));
  if (!owners.length || new Set(owners).size !== owners.length) throw new BadAnswer("not an owner list");
  if (owners.some((o) => BigInt(o) < 2n)) throw new BadAnswer("not an owner list");
  return owners;
}

const decodeDestinations = (data) =>
  decodeArray(data, 2, 64).map(([id, mod]) => ({ chainId: Number(BigInt("0x" + id)), module: wordToAddress(mod) }));

function formatUnits(wei, unit) {
  const s = wei.toString().padStart(19, "0");
  const frac = s.slice(-18).replace(/0+$/, "");
  return s.slice(0, -18) + (frac ? "." + frac : "") + " " + unit;
}

// ---------------------------------------------------------------- RPC

class Reverted extends Error {}

// Errors that can pass: a burst limit, or a server that is a little behind the block we ask for.
const canPass = (message) => /rate limit|limit reached|too many|HTTP 429|(block|header) not found|unsupported block|newest block is/i.test(message);
const isRevert = (e) => e.code === 3 || /revert|invalid opcode/i.test(String(e.message));
const clip = (s, n = 90) => (String(s).length > n ? String(s).slice(0, n) + "..." : String(s));

function checkRpcUrl(text) {
  let u;
  try {
    u = new URL(text);
  } catch {
    throw new Error("the RPC address is not a URL");
  }
  const local = u.protocol === "http:" && (u.hostname === "127.0.0.1" || u.hostname === "localhost");
  if (u.protocol !== "https:" && !local) throw new Error("the RPC address must start with https://");
  if (u.username || u.password) throw new Error("the RPC address must not contain a password");
  return u.href;
}

async function post(url, method, params, fetchFn) {
  const stop = new AbortController();
  const timer = setTimeout(() => stop.abort(), TIMEOUT_MS);
  let body;
  let status;
  try {
    const res = await fetchFn(url, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
      credentials: "omit",
      referrerPolicy: "no-referrer",
      cache: "no-store",
      signal: stop.signal,
    });
    status = res.status;
    body = await res.json();
  } catch {
    throw new Error(stop.signal.aborted ? "no answer in time" : status ? "HTTP " + status : "no connection");
  } finally {
    clearTimeout(timer);
  }
  if (body && body.error) {
    const message = clip(body.error.message || "error");
    throw method === "eth_call" && isRevert(body.error) ? new Reverted(message) : new Error(message);
  }
  if (!body || body.result === undefined || body.result === null) throw new Error("empty answer");
  return body.result;
}

/// One chain, one or more servers. A server that fails, or answers with something `decode` refuses, is skipped for that
/// call. One on the wrong chain or with an old newest block is never used. Reads name their block, so that a server which
/// doesn't have it yet fails instead of answering from an older one.
function client(chain, urls, fetchFn = (...a) => fetch(...a)) {
  const checked = new Map();
  const check = async (url) => {
    const id = Number(await post(url, "eth_chainId", [], fetchFn));
    if (id !== chain.id) throw new Error("this server is for chain " + clip(id, 20) + ", not " + chain.id);
    const block = await post(url, "eth_getBlockByNumber", ["latest", false], fetchFn);
    const [number, time] = [Number(block.number), Number(block.timestamp)];
    if (!Number.isSafeInteger(number) || !Number.isSafeInteger(time)) throw new BadAnswer("unexpected answer");
    const age = Math.floor(Date.now() / 1000) - time;
    if (age > MAX_AGE) throw new Error("its newest block is " + Math.floor(age / 60) + " minutes older than this device's clock");
    return { number, time };
  };
  const each = async (ask, retry = true) => {
    const errors = [];
    for (const url of urls) {
      try {
        if (!checked.has(url)) checked.set(url, check(url));
        return await ask(url, await checked.get(url));
      } catch (e) {
        if (e instanceof Reverted) throw e;
        errors.push([new URL(url).host + ": " + e.message, e]);
      }
    }
    if (retry && errors.some(([text]) => canPass(text))) {
      checked.clear();
      await new Promise((done) => setTimeout(done, RETRY_MS));
      return each(ask, false);
    }
    const text = errors.map(([t]) => t).join("; ");
    throw errors.every(([, e]) => e instanceof BadAnswer) ? new BadAnswer(text) : new Error(text);
  };
  const call = (method, params, decode = (x) => x) => each(async (url) => decode(await post(url, method, params, fetchFn)));
  return {
    chain,
    call,
    head: () => each(async (_, head) => head),
    read: (block, to, sig, decode, arg) =>
      call("eth_call", [{ to, data: SEL[sig] + (arg ? arg.slice(2).toLowerCase().padStart(64, "0") : "") }, hex(block)], decode),
    hasCode: (block, address) =>
      call("eth_getCode", [address, hex(block)], (code) => {
        if (typeof code !== "string" || !/^0x([0-9a-fA-F]{2})*$/.test(code)) throw new BadAnswer("unexpected answer");
        return code !== "0x";
      }),
  };
}

// ---------------------------------------------------------------- Safes

/// state: "safe" (owners, threshold), "nocode", "notsafe", or "unread" (error). Only "safe" is ever compared, and
/// "notsafe" is only said of a contract that refuses the question: an odd answer can also be the server's fault.
async function readSafe(rpc, address) {
  const safe = { chain: rpc.chain, address: address.toLowerCase() };
  try {
    const { number, time } = await rpc.head();
    Object.assign(safe, { head: number, time });
    if (!(await rpc.hasCode(number, address))) return { ...safe, state: "nocode" };
    const owners = await rpc.read(number, address, "getOwners()", decodeOwners);
    const threshold = await rpc.read(number, address, "getThreshold()", decodeUint);
    if (threshold < 1n || threshold > BigInt(owners.length)) throw new BadAnswer("not a usable threshold");
    return { ...safe, state: "safe", owners, threshold: Number(threshold) };
  } catch (e) {
    if (e instanceof Reverted) return { ...safe, state: "notsafe" };
    return { ...safe, state: "unread", error: e.message + (e instanceof BadAnswer ? " (not a Safe, or a bad answer from the server)" : "") };
  }
}

/// The blocks to check in a Safe's life, newest first.
function pastBlocks(created, head) {
  const span = head - created;
  const blocks = [created];
  for (let i = 1; i < EVEN_CHECKS; ++i) blocks.push(created + Math.floor((span * i) / EVEN_CHECKS));
  for (let k = 1; k <= NEW_CHECKS; ++k) blocks.push(head - Math.ceil(span / EVEN_CHECKS / 2 ** k));
  return [...new Set(blocks)].sort((a, b) => b - a);
}

/// Was any of `missing` an owner here before? Finds the block where the Safe appeared, then reads the owner list at some
/// moments since. A hit proves a removal. No hit proves nothing: an owner can come and go between two checks.
/// `checks` counts the lists that were read. `error` is set if any read failed, and leaves the other ones standing.
async function readPast(rpc, safe, missing) {
  const past = { seen: {}, checks: 0 };
  let created = safe.head;
  try {
    let before = 0; // no code here yet
    while (created - before > 1) {
      const mid = Math.floor((before + created) / 2);
      if (await rpc.hasCode(mid, safe.address)) created = mid;
      else before = mid;
    }
  } catch (e) {
    past.error = e.message; // check the part of its life that is known
    if (created === safe.head) return past;
  }
  let failures = 0; // in a row
  for (const block of pastBlocks(created, safe.head)) {
    try {
      const owners = await rpc.read(block, safe.address, "getOwners()", decodeOwners);
      past.checks++;
      failures = 0;
      for (const o of missing) if (owners.includes(o) && !(o in past.seen)) past.seen[o] = { block, date: null };
    } catch (e) {
      past.error = e.message;
      if (++failures === 3) break;
    }
    if (missing.every((o) => o in past.seen)) break;
  }
  for (const hit of Object.values(past.seen)) {
    try {
      hit.date = await rpc.call("eth_getBlockByNumber", [hex(hit.block), false], (b) => new Date(Number(b.timestamp) * 1000).toISOString().slice(0, 10));
    } catch {
      // the block number is shown instead
    }
  }
  return past;
}

// ---------------------------------------------------------------- comparison (pure)

const missingFrom = (safe, all) => [
  ...new Set(all.filter((s) => s.state === "safe").flatMap((s) => s.owners).filter((o) => !safe.owners.includes(o))),
];

function cell(safe, owner) {
  if (safe.state === "unread") return { kind: "unread" };
  if (safe.state !== "safe") return { kind: "nosafe" };
  if (safe.owners.includes(owner)) return { kind: "owner" };
  if (!safe.past) return { kind: "absent", pending: true };
  if (owner in safe.past.seen) return { kind: "removed", ...safe.past.seen[owner] };
  return { kind: "absent", checks: safe.past.checks, incomplete: "error" in safe.past };
}

const list = (names) => (names.length < 2 ? names.join("") : names.slice(0, -1).join(", ") + " and " + names.at(-1));
const signers = (n, more = "") => n + " " + more + (n === 1 ? "signer" : "signers");

function compare(safes) {
  const read = safes.filter((s) => s.state === "safe");
  const names = (some) => list(some.map((s) => s.chain.name));
  const unread = safes.filter((s) => s.state === "unread");
  const other = safes.filter((s) => s.state === "notsafe");
  const owners = [...new Set(read.flatMap((s) => s.owners))];
  const rank = { removed: 0, differs: 1, same: 2 };
  const rows = owners
    .map((owner) => {
      const cells = safes.map((s) => cell(s, owner));
      const has = (kind) => cells.some((c) => c.kind === kind);
      return { owner, cells, flag: has("removed") ? "removed" : has("absent") ? "differs" : "same" };
    })
    .sort((a, b) => rank[a.flag] - rank[b.flag]);

  const removed = rows.filter((r) => r.flag === "removed").length;
  const differs = rows.filter((r) => r.flag === "differs").length;
  const text = [];
  let level = "none";
  if (read.length < 2) {
    text.push(read.length ? "Nothing to compare: only one Safe was read, on " + read[0].chain.name + "." : "Nothing to compare: no Safe was read.");
  } else {
    level = removed ? "removed" : differs ? "differs" : unread.length || other.length ? "none" : "same";
    if (removed) text.push(removed === 1 ? "1 signer who was removed on one chain is still an owner on another."
      : removed + " signers who were removed on one chain are still owners on another.");
    const open = read.filter((s) => missingFrom(s, safes).some((o) => !s.past || !(o in s.past.seen)));
    const pending = open.filter((s) => !s.past);
    const gaps = open.filter((s) => s.past && "error" in s.past);
    if (differs) {
      text.push(signers(differs, removed ? "more " : "") + (differs === 1 ? " is an owner" : " are owners") + " on some chains only" +
        (pending.length || gaps.length ? "." : ", with no proof of a removal."));
    }
    if (pending.length) text.push("Still checking the history on " + names(pending) + ".");
    if (gaps.length) text.push("The history on " + names(gaps) + " was not fully read, so a removal there may not show.");
    if (!removed && !differs) text.push("The Safes on " + names(read) + " have the same owners.");
    if (new Set(read.map((s) => s.threshold)).size > 1) text.push("The thresholds differ.");
    if (level === "removed" || level === "differs") text.push("This can be intended.");
  }
  if (other.length) text.push("Not a Safe, so not compared: " + names(other) + ".");
  if (unread.length) text.push("Not read, so not compared: " + names(unread) + ".");
  return { rows, level, text: text.join(" ") };
}

// ---------------------------------------------------------------- Offboard contracts (what tools/status.sh prints)

async function readFees(rpc, at, contract) {
  const provider = await rpc.read(at, contract, "_SERVICE_PROVIDER()", decodeAddress);
  return {
    debt: await rpc.read(at, provider, "debt(address)", decodeUint, contract),
    deposit: await rpc.read(at, provider, "reserves(address)", decodeUint, contract),
    balance: await rpc.call("eth_getBalance", [contract, hex(at)], BigInt),
  };
}

async function readOutcome(rpc, at, module) {
  const end = Math.max(at - LOOKBACK, 0);
  for (let hi = at; ; hi -= LOG_STEP) {
    const lo = Math.max(hi - LOG_STEP + 1, end);
    const logs = await rpc.call("eth_getLogs", [{ address: module, fromBlock: hex(lo), toBlock: hex(hi) }]);
    if (!Array.isArray(logs)) throw new BadAnswer("unexpected answer");
    const log = logs.filter((l) => l.topics.length === 3).at(-1); // the outcome events index the event id; FloorSet doesn't
    if (log) {
      const [name, meaning] = OUTCOMES[log.topics[0]] || ["unknown event", log.topics[0]];
      return { name, meaning, signer: wordToAddress(words(log.topics[2])[0]), tx: String(log.transactionHash) };
    }
    if (lo <= end) return null;
  }
}

async function readOffboard(reactive, rpcFor) {
  const rx = rpcFor(REACTIVE.id);
  let home;
  let destinations;
  let fees;
  try {
    const at = (await rx.head()).number;
    home = {
      chainId: Number(await rx.read(at, reactive, "HOME_CHAIN_ID()", decodeUint)),
      safe: await rx.read(at, reactive, "HOME_SAFE()", decodeAddress),
    };
    destinations = await rx.read(at, reactive, "destinations()", decodeDestinations);
    fees = await readFees(rx, at, reactive);
  } catch (e) {
    const wrong = e instanceof Reverted || e instanceof BadAnswer;
    return { state: wrong ? "notoffboard" : "unread", error: e.message };
  }
  const details = await Promise.all(
    destinations.map(async (d) => {
      try {
        const rpc = rpcFor(d.chainId);
        if (!rpc) throw new Error("this page has no server for chain " + d.chainId);
        const at = (await rpc.head()).number;
        const safe = await rpc.read(at, d.module, "SAFE()", decodeAddress);
        return {
          ...d,
          state: "read",
          safe,
          enabled: (await rpc.read(at, safe, "isModuleEnabled(address)", decodeUint, d.module)) === 1n,
          floor: await rpc.read(at, d.module, "floor()", decodeUint),
          threshold: await rpc.read(at, safe, "getThreshold()", decodeUint),
          fees: await readFees(rpc, at, d.module),
          outcome: await readOutcome(rpc, at, d.module),
        };
      } catch (e) {
        return { ...d, state: "unread", error: e.message };
      }
    }),
  );
  return { state: "read", home, fees, destinations: details };
}

// ---------------------------------------------------------------- page

/// Shown by the example button. Invented addresses and dates; nothing here was read from a chain.
function example() {
  const [a, b, c, d] = ["a11ce", "b0b", "ca201", "dade"].map((n) => "0x" + n.padStart(40, "0"));
  const safe = { address: "0x" + "5afe".repeat(10), state: "safe", threshold: 2 };
  return [
    { ...safe, chain: CHAINS[0], owners: [a, b, d], past: { seen: { [c]: { date: "2026-11-02" } }, checks: 16 } },
    { ...safe, chain: CHAINS[1], owners: [a, b, c, d] },
    { ...safe, chain: CHAINS[2], owners: [a, b, c], past: { seen: {}, checks: 16 } },
  ];
}

function startPage() {
  const $ = (id) => document.getElementById(id);
  const el = (tag, text, cls) => {
    const e = document.createElement(tag);
    if (text !== undefined) e.textContent = text;
    if (cls) e.className = cls;
    return e;
  };
  const chainName = (id) => ([...CHAINS, REACTIVE].find((c) => c.id === id) || { name: "chain " + id }).name;

  for (const chain of [...CHAINS, REACTIVE]) {
    const box = el("fieldset");
    box.append(el("legend", chain.name));
    const field = (id, label, placeholder) => {
      const l = el("label", label);
      const input = el("input");
      Object.assign(input, { id: id + "-" + chain.id, placeholder, autocomplete: "off", spellcheck: false });
      l.append(input);
      box.append(l);
    };
    if (chain !== REACTIVE) field("addr", "Safe address, if different here", "same as above");
    field("rpc", "RPC server", chain.rpcs[0]);
    box.append(el("p", "Default: " + chain.rpcs.map((u) => new URL(u).host).join(", then "), "small"));
    $("chains").append(box);
  }

  // A link can fill in the form, e.g. #safe=0x...&reactive=0x... It never starts a check by itself.
  const link = new URLSearchParams(location.hash.slice(1));
  for (const key of ["safe", "reactive"]) if (isAddress(link.get(key))) $(key).value = link.get(key);

  const CELL = {
    owner: () => ["owner", ""],
    removed: (c) => ["removed", c.date ? "was an owner on " + c.date : "was an owner at block " + c.block],
    absent: (c) => [
      "not an owner",
      c.pending ? "checking history..."
        : !c.checks ? "history not read"
          : "not seen in " + c.checks + (c.checks === 1 ? " past check" : " past checks") + (c.incomplete ? "; other checks failed" : ""),
    ],
    unread: () => ["not read", ""],
    nosafe: () => ["no Safe", ""],
  };
  const STATE = {
    safe: (s) => s.threshold + " of " + s.owners.length + " must sign",
    nocode: () => "no Safe: nothing deployed at this address",
    notsafe: () => "not a Safe: this address holds something else",
    unread: (s) => "not read: " + s.error,
  };
  const FLAG = { removed: "Removed on one chain, still an owner on another", differs: "Not on every chain", same: "" };

  function showComparison(safes) {
    const result = compare(safes);
    $("verdict").textContent = result.text;
    $("verdict").className = "verdict " + result.level;
    const states = $("states");
    states.replaceChildren();
    for (const s of safes) {
      const li = el("li", undefined, s.state);
      li.append(el("strong", s.chain.name), " " + STATE[s.state](s), el("code", s.address));
      if (s.time && s.state !== "unread") li.append(el("span", "read at block " + s.head + ", " + new Date(s.time * 1000).toISOString().slice(0, 19).replace("T", " ") + " UTC", "small"));
      if (s.past && s.past.error) li.append(el("span", (s.past.checks ? "history not fully read: " : "history not read: ") + s.past.error, "small"));
      states.append(li);
    }
    const table = $("owners");
    table.replaceChildren();
    table.hidden = !result.rows.length;
    if (!result.rows.length) return;
    const head = el("tr");
    for (const name of ["Signer", ...safes.map((s) => s.chain.name)]) {
      const th = el("th", name);
      th.scope = "col";
      head.append(th);
    }
    const thead = el("thead");
    thead.append(head);
    const body = el("tbody");
    for (const r of result.rows) {
      const tr = el("tr", undefined, r.flag);
      const th = el("th");
      th.scope = "row";
      th.append(el("code", r.owner));
      if (FLAG[r.flag]) th.append(el("span", FLAG[r.flag], "flag"));
      tr.append(th);
      r.cells.forEach((c, i) => {
        const [main, note] = CELL[c.kind](c);
        const td = el("td", undefined, c.kind);
        td.dataset.chain = safes[i].chain.name;
        const value = el("div", main);
        if (note) value.append(el("span", note, "small"));
        td.append(value);
        tr.append(td);
      });
      body.append(tr);
    }
    table.append(thead, body);
  }

  function showOffboard(o, reactive) {
    const out = $("offboard");
    out.replaceChildren(el("h2", "Offboard contract"));
    const facts = (title, pairs) => {
      const dl = el("dl");
      for (const [k, v, bad] of pairs) dl.append(el("dt", k), el("dd", v, bad ? "bad" : ""));
      out.append(el("h3", title), dl);
    };
    if (o.state !== "read") {
      out.append(el("p", o.state === "unread" ? "Not read: " + o.error : "This address doesn't answer like an Offboard contract on Reactive.", "bad"));
      return;
    }
    const feeRows = (f, unit) => [
      ["Debt", f.debt === 0n ? "none" : formatUnits(f.debt, unit) + ": in debt, so removals are being missed", f.debt !== 0n],
      ["Deposit", formatUnits(f.deposit, unit)],
      ["Balance", formatUnits(f.balance, unit)],
    ];
    facts("On Reactive", [["Contract", reactive.toLowerCase()], ["Home Safe", o.home.safe + " on " + chainName(o.home.chainId)], ...feeRows(o.fees, "REACT")]);
    if (!o.destinations.length) out.append(el("p", "No destinations are configured.", "bad"));
    for (const d of o.destinations) {
      const title = "Destination on " + chainName(d.chainId);
      if (d.state !== "read") {
        facts(title, [["Module", d.module], ["Status", "not read: " + d.error, true]]);
        continue;
      }
      const low = d.floor < d.threshold;
      facts(title, [
        ["Safe", d.safe],
        ["Module", d.module + (d.enabled ? ", enabled" : ", NOT enabled: nothing can be removed"), !d.enabled],
        ["Floor", d.floor === 0n ? "not set: every removal is blocked" : d.floor + " owners" + (low ? ", below the threshold of " + d.threshold + ": the home Safe's signers could take this Safe over" : ""), low],
        ...feeRows(d.fees, "ETH"),
        ["Last outcome", d.outcome ? d.outcome.name + " " + d.outcome.signer + ": " + d.outcome.meaning + " (tx " + d.outcome.tx + ")" : "none in the last " + LOOKBACK + " blocks", d.outcome && /^NOT/.test(d.outcome.meaning)],
      ]);
    }
  }

  async function run() {
    const main = $("safe").value.trim();
    const reactive = $("reactive").value.trim();
    if (main && !isAddress(main)) throw new Error("The Safe address must be 0x and 40 hex digits.");
    if (reactive && !isAddress(reactive)) throw new Error("The Offboard address must be 0x and 40 hex digits.");
    const rpcs = new Map();
    for (const chain of [...CHAINS, REACTIVE]) {
      const own = $("rpc-" + chain.id).value.trim();
      try {
        rpcs.set(chain.id, client(chain, own ? [checkRpcUrl(own)] : chain.rpcs));
      } catch (e) {
        throw new Error(chain.name + ": " + e.message + ".");
      }
    }
    let targets = [];
    for (const chain of CHAINS) {
      const other = $("addr-" + chain.id).value.trim();
      if (other && !isAddress(other)) throw new Error(chain.name + ": the Safe address must be 0x and 40 hex digits.");
      if (other || main) targets.push([chain.id, other || main]);
    }
    if (!targets.length && !reactive) throw new Error("Enter a Safe address first.");

    $("verdict").className = "verdict none";
    $("verdict").textContent = "Reading...";
    $("results").hidden = false;
    if (reactive) {
      const o = await readOffboard(reactive, (id) => rpcs.get(id));
      showOffboard(o, reactive);
      $("offboard").hidden = false;
      // Its own Safes can have another address per chain. Use those, unless the visitor typed something else.
      if (o.state === "read" && (!targets.length || main.toLowerCase() === o.home.safe)) {
        const typed = (id) => rpcs.has(id) && id !== REACTIVE.id && $("addr-" + id).value.trim();
        const own = [[o.home.chainId, o.home.safe], ...o.destinations.map((d) => [d.chainId, d.safe])].filter(([id]) => !typed(id));
        targets = [...own, ...targets.filter(([id]) => !own.some(([other]) => other === id))];
      }
    }
    const safes = await Promise.all(targets.map(([id, address]) =>
      address && rpcs.has(id) ? readSafe(rpcs.get(id), address)
        : { chain: { id, name: chainName(id) }, address: address || "unknown address", state: "unread", error: address ? "this page has no server for it" : "its module could not be read" }));
    showComparison(safes);
    await Promise.all(
      safes.map(async (s) => {
        if (s.state !== "safe") return;
        const missing = missingFrom(s, safes);
        if (!missing.length) return;
        s.past = await readPast(rpcs.get(s.chain.id), s, missing);
        showComparison(safes);
      }),
    );
    showComparison(safes);
  }

  const clear = (title) => {
    $("error").textContent = "";
    $("results").hidden = $("offboard").hidden = true;
    $("title").textContent = title;
    $("states").replaceChildren();
    $("owners").replaceChildren();
  };

  let busy = false; // not the disabled attribute: that would take the keyboard focus away
  const setBusy = (on) => {
    busy = on;
    for (const id of ["go", "example"]) $(id).setAttribute("aria-disabled", on);
  };

  $("form").addEventListener("submit", async (event) => {
    event.preventDefault();
    if (busy) return;
    setBusy(true);
    clear("Result");
    try {
      await run();
    } catch (e) {
      $("results").hidden = true;
      $("error").textContent = e.message;
    } finally {
      setBusy(false);
    }
  });

  $("example").addEventListener("click", () => {
    if (busy) return;
    clear("Made-up example, not read from a chain");
    showComparison(example());
    $("results").hidden = false;
  });
}

if (typeof document !== "undefined") startPage();
if (typeof module !== "undefined") {
  module.exports = {
    BadAnswer, CHAINS, example, REACTIVE, SEL, OUTCOMES, checkRpcUrl, client, compare, decodeDestinations, decodeOwners, formatUnits, missingFrom, pastBlocks,
    readOffboard, readPast, readSafe,
  };
}
