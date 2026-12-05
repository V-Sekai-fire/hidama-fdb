// Gates for "no visible freeze": the predictive BVH ghost bound ported from PredictiveBvh (MIT,
// core/Formula.lean and core/Resources.lean), prediction through an authority gap, and corrections that
// blend within the bound. The planted control is a correction 1 µm over the bound, which must be
// reported as a snap.
// Run: node net/no-freeze.mjs

import assert from "node:assert/strict";
import { suite } from "./check.mjs";
import { Class } from "./entity-packet.mjs";
import { SandboxState } from "./reconcile.mjs";

const { test, run } = suite("no freeze");
const TICK_MS = 1000 / 64;

function sample(zone, gid, xUm, yUm = 0n, hlc = 1n) {
	return {
		gid, posUm: [BigInt(xUm), BigInt(yUm), 0n], vel: [0, 0, 0], accel: [0, 0, 0], hlc,
		classOwner: Class.prop << 24, subIndex: zone, rot: [0, 0, 0], angVel: [0, 0, 0], payload: new Uint8Array(0),
	};
}

// ── the ported formulas, against the Lean vectors ─────────────────────────────────────────────────

test("ghostBound is the Lean expansion v·δ + A_half·δ² in integer µm", async () => {
	const { ghostBound } = await import("./ghost-bound.mjs");
	assert.equal(ghostBound(175, 1750, 20), 703500n);
	assert.equal(ghostBound(175, 1750, 20) - ghostBound(175, 0, 20), 1750n * 20n * 20n); // c2_gap_delta20
	assert.equal(ghostBound(500000, 0, 20), 10000000n); // g11_ghostUm: vMaxPhysical at 20 Hz, δ = 20
	assert.equal(ghostBound(0, 0, 0), 0n);
	assert.equal(ghostBound(3n, 2n, 4n), 44n);
});

test("perNeighborLatencyTicks is ⌈rtt·Hz/1000⌉ + 1, floored at latencyTicksFloor", async () => {
	const { latencyTicksFloor, perNeighborLatencyTicks } = await import("./ghost-bound.mjs");
	assert.equal(latencyTicksFloor(20), 2);
	assert.equal(perNeighborLatencyTicks(0, 20), latencyTicksFloor(20)); // per_neighbor_localhost
	assert.equal(latencyTicksFloor(64), 6);
	assert.equal(perNeighborLatencyTicks(0, 64), 6);
	assert.equal(perNeighborLatencyTicks(100, 64), 8);
	assert.equal(perNeighborLatencyTicks(200, 20), 5);
});

test("A_half is ⌈½·a/Hz²⌉: free fall at 64 Hz is 1198 µm/tick²", async () => {
	const { aHalfOf, CUBE_A_HALF_UM_PER_TICK2 } = await import("./ghost-bound.mjs");
	assert.equal(aHalfOf(1400000, 20), 1750); // aHalfMinForearm
	assert.equal(aHalfOf(9810000, 64), 1198);
	assert.equal(CUBE_A_HALF_UM_PER_TICK2, 1198);
});

test("δ_fail defaults to perNeighborLatencyTicks(0) at 64 Hz, and ?delta_fail_ticks overrides it", async () => {
	const { DEFAULT_DELTA_FAIL_TICKS, perNeighborLatencyTicks, TICK_HZ } = await import("./ghost-bound.mjs");
	const { configFromSearch } = await import("./config.mjs");
	assert.equal(TICK_HZ, 64);
	assert.equal(DEFAULT_DELTA_FAIL_TICKS, perNeighborLatencyTicks(0, TICK_HZ));
	assert.equal(configFromSearch("").deltaFailTicks, DEFAULT_DELTA_FAIL_TICKS);
	assert.equal(configFromSearch("?delta_fail_ticks=12").deltaFailTicks, 12);
});

// ── prediction through a gap, from positions alone (main's wire velocity is always 0) ────────────

function movingBody(stepUm, ticks = 3) {
	const feed = new SandboxState();
	for (let tick = 0; tick < ticks; tick++) feed.ingest(sample(7777, 1, tick * stepUm), tick * TICK_MS);
	return feed;
}

test("a body whose wire velocity is 0 is carried forward by its sampled positions", () => {
	const feed = movingBody(10000);
	const ahead = feed.get(7777, 1).predict(4).posM[0];
	assert.ok(Math.abs(ahead - 0.06) < 0.002, `predicted x ${ahead} m, expected about 0.06 m`);
});

test("a duplicate snapshot in the same tick leaves the derived velocity alone", () => {
	const feed = movingBody(10000);
	feed.ingest(sample(7777, 1, 20000), 2 * TICK_MS + 1);
	const ahead = feed.get(7777, 1).predict(4).posM[0];
	assert.ok(Math.abs(ahead - 0.06) < 0.002, `predicted x ${ahead} m after a duplicate, expected about 0.06 m`);
});

test("a sample after a silence carries no velocity, so a settled body does not drift", () => {
	const feed = new SandboxState();
	feed.ingest(sample(7777, 1, 0), 0);
	feed.ingest(sample(7777, 1, 500000), 40 * TICK_MS);
	const ahead = feed.get(7777, 1).predict(6).posM[0];
	assert.ok(Math.abs(ahead - 0.5) < 1e-9, `a settled body drifted to ${ahead} m`);
});

