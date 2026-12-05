// Gates for the drop preview (net/drop-preview.mjs), the blob shadow the page draws under each held cube.
// The shadow lies where a ray from the held cube's centre, straight down, first meets the ground or a face
// of another cube. Each other cube is a box turned by its own rotation, and the held cube is never its own
// surface. Positions and rotations are as the page draws them: metres, Y up.
// Run: node net/drop-preview-gate.mjs

import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { suite } from "./check.mjs";

const { test, run } = suite("drop preview gate");

// Loaded in each test, so a missing module fails every test by name.
const dropPreview = () => import("./drop-preview.mjs");

const HALF = 0.09; // the page's cubes are 0.18 m
const TOLERANCE = 1e-9;
const UP = { x: 0, y: 1, z: 0 };
const UNTURNED = { x: 0, y: 0, z: 0, w: 1 };
// A turn about the x or y axis, as a Babylon quaternion: a turn about x takes +Y toward +Z.
function turned(axis, degrees) {
	const half = (degrees * Math.PI) / 360;
	return { x: axis === "x" ? Math.sin(half) : 0, y: axis === "y" ? Math.sin(half) : 0, z: 0, w: Math.cos(half) };
}
const cube = (key, [x, y, z], rotation = UNTURNED) => ({ key, position: { x, y, z }, rotation, halfExtents: { x: HALF, y: HALF, z: HALF } });

// As the page calls it: the held cube is one of the cubes drawn.
async function dropOf(held, others = [], groundHeight = 0) {
	const { dropPoint } = await dropPreview();
	return dropPoint(held, [held, ...others], groundHeight);
}
function assertNear(actual, expected, what) {
	for (const axis of ["x", "y", "z"]) {
		assert.ok(Math.abs(actual[axis] - expected[axis]) <= TOLERANCE, `${what}: ${axis} is ${actual[axis]}, not ${expected[axis]}`);
	}
}
function assertLanding(landing, point, normal) {
	assert.ok(landing, `nothing is below; the drop should land at ${JSON.stringify(point)}`);
	assertNear(landing.point, point, "the drop point");
	assertNear(landing.normal, normal, "the surface normal");
}

test("a cube above bare ground drops straight down onto it, at the ground's height", async () => {
	for (const groundHeight of [0, 0.5]) {
		const landing = await dropOf(cube("held", [0.3, 1.2, -0.4]), [], groundHeight);
		assertLanding(landing, { x: 0.3, y: groundHeight, z: -0.4 }, UP);
		assert.ok(Math.abs(landing.distance - (1.2 - groundHeight)) <= TOLERANCE, `the drop is ${landing.distance} m`);
	}
});

test("a cube under the ground has nothing below it", async () => {
	assert.equal(await dropOf(cube("held", [0.3, -0.2, -0.4])), null);
});

test("a cube above a resting cube drops onto its top face, and onto the nearest cube of a stack", async () => {
	const resting = cube("resting", [0.3, HALF, -0.4]), stacked = cube("stacked", [0.3, 3 * HALF, -0.4]);
	assertLanding(await dropOf(cube("held", [0.35, 0.8, -0.36]), [resting]), { x: 0.35, y: 2 * HALF, z: -0.36 }, UP);
	for (const others of [[resting, stacked], [stacked, resting]]) {
		assertLanding(await dropOf(cube("held", [0.35, 0.8, -0.36]), others), { x: 0.35, y: 4 * HALF, z: -0.36 }, UP);
	}
});

test("a cube above a cube turned 45 degrees about Y drops onto its top face only where the turned cube is below", async () => {
	const turnedCube = cube("turned", [0, HALF, 0], turned("y", 45));
	// On the x axis, between HALF and HALF * sqrt(2): below the turned cube's corner, past an unturned cube's side.
	assertLanding(await dropOf(cube("held", [0.12, 1, 0]), [turnedCube]), { x: 0.12, y: 2 * HALF, z: 0 }, UP);
	// Inside an unturned cube's corner, outside the turned cube.
	assertLanding(await dropOf(cube("held", [0.08, 1, 0.08]), [turnedCube]), { x: 0.08, y: 0, z: 0.08 }, UP);
});

test("a cube above a cube tipped 45 degrees about X drops onto its top edge, or a face beside it, at the analytic height", async () => {
	const centreHeight = HALF * Math.SQRT2; // the tipped cube stands on its lower edge
	const tipped = cube("tipped", [0, centreHeight, 0], turned("x", 45));
	const edgeHeight = centreHeight + HALF * Math.SQRT2;
	const onEdge = await dropOf(cube("held", [0.05, 1, 0]), [tipped]);
	assert.ok(onEdge, "nothing is below the edge");
	assertNear(onEdge.point, { x: 0.05, y: edgeHeight, z: 0 }, "the drop point on the edge");
	const { x, y, z } = onEdge.normal;
	assert.ok(Math.abs(x) <= TOLERANCE && Math.abs(y - Math.SQRT1_2) <= TOLERANCE && Math.abs(Math.abs(z) - Math.SQRT1_2) <= TOLERANCE,
		`the normal ${JSON.stringify(onEdge.normal)} is not the normal of a face beside the edge`);
	// Each face beside the edge slopes at 45 degrees, so the height falls by the offset from the edge.
	for (const offset of [0.04, -0.04]) {
		assertLanding(await dropOf(cube("held", [0.05, 1, offset]), [tipped]),
			{ x: 0.05, y: edgeHeight - Math.abs(offset), z: offset }, { x: 0, y: Math.SQRT1_2, z: Math.sign(offset) * Math.SQRT1_2 });
	}
});

