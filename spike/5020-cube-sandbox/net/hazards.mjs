// Regression tests for the five client hazards of issue #116 (Step 4). Each test is the shortest
// concrete sequence of datagrams or replies that broke the client. Every test runs, so one red test
// does not hide the others; the process exits non-zero if any failed.
// Run: node net/hazards.mjs

import assert from "node:assert/strict";
import { Op, Outcome, Class } from "./entity-packet.mjs";
import { SandboxState } from "./reconcile.mjs";
import { SampleClock } from "./sample-clock.mjs";
import { GrabSession } from "./grab-session.mjs";

const failures = [];
function test(name, body) {
	try { body(); console.log("  ok:", name); }
	catch (e) { failures.push(name); console.log("  FAIL:", name, "\n       ", String(e.message).split("\n")[0]); }
}

const packet = (zone, gid, owner, hlc, posX = 0n) => ({
	gid, posUm: [posX, 0n, 0n], vel: [0, 0, 0], accel: [0, 0, 0], hlc: BigInt(hlc),
	classOwner: (Class.prop << 24) | (owner & 0xffffff), subIndex: zone, rot: [0, 0, 0], angVel: [0, 0, 0],
	payload: new Uint8Array(0),
});

// A manual clock: timers fire only when the test advances time, in deadline order.
function fakeClock() {
	const clock = { now: 0, timers: new Map(), nextId: 1 };
	clock.setTimer = (fn, ms) => { const id = clock.nextId++; clock.timers.set(id, { at: clock.now + ms, fn }); return id; };
	clock.clearTimer = (id) => { clock.timers.delete(id); };
	clock.advance = (ms) => {
		const end = clock.now + ms;
		for (;;) {
			const due = [...clock.timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
			if (!due) break;
			clock.timers.delete(due[0]); clock.now = due[1].at; due[1].fn();
		}
		clock.now = end;
	};
	return clock;
}

function makeSession(clock) {
	const sent = [], reverted = [];
	const session = new GrabSession({
		player: 0xa1, send: (op, gid) => sent.push([op, gid]), onRevert: (gid, reason) => reverted.push([gid, reason]),
		replyTimeoutMs: 1500, now: () => clock.now, setTimer: clock.setTimer, clearTimer: clock.clearTimer,
	});
	return { session, sent, reverted };
}
const countOf = (sent, op) => sent.filter(([o]) => o === op).length;

// Hazard 1: a reordered datagram older than the newest accepted one must not overwrite it.
test("stale datagram: older hlc after newer is dropped", () => {
	const feed = new SandboxState();
	feed.ingest(packet(7777, 1, 101, 10, 100n));
	feed.ingest(packet(7777, 1, 202, 5, 50n)); // sent earlier, arrived later
	const track = feed.get(7777, 1);
	assert.equal(track.hlc, 10n);
	assert.equal(track.ownerId, 101);
	assert.equal(track.posUm[0], 100n);
});

// The ordering must not wedge a cube if the authority's clock restarts (a world reset).
test("clock restart: a run of older hlc is accepted as a new epoch, not frozen out", () => {
	const feed = new SandboxState();
	feed.ingest(packet(7777, 1, 101, 1000000, 100n));
	for (let hlc = 0; hlc < 12; hlc++) feed.ingest(packet(7777, 1, 101, hlc, BigInt(hlc)));
	assert.equal(feed.get(7777, 1).hlc, 11n);
});

// Hazard 2: replies carry no request id. A DENIED that answers an abandoned GRAB must not revert the newer one.
test("late DENIED for a timed-out GRAB does not revert the newer GRAB", () => {
	const clock = fakeClock(), { session } = makeSession(clock);
	session.grab(5);
	clock.advance(1500); // no reply: the watchdog lets go
	assert.equal(session.isHeld(5), false);
	session.grab(5);
	session.onReply({ outcome: Outcome.DENIED, gid: 5 }); // the first GRAB's reply, finally
	assert.equal(session.isHeld(5), true);
});

test("stray DENIED after a COMMITTED GRAB does not revert it", () => {
	const clock = fakeClock(), { session } = makeSession(clock);
	session.grab(5);
	session.onReply({ outcome: Outcome.COMMITTED, gid: 5 });
	session.onReply({ outcome: Outcome.DENIED, gid: 5 });
	assert.equal(session.isHeld(5), true);
});

// Hazard 3: RELEASE has no ack datagram of its own; any reply to it (COMMITTED, or DENIED because the
// hold is already gone) is the ack, and until one arrives the RELEASE is sent again.
test("lost RELEASE is sent again until a reply arrives", () => {
	const clock = fakeClock(), { session, sent } = makeSession(clock);
	session.grab(5);
	session.onReply({ outcome: Outcome.COMMITTED, gid: 5 });
	session.release(5, true); // this datagram is lost
	clock.advance(1500); session.tick(clock.now);
	assert.equal(countOf(sent, Op.RELEASE), 2);
	session.onReply({ outcome: Outcome.DENIED, gid: 5 }); // the first copy had landed; the second finds no hold
	clock.advance(10000); session.tick(clock.now);
	assert.equal(countOf(sent, Op.RELEASE), 2);
});

test("a new GRAB cancels the pending RELEASE resend", () => {
	const clock = fakeClock(), { session, sent } = makeSession(clock);
	session.grab(5);
	session.onReply({ outcome: Outcome.COMMITTED, gid: 5 });
	session.release(5, true);
	session.grab(5);
	clock.advance(1500); session.tick(clock.now);
	assert.equal(countOf(sent, Op.RELEASE), 1);
});

// Hazard 4: the same gid on two islands must keep separate sample times.
test("sample clock keeps two islands' gid-1 cubes apart", () => {
	const sampleClock = new SampleClock();
	sampleClock.record(7777, 1, 0);
	sampleClock.record(7778, 1, 1000);
	assert.equal(sampleClock.lagTicks(7777, 1, 1000, 100, 20), 10);
	assert.equal(sampleClock.lagTicks(7778, 1, 1000, 100, 20), 0);
});

if (failures.length) { console.log(`\n${failures.length} FAILED:\n  - ${failures.join("\n  - ")}`); process.exit(1); }
console.log("\nALL HAZARD TESTS PASSED");