test("through a gap the prediction runs to δ_fail and then holds instead of running away", async () => {
	const { DEFAULT_DELTA_FAIL_TICKS } = await import("./ghost-bound.mjs");
	const { SampleClock } = await import("./sample-clock.mjs");
	const feed = movingBody(10000);
	const clock = new SampleClock();
	clock.record(7777, 1, 2 * TICK_MS);
	const lagAt = (ms) => clock.lagTicks(7777, 1, ms, TICK_MS, DEFAULT_DELTA_FAIL_TICKS);
	const track = feed.get(7777, 1);
	const atDeltaFail = track.predict(lagAt(2 * TICK_MS + DEFAULT_DELTA_FAIL_TICKS * TICK_MS)).posM[0];
	const muchLater = track.predict(lagAt(2 * TICK_MS + 600 * TICK_MS)).posM[0];
	assert.ok(atDeltaFail > 0.02 + 0.009 * DEFAULT_DELTA_FAIL_TICKS, `the body stopped at ${atDeltaFail} m inside δ_fail`);
	assert.equal(muchLater, atDeltaFail);
});

// ── corrections: blend within the bound, report anything over it ─────────────────────────────────

test("a correction at the ghost bound blends; the planted 1 µm over it is reported as a snap", async () => {
	const { ghostBound, CUBE_A_HALF_UM_PER_TICK2 } = await import("./ghost-bound.mjs");
	const { FreezeMeter, Correction } = await import("./blend.mjs");
	const meter = new FreezeMeter();
	const bound = Number(ghostBound(1000, CUBE_A_HALF_UM_PER_TICK2, 6));
	const options = { aHalf: CUBE_A_HALF_UM_PER_TICK2, deltaTicks: 6 };
	assert.equal(meter.classify(7777, [0, -bound, 0], [0, 1000, 0], options), Correction.blend);
	assert.equal(meter.classify(7777, [0, bound + 1, 0], [0, 1000, 0], options), Correction.snap);
	const island = meter.report()[7777];
	assert.equal(island.blends, 1);
	assert.equal(island.snaps, 1, "the over-bound control was not reported as a snap");
	assert.equal(island.maxErrorUm, bound + 1);
	assert.equal(island.boundAtMaxUm, bound);
});

test("an hlc restart (RESET) is a reset, not a failover snap", async () => {
	const { FreezeMeter, Correction } = await import("./blend.mjs");
	const meter = new FreezeMeter();
	const kind = meter.classify(7778, [3000000, 0, 0], [0, 0, 0], { aHalf: 1198, deltaTicks: 6, reset: true });
	assert.equal(kind, Correction.snap);
	assert.deepEqual([meter.report()[7778].snaps, meter.report()[7778].resets], [0, 1]);
});

test("a blend starts where the body was drawn and fades out within the blend time", async () => {
	const { BodyBlend, CORRECTION_BLEND_MS } = await import("./blend.mjs");
	const blend = new BodyBlend();
	blend.start([0.05, 0, -0.02], 1000);
	assert.deepEqual(blend.offsetAt(1000), [0.05, 0, -0.02]);
	let previous = Infinity;
	for (let ms = 0; ms <= CORRECTION_BLEND_MS; ms += CORRECTION_BLEND_MS / 10) {
		const offset = Math.abs(blend.offsetAt(1000 + ms)[0]);
		assert.ok(offset <= previous, "the blend moved away from the authority");
		previous = offset;
	}
	assert.deepEqual(blend.offsetAt(1000 + CORRECTION_BLEND_MS).map(Math.abs), [0, 0, 0]);
});

test("free fall through a δ_fail gap needs a correction within the bound, so it blends", async () => {
	const { DEFAULT_DELTA_FAIL_TICKS, CUBE_A_HALF_UM_PER_TICK2 } = await import("./ghost-bound.mjs");
	const { FreezeMeter, Correction } = await import("./blend.mjs");
	const gravityUmPerTick2 = 9810000 / (64 * 64);
	const feed = new SandboxState();
	let heightUm = 3000000, speedUmPerTick = 0;
	const fall = () => { speedUmPerTick -= gravityUmPerTick2; heightUm += speedUmPerTick; };
	for (let tick = 0; tick < 4; tick++) {
		fall();
		feed.ingest(sample(7777, 1, 0n, BigInt(Math.round(heightUm))), tick * TICK_MS);
	}
	const lastSpeed = Math.abs(feed.get(7777, 1).velocityUmPerTick()[1]);
	const predictedM = feed.get(7777, 1).predict(DEFAULT_DELTA_FAIL_TICKS).posM[1];
	for (let tick = 0; tick < DEFAULT_DELTA_FAIL_TICKS; tick++) fall();
	const errorUm = Math.round(predictedM * 1e6 - heightUm);
	const kind = new FreezeMeter().classify(7777, [0, errorUm, 0], [0, lastSpeed, 0],
		{ aHalf: CUBE_A_HALF_UM_PER_TICK2, deltaTicks: DEFAULT_DELTA_FAIL_TICKS });
	assert.equal(kind, Correction.blend, `a free-fall gap needed ${errorUm} µm`);
});

await run();
