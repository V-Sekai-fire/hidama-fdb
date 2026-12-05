// Gates for the space view: discovery lists, owner routing per island, the strict datagram router with
// the island heartbeat, REDIRECT, the watchdog and the authority-gap timer. WebTransport, fetch and the
// timers are fakes, so nothing sleeps and nothing reaches a network.
// Run: node net/one-space.mjs

import assert from "node:assert/strict";
import { suite } from "./check.mjs";
import { Class, Op, Outcome, encode } from "./entity-packet.mjs";

const { test, run } = suite("one space");
const realSetImmediate = setImmediate;
async function settle() {
	for (let round = 0; round < 24; round++) await new Promise((resolve) => realSetImmediate(resolve));
}

class ManualClock {
	constructor() {
		this.nowMs = 0;
		this.timers = new Map();
		this.nextId = 1;
		this.now = () => this.nowMs;
		this.setTimeout = (callback, delayMs = 0, ...args) => {
			const id = this.nextId++;
			this.timers.set(id, { at: this.nowMs + Math.max(0, Number(delayMs) || 0), callback, args });
			return id;
		};
		this.clearTimeout = (id) => { this.timers.delete(id); };
	}

	async advance(ms) {
		const end = this.nowMs + ms;
		for (;;) {
			await settle();
			let dueId = null, due = null;
			for (const [id, timer] of this.timers) {
				if (timer.at <= end && (!due || timer.at < due.at)) { dueId = id; due = timer; }
			}
			if (!due) break;
			this.timers.delete(dueId);
			this.nowMs = Math.max(this.nowMs, due.at);
			due.callback(...due.args);
		}
		this.nowMs = end;
		await settle();
	}
}

// Fake netphysd nodes behind fake WebTransport and fetch. Every live node answers /owner from one shared
// lease table, the way every node reads the same FDB lease rows.
class FakeSpace {
	constructor() {
		this.clock = new ManualClock();
		this.nodes = [];
		this.lease = new Map();
		this.constructed = [];
		const space = this;
		this.WebTransport = class FakeWebTransport {
			constructor(url, options = {}) {
				space.constructed.push({ url, options });
				const node = space.nodes.find((candidate) => candidate.url === url);
				this.sent = [];
				let resolveReady, rejectReady, resolveClosed;
				this.ready = new Promise((resolve, reject) => { resolveReady = resolve; rejectReady = reject; });
				this.ready.catch(() => {});
				this.closed = new Promise((resolve) => { resolveClosed = resolve; });
				this.finishClosed = resolveClosed;
				this.datagrams = {
					readable: new ReadableStream({ start: (controller) => { this.controller = controller; } }),
					writable: new WritableStream({ write: (chunk) => { this.sent.push(new Uint8Array(chunk)); } }),
				};
				if (node && node.alive && !node.frozen) {
					node.sessions.push(this);
					queueMicrotask(() => resolveReady());
				} else {
					queueMicrotask(() => { rejectReady(new Error("unreachable")); this.close(); });
				}
			}
			deliver(bytes) { if (!this.isClosed) this.controller.enqueue(bytes); }
			close() {
				if (this.isClosed) return;
				this.isClosed = true;
				try { this.controller.close(); } catch (_error) { /* already closed */ }
				this.finishClosed({});
			}
		};
		this.fetch = (url, options = {}) => {
			const target = new URL(String(url));
			const node = this.nodes.find((candidate) => candidate.discoveryOrigin === target.origin);
			if (!node || !node.alive) return Promise.reject(new TypeError("fetch failed"));
			if (node.frozen) {
				return new Promise((_resolve, reject) => {
					options.signal?.addEventListener("abort", () => reject(new Error("aborted")));
				});
			}
			let body;
			if (target.pathname.endsWith("/owner")) {
				const zone = Number(target.searchParams.get("zone"));
				const owner = this.lease.get(zone);
				body = owner
					? { zone, owner: owner.id, epoch: owner.epoch ?? 1, endpoint: owner.endpoint }
					: { zone, owner: 0, epoch: 0, endpoint: "" };
			} else {
				body = { serverCertificateHashes: [{ algorithm: "sha-256", value: node.certHash }], hash: node.certHash };
			}
			return Promise.resolve({ ok: true, json: async () => body });
		};
		this.saved = {
			WebTransport: globalThis.WebTransport, fetch: globalThis.fetch,
			setTimeout: globalThis.setTimeout, clearTimeout: globalThis.clearTimeout,
		};
		Object.assign(globalThis, {
			WebTransport: this.WebTransport, fetch: this.fetch,
			setTimeout: this.clock.setTimeout, clearTimeout: this.clock.clearTimeout,
		});
		this.deps = {
			WebTransport: this.WebTransport, fetch: this.fetch, now: this.clock.now,
			setTimeout: this.clock.setTimeout, clearTimeout: this.clock.clearTimeout, random: () => 0,
		};
	}

