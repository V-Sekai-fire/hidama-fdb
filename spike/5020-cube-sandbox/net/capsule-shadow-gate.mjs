// Gates for capsule shadows (net/capsule-shadow.mjs). The occlusion cases run the module's own GLSL text,
// turned into JavaScript here, so they check what the GPU runs. The expected values come from the geometry
// of a sphere seen from a point inside a cone, not from the module's formula.
// Run: node net/capsule-shadow-gate.mjs

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { suite } from "./check.mjs";

const { test, run } = suite("capsule shadow gate");

// Loaded in each test, so a missing module fails every test by name.
const capsuleShadow = () => import("./capsule-shadow.mjs");

const clamp = (value, low, high) => Math.min(Math.max(value, low), high);
const BUILTINS = {
	abs: Math.abs, min: Math.min, max: Math.max, sqrt: Math.sqrt, cos: Math.cos, asin: Math.asin, acos: Math.acos, clamp,
	mix: (from, to, share) => from + (to - from) * share,
	smoothstep: (start, end, value) => { const share = clamp((value - start) / (end - start), 0, 1); return share * share * (3 - 2 * share); },
};
// The shader functions use only float scalars, so a float declaration is the only change JavaScript needs.
const translated = new Map();
async function shader() {
	const { CAPSULE_SHADOW_FUNCTIONS } = await capsuleShadow();
	if (translated.has(CAPSULE_SHADOW_FUNCTIONS)) return translated.get(CAPSULE_SHADOW_FUNCTIONS);
	const body = CAPSULE_SHADOW_FUNCTIONS.replace(/\/\/[^\n]*/g, "")
		.replace(/\bfloat\s+(\w+)\s*\(([^)]*)\)\s*\{/g, (_, name, parameters) => `function ${name}(${parameters.replace(/\bfloat\s+/g, "")}) {`)
		.replace(/\bfloat\s+(\w+)\s*=/g, "let $1 =");
	assert.doesNotMatch(body, /\b(float|int|vec[234]|uniform)\b/, "the shader functions stay in float scalars");
	const functions = new Function(...Object.keys(BUILTINS), `${body}\nreturn { capsuleShadowOcclusion, capsuleShadowVisibility, capsuleShadowReaches: typeof capsuleShadowReaches === "function" ? capsuleShadowReaches : null };`)(...Object.values(BUILTINS));
	translated.set(CAPSULE_SHADOW_FUNCTIONS, functions);
	return functions;
}
// A capsule from its two end centres and radii, as the module packs it.
const capsule = (key, [topX, topY, topZ], topRadius, [bottomX, bottomY, bottomZ], bottomRadius = topRadius) =>
	({ key, top: { x: topX, y: topY, z: topZ }, bottom: { x: bottomX, y: bottomY, z: bottomZ }, topRadius, bottomRadius });
async function occlusion([pointX, pointY, pointZ], [axisX, axisY, axisZ], halfAngle, shape) {
	const { capsuleShadowOcclusion } = await shader();
	return capsuleShadowOcclusion(pointX, pointY, pointZ, axisX, axisY, axisZ, halfAngle,
		shape.top.x, shape.top.y, shape.top.z, shape.topRadius, shape.bottom.x, shape.bottom.y, shape.bottom.z, shape.bottomRadius);
}
// The share of a cone of half-angle cone that a sphere of angular radius sphere covers on its axis: the
// ratio of the two solid angles.
const coveredOnAxis = (cone, sphere) => Math.min(1, (1 - Math.cos(sphere)) / (1 - Math.cos(cone)));
const UP = [0, 1, 0];
const UNTURNED = { x: 0, y: 0, z: 0, w: 1 };
const close = (actual, expected, label, tolerance = 1e-9) => assert.ok(Math.abs(actual - expected) <= tolerance, `${label}: ${actual} is not ${expected}`);

test("a box fits a capsule along its longest axis, as long as the box, with equal radii", async () => {
	const { fitCapsuleToBox, MINIMUM_MID_HEIGHT } = await capsuleShadow();
	const rod = fitCapsuleToBox({ key: "rod", position: { x: 1, y: 2, z: 3 }, rotation: UNTURNED, halfExtents: { x: 0.05, y: 0.3, z: 0.05 } });
	const radius = Math.sqrt(0.01 / Math.PI);
	close(rod.topRadius, radius, "top radius"); close(rod.bottomRadius, radius, "bottom radius");
	close(rod.midHeight + 2 * radius, 0.6, "end to end");
	close(rod.top.y - rod.bottom.y, rod.midHeight, "mid height along y");
	close(rod.top.x, 1, "top x"); close(rod.bottom.z, 3, "bottom z"); close((rod.top.y + rod.bottom.y) / 2, 2, "centred");
	const cube = fitCapsuleToBox({ key: "cube", position: { x: 0, y: 0, z: 0 }, rotation: UNTURNED, halfExtents: { x: 0.09, y: 0.09, z: 0.09 } });
	close(cube.topRadius, 0.18 / Math.sqrt(Math.PI), "a cube's radius gives its face's area");
	close(cube.midHeight, MINIMUM_MID_HEIGHT, "a cube keeps the least mid height");
});

