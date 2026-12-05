// Gates for spreading overlapping islands apart on screen. The guest builds every island at the sim
// origin today, so the page can place each island at its own spot on screen, in zone order.
// Run: node net/island-spread-gate.mjs

import assert from "node:assert/strict";
import { suite } from "./check.mjs";

const { test, run } = suite("island spread");

test("every island the session receives gets its own spot: a 2×2 grid in zone order", async () => {
	const { islandSpread, ISLAND_SPACING_M } = await import("./island-spread.mjs");
	const half = ISLAND_SPACING_M / 2;
	const spread = islandSpread([7780, 7777, 7779, 7778]);
	assert.deepEqual(spread.get(7777), [-half, 0, -half]);
	assert.deepEqual(spread.get(7778), [half, 0, -half]);
	assert.deepEqual(spread.get(7779), [-half, 0, half]);
	assert.deepEqual(spread.get(7780), [half, 0, half]);
	assert.deepEqual(islandSpread([7777]).get(7777), [0, 0, 0], "one island keeps the view it has today");
});

test("?islands fixes the order and places islands not yet received", async () => {
	const { islandSpread, ISLAND_SPACING_M } = await import("./island-spread.mjs");
	const half = ISLAND_SPACING_M / 2;
	const spread = islandSpread([7777], [7780, 7777]);
	assert.deepEqual(spread.get(7780), [-half, 0, 0]);
	assert.deepEqual(spread.get(7777), [half, 0, 0]);
});

await run();