	node(id, host, port, hashPort, scheme = "http:") {
		const node = {
			id, alive: true, frozen: false, certHash: `leaf${id}AAAAAAAA`,
			url: `https://${host}:${port}/zone`,
			discoveryOrigin: `${scheme}//${host}:${hashPort}`,
			discoveryUrl: `${scheme}//${host}:${hashPort}/cert-hash`,
			endpoint: `${host}:${port}:${hashPort}`,
			sessions: [],
			live() { return this.sessions.filter((session) => !session.isClosed); },
			deliver(bytes) { for (const session of this.live()) session.deliver(bytes); },
		};
		this.nodes.push(node);
		return node;
	}

	connectsTo(url) { return this.constructed.filter((entry) => entry.url === url).length; }
	restore() { Object.assign(globalThis, this.saved); }
}

async function withSpace(body) {
	const space = new FakeSpace();
	try { await body(space); } finally { space.restore(); }
}

function statePacket(zone, gid, xUm = 0n) {
	return encode({
		gid, posUm: [xUm, 0n, 0n], vel: [0, 0, 0], accel: [0, 0, 0], hlc: 1n,
		classOwner: Class.prop << 24, subIndex: zone, rot: [0, 0, 0], payload: new Uint8Array(0),
	});
}
function replyDatagram(outcome, gid) {
	return new Uint8Array([outcome, (gid >>> 24) & 255, (gid >>> 16) & 255, (gid >>> 8) & 255, gid & 255]);
}
// Written field by field here, independent of the codec under test, so this suite pins the wire.
function heartbeatDatagram({ node, zone, owner, epoch, tick, durableTick }) {
	const bytes = new Uint8Array(100);
	const view = new DataView(bytes.buffer);
	view.setUint32(4, zone, true);
	view.setBigUint64(8, BigInt(owner), true);
	view.setBigUint64(16, BigInt(epoch), true);
	view.setBigUint64(24, BigInt(tick), true);
	view.setBigUint64(32, BigInt(durableTick), true);
	view.setBigUint64(40, BigInt(tick), true);
	view.setUint32(48, ((128 << 24) | (node & 0xffffff)) >>> 0, true);
	view.setUint32(52, ((36 << 16) | 1) >>> 0, true);
	return bytes;
}
const GOLDEN_HEARTBEAT_HEX =
	"00000000621e000002000000000000000500000000000000e803000000000000e603000000000000e803000000000000" +
	"02000080010024000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";
const toHex = (bytes) => Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
const LAB_SEARCH = "?disc=http://127.0.0.1:7444,http://127.0.0.1:7454,http://127.0.0.1:7464";

// ── configuration ────────────────────────────────────────────────────────────────────────────────

test("default discovery is the Fly app over https, the same pair as main", async () => {
	const { configFromSearch, CONFIG } = await import("./config.mjs");
	const fly = [{ url: "https://cube-sandbox.fly.dev/zone", discoveryUrl: "https://cube-sandbox.fly.dev/cert-hash" }];
	assert.deepEqual(configFromSearch("").nodes, fly);
	assert.deepEqual(CONFIG.nodes, fly);
});

test("?disc takes a comma list; each node's WebTransport port is its discovery port minus 1", async () => {
	const { configFromSearch } = await import("./config.mjs");
	assert.deepEqual(configFromSearch(LAB_SEARCH).nodes, [
		{ url: "https://127.0.0.1:7443/zone", discoveryUrl: "http://127.0.0.1:7444/cert-hash" },
		{ url: "https://127.0.0.1:7453/zone", discoveryUrl: "http://127.0.0.1:7454/cert-hash" },
		{ url: "https://127.0.0.1:7463/zone", discoveryUrl: "http://127.0.0.1:7464/cert-hash" },
	]);
});