test("a turned box turns its capsule with it", async () => {
	const { fitCapsuleToBox } = await capsuleShadow();
	const half = Math.PI / 4; // a turn of 90 degrees about z takes +Y to -X
	const rod = fitCapsuleToBox({ key: "rod", position: { x: 0, y: 1, z: 0 }, rotation: { x: 0, y: 0, z: Math.sin(half), w: Math.cos(half) }, halfExtents: { x: 0.05, y: 0.3, z: 0.05 } });
	assert.ok(rod.top.x < -0.2 && rod.bottom.x > 0.2, `top ${rod.top.x}, bottom ${rod.bottom.x}`);
	close(rod.top.y, 1, "level", 1e-6);
});

test("a capsule centred on the cone's axis covers the share its solid angle gives", async () => {
	const lying = capsule("lying", [0.05, 1, 0], 0.1, [-0.05, 1, 0]);
	close(await occlusion([0, 0, 0], UP, 0.3, lying), coveredOnAxis(0.3, Math.asin(0.1)), "smaller than the cone");
	const wide = capsule("wide", [0.05, 1, 0], 0.5, [-0.05, 1, 0]);
	close(await occlusion([0, 0, 0], UP, 0.2, wide), 1, "wider than the cone");
	const upright = capsule("upright", [0, 1.2, 0], 0.1, [0, 0.8, 0]);
	assert.ok(await occlusion([0, 0, 0], UP, 0.3, upright) > 0.1, "a capsule along the axis hides it too");
});

test("a capsule outside the cone hides nothing", async () => {
	const aside = capsule("aside", [2.05, 1, 0], 0.1, [1.95, 1, 0]);
	assert.equal(await occlusion([0, 0, 0], UP, 0.1, aside), 0);
	const below = capsule("below", [0.05, -1, 0], 0.1, [-0.05, -1, 0]);
	assert.equal(await occlusion([0, 0, 0], UP, 0.3, below), 0, "behind the receiver");
});

test("a tapered capsule hides more under its wide end than under its narrow end", async () => {
	const tapered = capsule("tapered", [0.4, 1, 0], 0.15, [-0.4, 1, 0], 0.03);
	const underTop = await occlusion([0.4, 0, 0], UP, 0.2, tapered), underBottom = await occlusion([-0.4, 0, 0], UP, 0.2, tapered);
	close(underTop, coveredOnAxis(0.2, Math.asin(0.15)), "under the top end, top_radius");
	close(underBottom, coveredOnAxis(0.2, Math.asin(0.03)), "under the bottom end, bottom_radius");
	const level = capsule("level", [0.4, 1, 0], 0.09, [-0.4, 1, 0], 0.09);
	assert.ok(underTop > await occlusion([0.4, 0, 0], UP, 0.2, level), "the taper widens the top end");
});

test("the direct cone points at the sun, against the way it shines", async () => {
	const { capsuleShadowLighting, SUN_SOURCE_ANGLE_DEGREES } = await capsuleShadow();
	const shining = { x: -0.5, y: -1, z: -0.4 }, length = Math.hypot(0.5, 1, 0.4);
	const { direct } = capsuleShadowLighting(shining, 1.05, 0.9);
	close(direct[0], 0.5 / length, "x"); close(direct[1], 1 / length, "y"); close(direct[2], 0.4 / length, "z");
	close(direct[3], (SUN_SOURCE_ANGLE_DEGREES * Math.PI) / 360, "half the source angle");
	// A caster one metre toward the sun hides it; the ground straight under the caster still sees it.
	const toward = [0.5 / length, 1 / length, 0.4 / length];
	const caster = capsule("caster", [toward[0] + 0.05, toward[1], toward[2]], 0.12, [toward[0] - 0.05, toward[1], toward[2]]);
	close(await occlusion([0, 0, 0], direct, direct[3], caster), 1, "on the line to the sun");
	assert.equal(await occlusion([toward[0], 0, toward[2]], direct, direct[3], caster), 0, "straight under the caster");
});