test("a cube above a cube tipped 30 degrees about X drops onto the plane of its top face, so the direction of the turn counts", async () => {
	const angle = Math.PI / 6, centre = { x: 0, y: 0.2, z: 0 }, offset = 0.03;
	const tipped = cube("tipped", [centre.x, centre.y, centre.z], turned("x", 30));
	// The top face is the plane at HALF from the centre along its normal, +Y turned 30 degrees toward +Z.
	const normal = { x: 0, y: Math.cos(angle), z: Math.sin(angle) };
	const height = centre.y + (HALF - (offset - centre.z) * normal.z) / normal.y;
	assertLanding(await dropOf(cube("held", [0.02, 1, offset]), [tipped]), { x: 0.02, y: height, z: offset }, normal);
});

test("a cube just outside another cube's footprint drops past it onto the ground", async () => {
	const resting = cube("resting", [0.3, HALF, -0.4]), past = HALF + 0.001;
	for (const [x, z] of [[0.3 + past, -0.4], [0.3 - past, -0.4], [0.3, -0.4 + past], [0.3, -0.4 - past]]) {
		assertLanding(await dropOf(cube("held", [x, 1, z]), [resting]), { x, y: 0, z }, UP);
	}
	// A cube tipped 45 degrees about X reaches HALF * sqrt(2) out along z, at its side edges.
	const tipped = cube("tipped", [0, HALF * Math.SQRT2, 0], turned("x", 45)), pastEdge = HALF * Math.SQRT2 + 0.001;
	for (const z of [pastEdge, -pastEdge]) {
		assertLanding(await dropOf(cube("held", [0.05, 1, z]), [tipped]), { x: 0.05, y: 0, z }, UP);
	}
});

test("a cube above the held cube, or around its centre, is not below it", async () => {
	const held = cube("held", [0.3, 1.2, -0.4]);
	assertLanding(await dropOf(held, [cube("above", [0.3, 1.6, -0.4])]), { x: 0.3, y: 0, z: -0.4 }, UP);
	assertLanding(await dropOf(held, [cube("around", [0.32, 1.25, -0.4])]), { x: 0.3, y: 0, z: -0.4 }, UP);
});

test("the held cube is never its own surface, wherever the page draws it", async () => {
	const { dropPoint } = await dropPreview();
	const held = cube("held", [0.3, 1.2, -0.4]);
	assertLanding(dropPoint(held, [held], 0), { x: 0.3, y: 0, z: -0.4 }, UP);
	assertLanding(dropPoint(held, [cube("held", [0.3, 0.6, -0.4])], 0), { x: 0.3, y: 0, z: -0.4 }, UP);
});

test("the shadow is as wide as the held cube's footprint, and fades as the drop grows", async () => {
	const { footprintRadius, shadowOpacity, OPACITY_AT_CONTACT } = await dropPreview();
	assert.ok(Math.abs(footprintRadius(cube("held", [0, 1, 0])) - HALF * Math.SQRT2) <= TOLERANCE, "an unturned cube reaches out to its corners");
	assert.ok(Math.abs(footprintRadius(cube("held", [0, 1, 0], turned("x", 45))) - HALF * Math.sqrt(3)) <= TOLERANCE, "a tipped cube reaches farther");
	assert.equal(shadowOpacity(0), OPACITY_AT_CONTACT);
	const opacities = [0, 0.5, 1.2, 3].map(shadowOpacity);
	assert.ok(opacities.every((opacity, index) => opacity > 0 && (index === 0 || opacity < opacities[index - 1])), `opacities ${opacities}`);
});

test("the page draws its shadows from the drop preview, and a grab never lands on a shadow", () => {
	const page = readFileSync(new URL("../index.html", import.meta.url), "utf8");
	assert.match(page, /import \{[^}]*\bdropPoint\b[^}]*\} from "\.\/net\/drop-preview\.mjs";/, "the page does not import the drop preview");
	const disc = page.match(/(\w+) = BABYLON\.MeshBuilder\.CreateDisc\("dropShadow"/);
	assert.ok(disc, "the page makes no drop shadow disc");
	assert.match(page, new RegExp(`\\b${disc[1]}\\.isPickable = false;`), "the drop shadow can be picked, so a grab can land on it");
});

await run();