test("?gw pairs with ?disc by index and wins over the derived port", async () => {
	const { configFromSearch } = await import("./config.mjs");
	const config = configFromSearch("?disc=http://127.0.0.1:7444,http://127.0.0.1:7454/cert-hash&gw=https://127.0.0.1:9443/zone");
	assert.deepEqual(config.nodes, [
		{ url: "https://127.0.0.1:9443/zone", discoveryUrl: "http://127.0.0.1:7444/cert-hash" },
		{ url: "https://127.0.0.1:7453/zone", discoveryUrl: "http://127.0.0.1:7454/cert-hash" },
	]);
});

test("?player, ?keep_alive_ms and ?islands parse, and a player id is never 0", async () => {
	const { configFromSearch } = await import("./config.mjs");
	const config = configFromSearch("?player=101&keep_alive_ms=500&islands=7780,7777");
	assert.equal(config.player, 101);
	assert.equal(config.keepAliveMs, 500);
	assert.deepEqual(config.islands, [7780, 7777]);
	for (const search of ["", "?player=0", "?player=nope", "?player=16777216"]) {
		const player = configFromSearch(search).player;
		assert.ok(Number.isInteger(player) && player >= 1 && player <= 0xffffff, `player ${player} for "${search}"`);
	}
});

test("the 2×2 island layout is screen-only and follows ?islands order", async () => {
	const { islandLayout, ISLAND_SPACING_M } = await import("./island-layout.mjs");
	const half = ISLAND_SPACING_M / 2;
	const sorted = islandLayout([7780, 7777, 7779, 7778]);
	assert.deepEqual(sorted.get(7777), [-half, 0, -half]);
	assert.deepEqual(sorted.get(7778), [half, 0, -half]);
	assert.deepEqual(sorted.get(7779), [-half, 0, half]);
	assert.deepEqual(sorted.get(7780), [half, 0, half]);
	const ordered = islandLayout([7777, 7780], [7780, 7777]);
	assert.deepEqual(ordered.get(7780), [-half, 0, 0]);
	assert.deepEqual(ordered.get(7777), [half, 0, 0]);
});

// ── discovery ────────────────────────────────────────────────────────────────────────────────────

test("resolveOwner keeps the configured scheme, so loopback discovery stays http", () => withSpace(async (space) => {
	space.node(1, "127.0.0.1", 7443, 7444);
	space.lease.set(7778, space.node(2, "127.0.0.1", 7453, 7454));
	const { resolveOwner } = await import("./config.mjs");
	const owner = await resolveOwner({ route: true, discoveryUrl: "http://127.0.0.1:7444/cert-hash" }, 7778);
	assert.equal(owner?.url, "https://127.0.0.1:7453/zone");
	assert.equal(owner?.discoveryUrl, "http://127.0.0.1:7454/cert-hash");
}));

test("resolveOwner tries each live origin in turn", () => withSpace(async (space) => {
	const dead = space.node(1, "127.0.0.1", 7443, 7444);
	space.node(2, "127.0.0.1", 7453, 7454);
	space.lease.set(7779, space.node(3, "127.0.0.1", 7463, 7464));
	dead.alive = false;
	const { resolveOwner } = await import("./config.mjs");
	const owner = await resolveOwner(
		{ route: true, discoveryUrls: ["http://127.0.0.1:7444/cert-hash", "http://127.0.0.1:7454/cert-hash"] }, 7779);
	assert.equal(owner?.url, "https://127.0.0.1:7463/zone");
}));

test("an owner whose host serves no https discovery takes its pin from the discovery origin", () => withSpace(async (space) => {
	const fly = space.node(1, "cube-sandbox.fly.dev", 7443, 7444, "https:");
	fly.discoveryOrigin = "https://cube-sandbox.fly.dev";
	space.lease.set(7777, fly);
	const { NetphysClient } = await import("./transport.mjs");
	const client = new NetphysClient({
		url: "https://cube-sandbox.fly.dev/zone", discoveryUrl: "https://cube-sandbox.fly.dev/cert-hash",
		certHashB64Url: "", zone: 7777, route: true,
	}, {}, space.deps);
	client.connect();
	await space.clock.advance(50);
	const options = space.constructed.at(-1)?.options ?? {};
	assert.equal(options.serverCertificateHashes?.length, 1, "connected without the pin");
	await client.close();
}));