test("the penumbra widens with the gap between caster and receiver", async () => {
	const halfAngle = 0.07;
	// The ground from the edge of the full shadow to the edge of no shadow, for a ball at a height.
	async function penumbra(height) {
		const ball = capsule("ball", [0.0005, height, 0], 0.25, [-0.0005, height, 0]);
		let fullEnd = null, freeStart = null;
		for (let x = 0; x < 2; x += 0.0005) {
			const hidden = await occlusion([x, 0, 0], UP, halfAngle, ball);
			if (fullEnd === null && hidden < 0.999) fullEnd = x;
			if (hidden === 0) { freeStart = x; break; }
		}
		return freeStart - fullEnd;
	}
	// Seen from a point at x, the ball's centre is atan(x / height) off the axis and the ball spans
	// asin(radius / distance) around it. The cone first meets the ball where the two differ by the cone's
	// half-angle, and lies fully in it where they differ by minus that.
	function edge(height, sign) {
		const gap = (x) => Math.atan(x / height) - Math.asin(0.25 / Math.hypot(x, height)) - sign * halfAngle;
		let low = 0, high = 2;
		for (let step = 0; step < 60; step++) { const middle = (low + high) / 2; if (gap(middle) < 0) low = middle; else high = middle; }
		return low;
	}
	for (const height of [0.6, 1.8]) {
		const width = await penumbra(height), expected = edge(height, 1) - edge(height, -1);
		assert.ok(Math.abs(width - expected) < 0.05 * expected, `at ${height} m the penumbra is ${width} m, not ${expected} m`);
	}
	assert.ok(await penumbra(1.8) > 2 * await penumbra(0.6), "three times the gap, a wider penumbra");
});

test("the sky cone points straight up, whatever the sun does", async () => {
	const { capsuleShadowLighting, SKY_CONE_HALF_ANGLE_DEGREES } = await capsuleShadow();
	for (const shining of [{ x: -0.5, y: -1, z: -0.4 }, { x: 1, y: -0.2, z: 0 }]) {
		const { sky } = capsuleShadowLighting(shining, 1, 1);
		assert.deepEqual(sky.slice(0, 3), UP);
		close(sky[3], (SKY_CONE_HALF_ANGLE_DEGREES * Math.PI) / 180, "half-angle");
	}
	const { sky } = capsuleShadowLighting({ x: -0.5, y: -1, z: -0.4 }, 1, 1);
	const held = capsule("held", [0.05, 1, 0], 0.1, [-0.05, 1, 0]);
	close(await occlusion([0, 0, 0], sky, sky[3], held), coveredOnAxis(sky[3], Math.asin(0.1)), "straight under a held cube");
	assert.equal(await occlusion([1, 0, 0], sky, sky[3], held), 0, "a metre to the side");
});

test("a receiver inside or against a capsule gets a full, finite shadow", async () => {
	const resting = capsule("resting", [0.0005, 0.09, 0], 0.1, [-0.0005, 0.09, 0]);
	close(await occlusion([0, 0, 0], UP, 0.3, resting), 1, "ground under a resting cube");
	close(await occlusion([0, 0.09, 0], UP, 0.3, resting), 1, "at the centre");
	const point = capsule("point", [0, 1, 0], 0.1, [0, 1, 0]);
	close(await occlusion([0, 0, 0], UP, 0.3, point), coveredOnAxis(0.3, Math.asin(0.1)), "no mid height");
	for (const x of [0.1, 0.0999, 0.10001]) assert.ok(Number.isFinite(await occlusion([x, 0.09, 0], UP, 0.3, resting)), `finite at ${x}`);
});

test("visibility weighs the sun's shadow by the sun's light, and the sky's never below its floor", async () => {
	const { capsuleShadowVisibility } = await shader();
	close(capsuleShadowVisibility(0, 0, 1, 1.05, 0.9, 0.25), 1, "nothing hidden");
	close(capsuleShadowVisibility(1, 0, 1, 1.05, 0.9, 0.25), 0.9 / 1.95, "the sun hidden, facing it");
	close(capsuleShadowVisibility(1, 0, -0.5, 1.05, 0.9, 0.25), 1, "the sun hidden, facing away");
	close(capsuleShadowVisibility(0, 1, 1, 0, 0.9, 0.25), 0.25, "the sky hidden");
	close(capsuleShadowVisibility(0, 1, 1, 1, 1, 0.25), (1 + 0.25) / 2, "the sky hidden, the sun not");
});

