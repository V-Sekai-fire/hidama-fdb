// Gates for capsule shadows (net/capsule-shadow.mjs). The occlusion cases run the module's own GLSL text,
// turned into JavaScript here, so they check what the GPU runs. The expected values come from the geometry
// of a sphere seen from a point, not from the module's formulas.
// Run: node net/capsule-shadow-gate.mjs

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { suite } from "./check.mjs";

const { test, run } = suite("capsule shadow gate");

// Loaded in each test, so a missing module fails every test by name.
const capsuleShadow = () => import("./capsule-shadow.mjs");
const tableGenerator = () => import("./cone-occlusion-table-generator.mjs");

const clamp = (value, low, high) => Math.min(Math.max(value, low), high);
const BUILTINS = {
	abs: Math.abs, min: Math.min, max: Math.max, sqrt: Math.sqrt, cos: Math.cos, asin: Math.asin, acos: Math.acos, clamp,
	mix: (from, to, share) => from + (to - from) * share,
	smoothstep: (start, end, value) => { const share = clamp((value - start) / (end - start), 0, 1); return share * share * (3 - 2 * share); },
};
// The shader functions use only float scalars, so a float declaration is the only change JavaScript needs.
// The table lookup is the module's own mirror of the shader's bilinear read, on the page's cone slice.
const translated = new Map();
async function shader() {
	const { OCCLUDER_FUNCTIONS, sampleConeTable, capsuleShadowLighting } = await capsuleShadow();
	if (translated.has(OCCLUDER_FUNCTIONS)) return translated.get(OCCLUDER_FUNCTIONS);
	const body = OCCLUDER_FUNCTIONS.replace(/\/\/[^\n]*/g, "")
		.replace(/\bfloat\s+(\w+)\s*\(([^)]*)\)\s*\{/g, (_, name, parameters) => `function ${name}(${parameters.replace(/\bfloat\s+/g, "")}) {`)
		.replace(/\bfloat\s+(\w+)\s*=/g, "let $1 =");
	assert.doesNotMatch(body, /\b(float|int|vec[234]|uniform)\b/, "the shader functions stay in float scalars");
	const { slice } = capsuleShadowLighting({ x: 0, y: -1, z: 0 }, 1, 1);
	const occluderConeTable = (across, band) => sampleConeTable(across, band, slice);
	const functions = new Function(...Object.keys(BUILTINS), "occluderConeTable", `${body}\nreturn { occluderDirect, occluderAmbient, occluderVisibility };`)(...Object.values(BUILTINS), occluderConeTable);
	translated.set(OCCLUDER_FUNCTIONS, functions);
	return functions;
}
const UP = [0, 1, 0];
const UNTURNED = { x: 0, y: 0, z: 0, w: 1 };
const sphere = ([x, y, z], radius) => ({ key: "s", centre: { x, y, z }, radius, axis: { x: 0, y: 1, z: 0 }, scale: 1 });
const capsule = (key, [topX, topY, topZ], topRadius, [bottomX, bottomY, bottomZ], bottomRadius = topRadius) =>
	({ key, top: { x: topX, y: topY, z: topZ }, bottom: { x: bottomX, y: bottomY, z: bottomZ }, topRadius, bottomRadius });
async function direct([pointX, pointY, pointZ], [towardX, towardY, towardZ], cone, occluder) {
	const { occluderDirect } = await shader();
	const { centre, radius, axis, scale } = occluder;
	return occluderDirect(pointX, pointY, pointZ, towardX, towardY, towardZ, cone, centre.x, centre.y, centre.z, radius, axis.x, axis.y, axis.z, scale);
}
async function ambient([pointX, pointY, pointZ], [normalX, normalY, normalZ], occluder) {
	const { occluderAmbient } = await shader();
	const { AMBIENT_REACH_RADII } = await capsuleShadow();
	const { centre, radius, axis, scale } = occluder;
	return occluderAmbient(pointX, pointY, pointZ, normalX, normalY, normalZ, centre.x, centre.y, centre.z, radius, axis.x, axis.y, axis.z, scale, AMBIENT_REACH_RADII);
}
// What a set of occluders hides of one term: their visibilities multiply.
const hiddenBy = async (term, occluders) => { let left = 1; for (const occluder of occluders) left *= 1 - await term(occluder); return 1 - left; };
// The share of a cone of half-angle cone that a sphere of angular radius sphereAngle covers on its axis:
// the ratio of the two solid angles.
const coveredOnAxis = (cone, sphereAngle) => Math.min(1, (1 - Math.cos(sphereAngle)) / (1 - Math.cos(cone)));
const close = (actual, expected, label, tolerance = 1e-9) => assert.ok(Math.abs(actual - expected) <= tolerance, `${label}: ${actual} is not ${expected}`);
const pageCone = async () => (await capsuleShadow()).capsuleShadowLighting({ x: 0, y: -1, z: 0 }, 1, 1).direct[3];