// ── the datagram router and the island heartbeat ─────────────────────────────────────────────────

test("the island heartbeat (command type 1) goes to onHeartbeat, never onState", async () => {
	const { routeDatagram } = await import("./transport.mjs");
	const seen = { state: 0, reply: 0, heartbeats: [] };
	const handlers = {
		onState: () => seen.state++, onReply: () => seen.reply++,
		onHeartbeat: (heartbeat) => seen.heartbeats.push(heartbeat),
	};
	routeDatagram(heartbeatDatagram({ node: 2, zone: 7778, owner: 2, epoch: 5, tick: 1000, durableTick: 998 }), handlers);
	assert.equal(seen.state, 0, "a heartbeat was ingested as a cube");
	assert.equal(seen.heartbeats.length, 1);
	const heartbeat = seen.heartbeats[0];
	assert.equal(heartbeat.zone, 7778);
	assert.equal(heartbeat.node, 2);
	assert.equal(heartbeat.owner, 2n);
	assert.equal(heartbeat.epoch, 5n);
	assert.equal(heartbeat.tick, 1000n);
	assert.equal(heartbeat.durableTick, 998n);
});

test("routeDatagram is strict: only 5 bytes is a reply and only 100 bytes is a packet", async () => {
	const { routeDatagram } = await import("./transport.mjs");
	const seen = { state: 0, reply: 0 };
	const handlers = { onState: () => seen.state++, onReply: () => seen.reply++, onHeartbeat: () => {} };
	for (const length of [0, 4, 6, 12, 99, 101, 160]) routeDatagram(new Uint8Array(length), handlers);
	assert.deepEqual(seen, { state: 0, reply: 0 });
	routeDatagram(replyDatagram(Outcome.COMMITTED, 3), handlers);
	routeDatagram(statePacket(7777, 3), handlers);
	assert.deepEqual(seen, { state: 1, reply: 1 });
});

test("the heartbeat codec matches the golden bytes the Lean spec pins", async () => {
	const packet = await import("./entity-packet.mjs");
	const fields = { node: 2, zone: 7778, owner: 2n, epoch: 5n, tick: 1000n, durableTick: 998n };
	assert.equal(toHex(packet.encodeHeartbeat(fields)), GOLDEN_HEARTBEAT_HEX);
	assert.deepEqual(packet.decodeHeartbeat(heartbeatDatagram(fields)), fields);
	assert.equal(packet.CommandType.heartbeat, 1);
});

// ── one node session: REDIRECT, close, the watchdog ──────────────────────────────────────────────

test("REDIRECT moves a standalone session to the owner with exactly one connect", () => withSpace(async (space) => {
	const first = space.node(1, "127.0.0.1", 7443, 7444);
	const owner = space.node(2, "127.0.0.1", 7453, 7454);
	const { NetphysClient } = await import("./transport.mjs");
	const client = new NetphysClient(
		{ url: first.url, discoveryUrl: first.discoveryUrl, certHashB64Url: "", zone: 7777, route: true }, {}, space.deps);
	client.connect();
	await space.clock.advance(50);
	assert.equal(space.connectsTo(first.url), 1);
	space.lease.set(7777, owner);
	first.deliver(replyDatagram(Outcome.REDIRECT, 5));
	await space.clock.advance(60000);
	assert.equal(space.connectsTo(owner.url), 1, "REDIRECT did not connect to the owner exactly once");
	assert.equal(space.constructed.length, 2);
	await client.close();
}));

test("a deliberate close never schedules a reconnect", () => withSpace(async (space) => {
	const node = space.node(1, "127.0.0.1", 7443, 7444);
	const { NetphysClient } = await import("./transport.mjs");
	const client = new NetphysClient({ url: node.url, discoveryUrl: node.discoveryUrl, certHashB64Url: "" }, {}, space.deps);
	client.connect();
	await space.clock.advance(50);
	await client.close();
	await space.clock.advance(60000);
	assert.equal(space.constructed.length, 1);
}));