test("a receiver gets the nearest capsules up to the cap, never its own", async () => {
	const { capsuleShadowUniforms, capsuleShadowLighting, CAPSULE_SHADOW_CAP } = await capsuleShadow();
	assert.equal(CAPSULE_SHADOW_CAP, 16);
	const lighting = capsuleShadowLighting({ x: 0, y: -1, z: 0 }, 1, 1);
	const row = Array.from({ length: 20 }, (_, index) => capsule(`c${index}`, [index + 0.05, 1, 0], 0.1, [index - 0.05, 1, 0.5], 0.05));
	const uniforms = capsuleShadowUniforms(row, { x: 0, y: 0, z: 0 }, "c0", lighting);
	assert.equal(uniforms.count, 16);
	assert.deepEqual(uniforms.keys, Array.from({ length: 16 }, (_, index) => `c${index + 1}`));
	assert.deepEqual(Array.from(uniforms.top.slice(0, 4)), [1.05, 1, 0, 0.1].map(Math.fround));
	assert.deepEqual(Array.from(uniforms.bottom.slice(0, 4)), [0.95, 1, 0.5, 0.05].map(Math.fround));
	assert.equal(uniforms.top.length, 64);
	assert.deepEqual(uniforms.direct, lighting.direct);
	assert.equal(capsuleShadowUniforms(row.slice(0, 1), { x: 0, y: 0, z: 0 }, "c0", lighting).count, 0, "a cube alone has no shadow on itself");
});

// The cost of a frame: how many capsules each ground pixel evaluates, over a fixed scene seen by the
// page's own camera. A capsule that the cone test rejects costs no evaluation; a shader without the cone
// test evaluates every capsule it gets.
const SCENE_CUBES = [
	...Array.from({ length: 16 }, (_, index) => ({ key: `rest${index}`, position: { x: (index % 4) * 0.4 - 0.6, y: 0.09, z: Math.floor(index / 4) * 0.4 - 0.6 } })),
	{ key: "held", position: { x: 0.2, y: 1.2, z: -0.1 } },
].map((cube) => ({ ...cube, rotation: UNTURNED, halfExtents: { x: 0.09, y: 0.09, z: 0.09 } }));
const PIXELS = { width: 100, height: 65 };
// The page's camera: alpha -pi/2.4, beta pi/2.9, radius 4.5 around (0, 0.9, 0), and the default 0.8 rad
// vertical field of view.
function groundPixels() {
	const alpha = -Math.PI / 2.4, beta = Math.PI / 2.9, radius = 4.5, target = [0, 0.9, 0];
	const eye = [target[0] + radius * Math.cos(alpha) * Math.sin(beta), target[1] + radius * Math.cos(beta), target[2] + radius * Math.sin(alpha) * Math.sin(beta)];
	const unit = (v) => { const length = Math.hypot(...v); return v.map((c) => c / length); };
	const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
	const forward = unit(target.map((c, i) => c - eye[i])), right = unit(cross([0, 1, 0], forward)), up = cross(forward, right);
	const spread = Math.tan(0.4), aspect = 1000 / 650, points = [];
	for (let row = 0; row < PIXELS.height; row++) for (let column = 0; column < PIXELS.width; column++) {
		const across = ((2 * (column + 0.5)) / PIXELS.width - 1) * spread * aspect, down = (1 - (2 * (row + 0.5)) / PIXELS.height) * spread;
		const ray = forward.map((c, i) => c + across * right[i] + down * up[i]);
		if (ray[1] >= 0) continue;
		const distance = -eye[1] / ray[1], point = eye.map((c, i) => c + distance * ray[i]);
		if (Math.abs(point[0]) <= 5 && Math.abs(point[2]) <= 5) points.push({ point, eye });
	}
	return points;
}
async function evaluationsPerGroundPixel() {
	const { fitCapsuleToBox, capsuleShadowLighting, capsuleShadowUniforms } = await capsuleShadow();
	const { capsuleShadowReaches } = await shader();
	const lighting = capsuleShadowLighting({ x: -0.5, y: -1, z: -0.4 }, 1.05, 0.9);
	const capsules = SCENE_CUBES.map(fitCapsuleToBox), pixels = groundPixels();
	let evaluations = 0;
	for (const { point, eye } of pixels) {
		const uniforms = capsuleShadowUniforms(capsules, { x: eye[0], y: eye[1], z: eye[2] }, undefined, lighting);
		for (let index = 0; index < uniforms.count; index++) {
			const top = uniforms.top.slice(4 * index, 4 * index + 4), bottom = uniforms.bottom.slice(4 * index, 4 * index + 4);
			for (const [axis, coneCos, coneSin] of [[uniforms.direct, uniforms.cones?.[0], uniforms.cones?.[1]], [uniforms.sky, uniforms.cones?.[2], uniforms.cones?.[3]]])
				evaluations += capsuleShadowReaches ? capsuleShadowReaches(...point, axis[0], axis[1], axis[2], coneCos, coneSin, ...top, ...bottom) : 1;
		}
	}
	return { pixels: pixels.length, perPixel: evaluations / pixels.length };
}
// Every ground pixel evaluated 16 capsules for each of two cones before the cone test.
const EVALUATIONS_PER_GROUND_PIXEL_BUDGET = 1;