test("a box fits a capsule along its longest axis, as long as the box, with equal radii", async () => {
	const { fitCapsuleToBox, MINIMUM_MID_HEIGHT } = await capsuleShadow();
	const rod = fitCapsuleToBox({ key: "rod", position: { x: 1, y: 2, z: 3 }, rotation: UNTURNED, halfExtents: { x: 0.05, y: 0.3, z: 0.05 } });
	const radius = Math.sqrt(0.01 / Math.PI);
	close(rod.topRadius, radius, "top radius"); close(rod.bottomRadius, radius, "bottom radius");
	close(rod.midHeight + 2 * radius, 0.6, "end to end");
	close(rod.top.y - rod.bottom.y, rod.midHeight, "mid height along y");
	const cube = fitCapsuleToBox({ key: "cube", position: { x: 0, y: 0, z: 0 }, rotation: UNTURNED, halfExtents: { x: 0.09, y: 0.09, z: 0.09 } });
	close(cube.topRadius, 0.18 / Math.sqrt(Math.PI), "a cube's radius gives its face's area");
	close(cube.midHeight, MINIMUM_MID_HEIGHT, "a cube keeps the least mid height");
	const half = Math.PI / 4; // a turn of 90 degrees about z takes +Y to -X
	const turned = fitCapsuleToBox({ key: "rod", position: { x: 0, y: 1, z: 0 }, rotation: { x: 0, y: 0, z: Math.sin(half), w: Math.cos(half) }, halfExtents: { x: 0.05, y: 0.3, z: 0.05 } });
	assert.ok(turned.top.x < -0.2 && turned.bottom.x > 0.2, `a turned box turns its capsule: top ${turned.top.x}, bottom ${turned.bottom.x}`);
});

test("an even capsule is one ellipsoid along its axis; a tapered one is spheres along the taper", async () => {
	const { occludersOfCapsule } = await capsuleShadow();
	const [even] = occludersOfCapsule(capsule("even", [0, 1.3, 0], 0.1, [0, 0.7, 0]));
	close(even.radius, 0.1, "radius across"); close(even.scale * even.radius, 0.4, "half its length along");
	close(even.centre.y, 1, "centre"); close(even.axis.y, 1, "axis");
	const tapered = occludersOfCapsule(capsule("tapered", [0.4, 1, 0], 0.15, [-0.4, 1, 0], 0.03));
	assert.ok(tapered.length >= 2 && tapered.every((occluder) => occluder.scale === 1), `${tapered.length} spheres`);
	close(tapered[0].centre.x, -0.4, "first at the bottom end"); close(tapered[0].radius, 0.03, "bottom_radius");
	close(tapered.at(-1).centre.x, 0.4, "last at the top end"); close(tapered.at(-1).radius, 0.15, "top_radius");
});

test("a sphere on the cone's axis covers the share its solid angle gives", async () => {
	const cone = await pageCone();
	close(await direct([0, 0, 0], UP, cone, sphere([0, 1, 0], 0.05)), coveredOnAxis(cone, Math.asin(0.05)), "smaller than the cone", 0.01);
	close(await direct([0, 0, 0], UP, cone, sphere([0, 1, 0], 0.3)), 1, "wider than the cone");
	close(await direct([0, 0.9, 0], UP, cone, sphere([0, 1, 0], 0.3)), 1, "a point inside the sphere");
});