async function watchdogScenario(space, fault) {
	const node = space.node(1, "127.0.0.1", 7443, 7444);
	const { NetphysClient } = await import("./transport.mjs");
	const client = new NetphysClient(
		{ url: node.url, discoveryUrl: node.discoveryUrl, certHashB64Url: "", keepAliveMs: 1000 }, {}, space.deps);
	client.connect();
	await space.clock.advance(50);
	node.deliver(statePacket(7777, 1));
	await space.clock.advance(10);
	fault(node);
	await space.clock.advance(900);
	const beforeBound = space.constructed.length;
	await space.clock.advance(3000);
	await client.close();
	return { beforeBound, after: space.constructed.length };
}

test("watchdog: silence plus dead discovery reconnects, never before the keep-alive bound", () => withSpace(async (space) => {
	const { beforeBound, after } = await watchdogScenario(space, (node) => { node.alive = false; });
	assert.equal(beforeBound, 1, "reconnected before the keep-alive bound");
	assert.ok(after >= 2, "a silent node with dead discovery was never reconnected");
}));

test("watchdog: a frozen node, whose discovery probe times out, is reconnected", () => withSpace(async (space) => {
	const { after } = await watchdogScenario(space, (node) => { node.frozen = true; });
	assert.ok(after >= 2, "a frozen node was never reconnected");
}));

test("watchdog: a quiet node that still answers discovery keeps its session", () => withSpace(async (space) => {
	const { after } = await watchdogScenario(space, () => {});
	assert.equal(after, 1, "a quiet but live node was reconnected");
}));

test("watchdog: a node that restarted with a new leaf is reconnected", () => withSpace(async (space) => {
	const { after } = await watchdogScenario(space, (node) => { node.certHash = "restartedAAAAAAA"; });
	assert.ok(after >= 2, "a restarted node was never reconnected");
}));

// ── the space: a session to every node, routing per island ───────────────────────────────────────

async function labSpace(space, handlers = {}) {
	const nodes = [
		space.node(1, "127.0.0.1", 7443, 7444),
		space.node(2, "127.0.0.1", 7453, 7454),
		space.node(3, "127.0.0.1", 7463, 7464),
	];
	const [a, b, c] = nodes;
	space.lease.set(7777, a).set(7778, a).set(7779, b).set(7780, c);
	const { configFromSearch } = await import("./config.mjs");
	const { Space } = await import("./space.mjs");
	const view = new Space({ ...configFromSearch(LAB_SEARCH), keepAliveMs: 1000 }, handlers, space.deps);
	view.start();
	await space.clock.advance(50);
	a.deliver(statePacket(7777, 1));
	a.deliver(statePacket(7778, 1));
	b.deliver(statePacket(7779, 1));
	c.deliver(statePacket(7780, 1));
	await space.clock.advance(10);
	return { view, a, b, c };
}
const requestsOn = (node) => node.sessions.flatMap((session) => session.sent).filter((bytes) => bytes.length === 13);
const zoneOfRequest = (bytes) => new DataView(bytes.buffer, bytes.byteOffset).getUint32(1, false);

test("a session to every node of the space draws every island", () => withSpace(async (space) => {
	const zones = new Set();
	const { view, a, b, c } = await labSpace(space, { onState: (packet) => zones.add(packet.subIndex) });
	assert.deepEqual([...zones].sort(), [7777, 7778, 7779, 7780]);
	assert.equal(view.ownerUrl(7777), a.url);
	assert.equal(view.ownerUrl(7779), b.url);
	assert.equal(view.ownerUrl(7780), c.url);
	assert.equal(space.constructed.length, 3);
	view.close();
}));

test("a request for a cube goes to its island's owner and nowhere else", () => withSpace(async (space) => {
	const { view, a, b, c } = await labSpace(space);
	assert.ok(await view.send(Op.GRAB, 7779, 3, 101));
	await space.clock.advance(5);
	assert.deepEqual(requestsOn(b).map(zoneOfRequest), [7779]);
	assert.equal(requestsOn(a).length + requestsOn(c).length, 0);
	view.close();
}));