test("a ground pixel evaluates at most one capsule cone on average", async () => {
	const { pixels, perPixel } = await evaluationsPerGroundPixel();
	assert.ok(pixels > 3000, `${pixels} ground pixels`);
	assert.ok(perPixel <= EVALUATIONS_PER_GROUND_PIXEL_BUDGET, `${perPixel.toFixed(2)} capsule evaluations per ground pixel, budget ${EVALUATIONS_PER_GROUND_PIXEL_BUDGET}`);
});

test("the cone test rejects only capsules that hide nothing", async () => {
	const { capsuleShadowReaches } = await shader();
	assert.ok(capsuleShadowReaches, "the shader has a cone test");
	let seed = 7, rejected = 0;
	const random = () => ((seed = (seed * 1103515245 + 12345) % 2147483648) / 2147483648);
	for (let sample = 0; sample < 20000; sample++) {
		const halfAngle = 0.02 + random() * 0.5, axis = [random() - 0.5, 0.3 + random(), random() - 0.5], length = Math.hypot(...axis);
		const unitAxis = axis.map((c) => c / length), point = [random() * 2 - 1, random() * 0.3, random() * 2 - 1];
		const centre = [random() * 2 - 1, random() * 1.5, random() * 2 - 1], lean = [random() - 0.5, random() - 0.5, random() - 0.5];
		const shape = capsule("s", centre.map((c, i) => c + lean[i] * 0.3), 0.02 + random() * 0.15, centre.map((c, i) => c - lean[i] * 0.3), 0.02 + random() * 0.15);
		const reaches = capsuleShadowReaches(...point, ...unitAxis, Math.cos(halfAngle), Math.sin(halfAngle),
			shape.top.x, shape.top.y, shape.top.z, shape.topRadius, shape.bottom.x, shape.bottom.y, shape.bottom.z, shape.bottomRadius);
		if (reaches > 0) continue;
		rejected++;
		const hidden = await occlusion(point, unitAxis, halfAngle, shape);
		assert.equal(hidden, 0, `rejected a capsule that hides ${hidden} at sample ${sample}`);
	}
	assert.ok(rejected > 10000, `${rejected} of 20000 rejected`);
});

test("the shader runs the cone test before each capsule's occlusion", async () => {
	const { CAPSULE_SHADOW_APPLY } = await capsuleShadow();
	assert.equal((CAPSULE_SHADOW_APPLY ?? "").match(/if \(capsuleShadowReaches\(/g)?.length, 2, "one test per cone");
	assert.equal((CAPSULE_SHADOW_APPLY ?? "").match(/capsuleShadowOcclusion\(/g)?.length, 2);
	const flat = (CAPSULE_SHADOW_APPLY ?? "").replace(/\s+/g, " ");
	assert.match(flat, /capsuleShadowDirect\.x, capsuleShadowDirect\.y, capsuleShadowDirect\.z, capsuleShadowCones\.x, capsuleShadowCones\.y, capsuleTop\.x/, "the direct cone's own cosine and sine");
	assert.match(flat, /capsuleShadowSky\.x, capsuleShadowSky\.y, capsuleShadowSky\.z, capsuleShadowCones\.z, capsuleShadowCones\.w, capsuleTop\.x/, "the sky cone's own cosine and sine");
});

const page = () => readFileSync(new URL("../index.html", import.meta.url), "utf8");

test("the page draws no shadow mesh under a cube", () => {
	assert.doesNotMatch(page(), /CreateDisc\(/, "a disc under a cube");
	assert.doesNotMatch(page(), /dropShadow/, "a drop shadow mesh");
});

test("the page shades the ground and the cubes with capsule shadows from its own lights", () => {
	assert.match(page(), /import \{[^}]*\bcapsuleShadowPlugin\b[^}]*\} from "\.\/net\/capsule-shadow\.mjs";/);
	assert.match(page(), /capsuleShadowPlugin\(BABYLON, gmat,/, "the ground receives");
	assert.match(page(), /capsuleShadowPlugin\(BABYLON, box\.material,/, "each cube receives");
	assert.match(page(), /capsuleShadowLighting\(sun\.direction, sun\.intensity, key\.intensity\)/, "the cones follow the page's lights");
});

await run();