test("a sphere outside the cone hides nothing", async () => {
	const cone = await pageCone();
	assert.equal(await direct([0, 0, 0], UP, cone, sphere([0.5, 1, 0], 0.1)), 0);
	assert.equal(await direct([0, 0, 0], UP, cone, sphere([0, -1, 0], 0.1)), 0, "behind the receiver");
});

test("a tapered capsule hides more under its wide end than under its narrow end", async () => {
	const { occludersOfCapsule } = await capsuleShadow();
	const cone = await pageCone(), occluders = occludersOfCapsule(capsule("tapered", [0.4, 1, 0], 0.15, [-0.4, 1, 0], 0.03));
	const underTop = await hiddenBy((occluder) => direct([0.4, 0, 0], UP, cone, occluder), occluders);
	const underBottom = await hiddenBy((occluder) => direct([-0.4, 0, 0], UP, cone, occluder), occluders);
	close(underTop, 1, "under the top end, top_radius covers the cone");
	assert.ok(underBottom < 0.5, `under the bottom end ${underBottom}`);
});

test("the direct cone points at the sun, against the way it shines", async () => {
	const { capsuleShadowLighting, SUN_SOURCE_ANGLE_DEGREES } = await capsuleShadow();
	const shining = { x: -0.5, y: -1, z: -0.4 }, length = Math.hypot(0.5, 1, 0.4);
	const lighting = capsuleShadowLighting(shining, 1.05, 0.9), toward = lighting.direct.slice(0, 3);
	close(toward[0], 0.5 / length, "x"); close(toward[1], 1 / length, "y"); close(toward[2], 0.4 / length, "z");
	close(lighting.direct[3], (SUN_SOURCE_ANGLE_DEGREES * Math.PI) / 360, "half the source angle");
	const caster = sphere(toward, 0.12);
	close(await direct([0, 0, 0], toward, lighting.direct[3], caster), 1, "on the line to the sun");
	assert.equal(await direct([toward[0], 0, toward[2]], toward, lighting.direct[3], caster), 0, "straight under the caster");
});