test("REDIRECT routes to the owner's open session with no connect, or connects to a new owner once", () => withSpace(async (space) => {
	const replies = [];
	const { view, a, b, c } = await labSpace(space, { onReply: (reply) => replies.push(reply) });
	space.lease.set(7778, c);
	await view.send(Op.GRAB, 7778, 2, 101);
	a.deliver(replyDatagram(Outcome.REDIRECT, 2));
	await space.clock.advance(50);
	assert.equal(view.ownerUrl(7778), c.url);
	assert.equal(space.constructed.length, 3, "a REDIRECT to an open session reconnected");
	const outside = space.node(4, "127.0.0.1", 7473, 7474);
	space.lease.set(7779, outside);
	await view.send(Op.GRAB, 7779, 4, 101);
	b.deliver(replyDatagram(Outcome.REDIRECT, 4));
	b.deliver(replyDatagram(Outcome.REDIRECT, 4));
	await space.clock.advance(50);
	assert.equal(space.connectsTo(outside.url), 1, "a new owner was not connected exactly once");
	assert.equal(view.ownerUrl(7779), outside.url);
	assert.ok(replies.every((reply) => reply.outcome !== Outcome.REDIRECT), "the page saw a REDIRECT");
	view.close();
}));

test("per zone the highest heartbeat epoch holds the route", () => withSpace(async (space) => {
	const { view, a, c } = await labSpace(space);
	a.deliver(heartbeatDatagram({ node: 1, zone: 7777, owner: 1, epoch: 3, tick: 10, durableTick: 10 }));
	await space.clock.advance(5);
	c.deliver(heartbeatDatagram({ node: 3, zone: 7777, owner: 3, epoch: 4, tick: 11, durableTick: 11 }));
	await space.clock.advance(5);
	assert.equal(view.ownerUrl(7777), c.url);
	a.deliver(heartbeatDatagram({ node: 1, zone: 7777, owner: 1, epoch: 3, tick: 12, durableTick: 12 }));
	a.deliver(statePacket(7777, 1, 5000n));
	await space.clock.advance(5);
	assert.equal(view.ownerUrl(7777), c.url, "a lower epoch took the route back");
	view.close();
}));

test("no heartbeat, no gap: islands at rest on main never show an authority gap", () => withSpace(async (space) => {
	const { view } = await labSpace(space);
	await space.clock.advance(10000);
	assert.deepEqual(view.authorityGaps(), []);
	view.close();
}));

test("375 ms without a heartbeat is an authority gap, ended by the next owner's heartbeat", () => withSpace(async (space) => {
	const { view, b, c } = await labSpace(space);
	b.deliver(heartbeatDatagram({ node: 2, zone: 7779, owner: 2, epoch: 1, tick: 1, durableTick: 1 }));
	await space.clock.advance(300);
	assert.deepEqual(view.authorityGaps(), []);
	await space.clock.advance(100);
	assert.deepEqual(view.authorityGaps(), [7779]);
	c.deliver(heartbeatDatagram({ node: 3, zone: 7779, owner: 3, epoch: 2, tick: 30, durableTick: 30 }));
	await space.clock.advance(5);
	assert.deepEqual(view.authorityGaps(), []);
	assert.equal(view.ownerUrl(7779), c.url);
	view.close();
}));

test("a dead owner's islands move to the new owner over live origins, live sessions untouched", () => withSpace(async (space) => {
	const { view, a, b, c } = await labSpace(space);
	b.alive = false;
	space.lease.set(7779, c);
	await space.clock.advance(4000);
	assert.equal(view.ownerUrl(7779), c.url);
	assert.equal(space.connectsTo(a.url), 1, "a live session was reconnected");
	assert.equal(space.connectsTo(c.url), 1, "a live session was reconnected");
	assert.ok(await view.sendState(7779, 1, 101, [0n, 0n, 0n], [0, 0, 0], [0, 0, 0]));
	await space.clock.advance(5);
	const pushes = c.sessions.flatMap((session) => session.sent).filter((bytes) => bytes.length === 100);
	assert.equal(pushes.length, 1, "the held cube's stream did not follow its island to the new owner");
	view.close();
}));

await run();
