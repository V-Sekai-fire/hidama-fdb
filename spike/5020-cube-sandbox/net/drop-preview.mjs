// Where a held cube lands if it is let go now, for the page's drop preview, a blob shadow: straight down
// from the cube's centre to the first surface below it, the ground or a face of another cube. A thrown
// cube flies an arc and lands somewhere else; this module does not find that point.
//
// Everything is in the frame the page draws, in metres. Down is -Y there, as in the canonical frame. A
// cube is { key, position: {x, y, z}, rotation: a unit quaternion {x, y, z, w}, halfExtents: {x, y, z} }.

import { quaternionToBasis } from "./rot.mjs";

const DOWN = Object.freeze({ x: 0, y: -1, z: 0 });
const AXES = ["x", "y", "z"];
// The shadow is darkest on contact. Its opacity halves with each OPACITY_HALVING_METRES of drop, so it
// still shows from the desktop drag plane, 1.2 m up.
export const OPACITY_AT_CONTACT = 0.75;
export const OPACITY_HALVING_METRES = 2;

const dot = (a, b) => a.x * b.x + a.y * b.y + a.z * b.z;
// The direction of one of the cube's own axes: a column of its rotation.
const axisOf = (basis, column) => ({ x: basis[0][column], y: basis[1][column], z: basis[2][column] });

function groundHit(origin, height) {
	const distance = (height - origin.y) / DOWN.y;
	return distance >= 0 ? { distance, normal: { x: 0, y: 1, z: 0 } } : null;
}

// The slab method, in the cube's own frame. Along each of its axes, the ray is between that axis's two
// faces for one span of distance; it is in the cube where the three spans overlap. Only a face that the
// ray goes in through after its start is a surface, so a cube above the start or around it is not below.
function cubeHit(origin, cube) {
	const basis = quaternionToBasis(cube.rotation);
	const offset = { x: origin.x - cube.position.x, y: origin.y - cube.position.y, z: origin.z - cube.position.z };
	let enter = -Infinity, leave = Infinity, normal = null;
	for (let column = 0; column < 3; column++) {
		const axis = axisOf(basis, column), half = cube.halfExtents[AXES[column]];
		const start = dot(offset, axis), step = dot(DOWN, axis);
		if (step === 0) {
			if (Math.abs(start) > half) return null;
			continue;
		}
		const toward = Math.sign(step);
		const near = (-toward * half - start) / step, far = (toward * half - start) / step;
		if (near > enter) {
			enter = near;
			normal = { x: -toward * axis.x, y: -toward * axis.y, z: -toward * axis.z };
		}
		leave = Math.min(leave, far);
	}
	return enter >= 0 && enter <= leave ? { distance: enter, normal } : null;
}

/** Where `held` lands if it is dropped now: { point, normal, distance } on the first surface below its
 *  centre, or null when nothing is below. `cubes` are the cubes the page draws. The cube with the held
 *  cube's key is never a surface. */
export function dropPoint(held, cubes, groundHeight) {
	const origin = held.position;
	let first = groundHit(origin, groundHeight);
	for (const cube of cubes) {
		if (cube.key === held.key) continue;
		const hit = cubeHit(origin, cube);
		if (hit && (!first || hit.distance < first.distance)) first = hit;
	}
	if (!first) return null;
	const { distance, normal } = first;
	return { point: { x: origin.x + DOWN.x * distance, y: origin.y + DOWN.y * distance, z: origin.z + DOWN.z * distance }, normal, distance };
}

/** The shadow's radius: how far the cube reaches out from its centre, seen from above. */
export function footprintRadius(cube) {
	const basis = quaternionToBasis(cube.rotation), { x, y, z } = cube.halfExtents;
	let reach = 0;
	// Each of the other four corners is one of these, mirrored through the centre.
	for (const [signY, signZ] of [[1, 1], [1, -1], [-1, 1], [-1, -1]]) {
		const corner = basis.map((row) => row[0] * x + row[1] * signY * y + row[2] * signZ * z);
		reach = Math.max(reach, Math.hypot(corner[0], corner[2]));
	}
	return reach;
}

/** The shadow's opacity over a drop of `distance` metres. */
export const shadowOpacity = (distance) => OPACITY_AT_CONTACT * 2 ** (-distance / OPACITY_HALVING_METRES);