test("the penumbra widens with the gap between caster and receiver", async () => {
	const cone = await pageCone();
	async function penumbra(height) {
		const ball = sphere([0, height, 0], 0.25);
		let fullEnd = null, freeStart = null;
		for (let x = 0; x < 2; x += 0.0005) {
			const hidden = await direct([x, 0, 0], UP, cone, ball);
			if (fullEnd === null && hidden < 0.999) fullEnd = x;
			if (hidden === 0) { freeStart = x; break; }
		}
		return freeStart - fullEnd;
	}
	// Seen from a point at x, the ball's centre is atan(x / height) off the axis and the ball spans
	// asin(radius / distance) around it. The cone first meets the ball where the two differ by the cone's
	// half-angle, and lies fully in it where they differ by minus that.
	function edge(height, sign) {
		const gap = (x) => Math.atan(x / height) - Math.asin(0.25 / Math.hypot(x, height)) - sign * cone;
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

test("the ambient term is the cosine-weighted share of the hemisphere the sphere covers", async () => {
	// A sphere of angular radius a, at angle b from the normal and wholly above the horizon, covers
	// cos(b) sin(a)^2 of the cosine-weighted hemisphere.
	close(await ambient([0, 0, 0], UP, sphere([0, 0.15, 0], 0.1)), (0.1 / 0.15) ** 2, "on the normal");
	const slant = 0.15 / Math.SQRT2;
	close(await ambient([0, 0, 0], UP, sphere([slant, slant, 0], 0.1)), Math.SQRT1_2 * (0.1 / 0.15) ** 2, "45 degrees off the normal");
	assert.equal(await ambient([0, 0, 0], UP, sphere([0, -0.15, 0], 0.1)), 0, "below the horizon");
	assert.equal(await ambient([0, 0, 0], UP, sphere([0, 0.4, 0], 0.1)), 0, "at its reach");
	close(await ambient([0, 0, 0], UP, sphere([0, 0.05, 0], 0.1)), 1, "inside it");
});

test("an ellipsoid is tested as a sphere in its own squashed space", async () => {
	const cone = await pageCone(), ball = sphere([0, 1, 0], 0.1);
	for (const point of [[0, 0, 0], [0.05, 0, 0], [0.3, 0.2, 0]]) {
		close(await direct(point, UP, cone, { ...ball, axis: { x: 1, y: 0, z: 0 }, scale: 1 }), await direct(point, UP, cone, ball), "scale 1 is a sphere");
		close(await ambient(point, UP, { ...ball, axis: { x: 1, y: 0, z: 0 }, scale: 1 }), await ambient(point, UP, ball), "scale 1 is a sphere");
	}
	// Long along x: a point under its end is in its shadow, and not in the shadow of the sphere.
	const long = { ...ball, axis: { x: 1, y: 0, z: 0 }, scale: 4 };
	assert.equal(await direct([0.3, 0, 0], UP, cone, ball), 0);
	assert.ok(await direct([0.3, 0, 0], UP, cone, long) > 0.5, "under the end of the long ellipsoid");
	assert.equal(await direct([0, 0, 0.3], UP, cone, long), 0, "beside it, across its axis");
});

test("visibility weighs the sun's shadow by the sun's light, and the sky's never below its floor", async () => {
	const { occluderVisibility } = await shader();
	close(occluderVisibility(0, 0, 1, 1.05, 0.9, 0.25), 1, "nothing hidden");
	close(occluderVisibility(1, 0, 1, 1.05, 0.9, 0.25), 0.9 / 1.95, "the sun hidden, facing it");
	close(occluderVisibility(1, 0, -0.5, 1.05, 0.9, 0.25), 1, "the sun hidden, facing away");
	close(occluderVisibility(0, 1, 1, 0, 0.9, 0.25), 0.25, "the sky hidden");
});

test("the cone table is the generator's output, and meets the closed-form limits", async () => {
	const generator = await tableGenerator();
	const { CONE_OCCLUSION_TABLE } = await import("./cone-occlusion-table.mjs");
	assert.equal(generator.tableModule(generator.coneOcclusionTable()), readFileSync(new URL("./cone-occlusion-table.mjs", import.meta.url), "utf8"), "the generator writes the committed table");
	assert.equal(Buffer.from(CONE_OCCLUSION_TABLE, "base64").length, generator.WIDTH * generator.HEIGHT * generator.CONE_HALF_ANGLES_DEGREES.length);
	const { sampleConeTable, capsuleShadowLighting } = await capsuleShadow();
	const { slice } = capsuleShadowLighting({ x: 0, y: -1, z: 0 }, 1, 1);
	const cone = (generator.CONE_HALF_ANGLES_DEGREES[slice] * Math.PI) / 180;
	for (const column of [5, 20, 40, 63]) {
		const across = column / (generator.WIDTH - 1), sphereAngle = generator.sphereRadiusOfColumn(column);
		close(sampleConeTable(across, 0, slice), coveredOnAxis(cone, sphereAngle), `inside the band at column ${column}`, 0.5 / 255);
		close(sampleConeTable(across, 1, slice), 0, `past the band at column ${column}`);
		const { start, end } = generator.bandOf(cone, sphereAngle);
		close(sampleConeTable(across, 0.5, slice), generator.coveredShare(cone, sphereAngle, (start + end) / 2), `mid-band at column ${column}`, 0.01);
	}
	// Two small equal discs, each centre on the other's rim, overlap by (2 pi / 3 - sqrt(3) / 2) / pi.
	close(generator.coveredShare(cone, cone, cone), (2 * Math.PI / 3 - Math.sqrt(3) / 2) / Math.PI, "the quadrature", 0.01);
});

test("a cube's own occluders are skipped, and the occluders drawn are the nearest, up to the cap", async () => {
	const { packOccluders, OCCLUDER_CAP, TARGET_FRAGMENT } = await capsuleShadow();
	const row = Array.from({ length: 40 }, (_, index) => capsule(`c${index}`, [index + 0.0005, 0.09, 0], 0.1, [index - 0.0005, 0.09, 0]));
	const packed = packOccluders(row, { x: 0, y: 1, z: 0 });
	assert.equal(packed.count, OCCLUDER_CAP);
	assert.deepEqual([...packed.ranges.keys()], Array.from({ length: OCCLUDER_CAP }, (_, index) => `c${index}`));
	assert.deepEqual(packed.ranges.get("c3"), [3, 4]);
	assert.deepEqual(Array.from(packed.texels.slice(24, 32)), [3, 0.09, 0, 0.1, 1, 0, 0, 1.005].map(Math.fround), "row 3: sphere, then axis and scale");
	assert.match(TARGET_FRAGMENT, /if \(index >= ownOccluders\.x && index < ownOccluders\.y\) continue;/, "the target skips the drawn cube's own occluders");
});

// A fixed scene seen by the page's camera: 16 cubes at rest and one held at 1.2 m.
const SCENE_CUBES = [
	...Array.from({ length: 16 }, (_, index) => ({ key: `rest${index}`, position: { x: (index % 4) * 0.4 - 0.6, y: 0.09, z: Math.floor(index / 4) * 0.4 - 0.6 } })),
	{ key: "held", position: { x: 0.2, y: 1.2, z: -0.1 } },
].map((cube) => ({ ...cube, rotation: UNTURNED, halfExtents: { x: 0.09, y: 0.09, z: 0.09 } }));
const SCREEN = { width: 1000, height: 650 };
// The page's camera: alpha -pi/2.4, beta pi/2.9, radius 4.5 around (0, 0.9, 0), and the default 0.8 rad
// vertical field of view.
function pageView(aspect) {
	const alpha = -Math.PI / 2.4, beta = Math.PI / 2.9, radius = 4.5, target = [0, 0.9, 0];
	const eye = [target[0] + radius * Math.cos(alpha) * Math.sin(beta), target[1] + radius * Math.cos(beta), target[2] + radius * Math.sin(alpha) * Math.sin(beta)];
	const unit = (v) => { const length = Math.hypot(...v); return v.map((c) => c / length); };
	const cross = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
	const forward = unit(target.map((c, i) => c - eye[i])), right = unit(cross([0, 1, 0], forward)), up = cross(forward, right);
	const vector = ([x, y, z]) => ({ x, y, z });
	return { eye: vector(eye), forward: vector(forward), right: vector(right), up: vector(up), tanHalfWidth: Math.tan(0.4) * aspect, tanHalfHeight: Math.tan(0.4) };
}
async function sceneTiles() {
	const module = await capsuleShadow();
	const width = Math.ceil(SCREEN.width / module.TARGET_DIVISOR), height = Math.ceil(SCREEN.height / module.TARGET_DIVISOR);
	const view = pageView(width / height), lighting = module.capsuleShadowLighting({ x: -0.5, y: -1, z: -0.4 }, 1.05, 0.9);
	const packed = module.packOccluders(SCENE_CUBES.map(module.fitCapsuleToBox), view.eye);
	const receivers = SCENE_CUBES.map((cube) => ({ centre: cube.position, radius: 0.09 * Math.sqrt(3) }));
	const tiles = module.tileOccluderLists(view, width, height, receivers, packed.occluders, lighting);
	const listOf = (x, y) => {
		const at = 4 * module.LIST_TEXELS * (Math.floor(y / module.TILE_PIXELS) * tiles.tilesAcross + Math.floor(x / module.TILE_PIXELS));
		return Array.from(tiles.lists.slice(at + 1, at + 1 + tiles.lists[at]));
	};
	// The ground point a target pixel sees, or none.
	const groundAt = (x, y) => {
		const across = ((2 * (x + 0.5)) / width - 1) * view.tanHalfWidth, upward = ((2 * (y + 0.5)) / height - 1) * view.tanHalfHeight;
		const ray = ["x", "y", "z"].map((axis) => view.forward[axis] + across * view.right[axis] + upward * view.up[axis]);
		if (ray[1] >= 0) return null;
		const depth = -view.eye.y / ray[1];
		return [view.eye.x + depth * ray[0], 0, view.eye.z + depth * ray[2]];
	};
	return { module, width, height, view, lighting, packed, listOf, groundAt };
}

test("a tile's list holds every occluder that darkens its pixels", async () => {
	const { width, height, lighting, packed, listOf, groundAt, view, module } = await sceneTiles();
	const points = [];
	for (let y = 0; y < height; y += 3) for (let x = 0; x < width; x += 3) { const point = groundAt(x, y); if (point) points.push({ point, normal: UP, x, y }); }
	// The top of each cube, at the pixel it is drawn in.
	for (const cube of SCENE_CUBES) {
		const offset = ["x", "y", "z"].map((axis) => cube.position[axis] + (axis === "y" ? 0.09 : 0) - view.eye[axis]);
		const along = (vector) => offset[0] * vector.x + offset[1] * vector.y + offset[2] * vector.z;
		const depth = along(view.forward);
		const x = Math.floor(((along(view.right) / depth / view.tanHalfWidth + 1) / 2) * width), y = Math.floor(((along(view.up) / depth / view.tanHalfHeight + 1) / 2) * height);
		points.push({ point: [cube.position.x, 0.18 + cube.position.y - 0.09, cube.position.z], normal: UP, x, y });
	}
	let darkened = 0;
	for (const { point, normal, x, y } of points) {
		const listed = new Set(listOf(x, y));
		for (const [index, occluder] of packed.occluders.entries()) {
			if (listed.has(index)) continue;
			const shade = await direct(point, lighting.direct.slice(0, 3), lighting.direct[3], occluder) + await ambient(point, normal, occluder);
			assert.equal(shade, 0, `occluder ${index} darkens the point ${point.map((v) => v.toFixed(3))} at pixel ${x},${y} but is not in its tile`);
		}
		if (listed.size) darkened++;
	}
	assert.ok(darkened > 50, `${darkened} points have occluders`);
	assert.equal(module.OCCLUDER_CAP, 32);
});

// The cost of a frame: the occluders each pixel evaluates, over the fixed scene, per pixel of the full
// screen. A target of fewer pixels shares its work among the screen pixels it stands for.
const OCCLUDERS_PER_SCREEN_PIXEL_BUDGET = 0.25;
async function occludersPerScreenPixel() {
	const module = await capsuleShadow();
	if (!module.tileOccluderLists) {
		// A shader with no tiles evaluates, at every screen pixel, every capsule it gets.
		const lighting = module.capsuleShadowLighting({ x: -0.5, y: -1, z: -0.4 }, 1.05, 0.9);
		return module.capsuleShadowUniforms(SCENE_CUBES.map(module.fitCapsuleToBox), pageView(1).eye, undefined, lighting).count;
	}
	const { width, height, listOf, groundAt } = await sceneTiles();
	let pixels = 0, evaluations = 0;
	for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) if (groundAt(x, y)) { pixels++; evaluations += listOf(x, y).length; }
	return evaluations / pixels / module.TARGET_DIVISOR ** 2;
}

test("a screen pixel evaluates at most a quarter of an occluder on average", async () => {
	const cost = await occludersPerScreenPixel();
	assert.ok(cost <= OCCLUDERS_PER_SCREEN_PIXEL_BUDGET, `${cost.toFixed(3)} occluder evaluations per screen pixel, budget ${OCCLUDERS_PER_SCREEN_PIXEL_BUDGET}`);
});

const page = () => readFileSync(new URL("../index.html", import.meta.url), "utf8");

test("the page draws no shadow mesh under a cube", () => {
	assert.doesNotMatch(page(), /CreateDisc\(/, "a disc under a cube");
	assert.doesNotMatch(page(), /dropShadow/, "a drop shadow mesh");
});

test("the page shades the ground and the cubes with capsule shadows from its own lights", () => {
	assert.match(page(), /import \{[^}]*\bcapsuleShadowRenderer\b[^}]*\} from "\.\/net\/capsule-shadow\.mjs";/);
	assert.match(page(), /capsuleShadowRenderer\(BABYLON, scene, camera, \{ sun, sky: key, ground,/, "the ground receives, under the page's sun and sky");
	assert.match(page(), /capsuleShadows\.addReceiver\(box, cubeKey\);/, "each cube receives");
});

await run();
