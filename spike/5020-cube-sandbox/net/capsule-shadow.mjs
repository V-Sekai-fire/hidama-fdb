// Capsule shadows: every cube stands in as one tapered capsule, the capsule of Godot PR 116707 (a segment
// of mid_height between two hemispheres, top_radius at its top end and bottom_radius at its bottom end).
// A capsule with equal radii occludes as one ellipsoid, a sphere scaled along the capsule's axis; a
// tapered capsule as a row of spheres whose radii follow the taper.
//
// Each occluder darkens two terms of the light at a receiver point:
// - ambient: the share of the cosine-weighted hemisphere above the point that the sphere covers;
// - direct: the share of a cone toward the sun, of half the sun's source angle, that the sphere covers,
//   read from a table (net/cone-occlusion-table-generator.mjs).
// An ellipsoid is tested in the space where it is a sphere: the cone's direction is squashed with it, and
// its angle is kept. The visibilities of the occluders multiply.
//
// The terms are drawn into a target of a quarter of the screen's pixels, and the ground's and the cubes'
// materials read it back, scaled up with a plain bilinear filter. The screen is cut into tiles; each tile lists the occluders whose
// sphere of influence meets the box around its own pixels, and a pixel evaluates only those.
//
// The shader math is GLSL in OCCLUDER_FUNCTIONS, written in scalar floats only, so the gate runs the same
// text in node. Everything is in the frame the page draws, in metres, with up +Y.

import { quaternionToBasis } from "./rot.mjs";
import { CONE_OCCLUSION_TABLE } from "./cone-occlusion-table.mjs";
import { CONE_HALF_ANGLES_DEGREES, WIDTH as TABLE_WIDTH, HEIGHT as TABLE_HEIGHT } from "./cone-occlusion-table-generator.mjs";

export const OCCLUDER_CAP = 32; // occluders drawn per frame, the nearest to the camera
export const SUN_SOURCE_ANGLE_DEGREES = 8; // the one softness tunable; half of it must be a table slice
export const AMBIENT_REACH_RADII = 4; // the ambient term fades to 0 at this many radii from the centre
export const SKY_MINIMUM_VISIBILITY = 0.25; // the ambient shadow is never darker than this
export const MINIMUM_MID_HEIGHT = 0.001; // as Godot: a capsule keeps a positive mid_height
export const TARGET_DIVISOR = 2; // the target is half as wide and half as high as the screen
export const TILE_PIXELS = 16; // a tile's side, in target pixels
const MOST_SPHERES_PER_CAPSULE = 4;
const FAR = 100; // metres: how far a tile reaches when the ground under it runs to the horizon

const AXES = ["x", "y", "z"];
const radians = (degrees) => (degrees * Math.PI) / 180;
const subtract = (a, b) => ({ x: a.x - b.x, y: a.y - b.y, z: a.z - b.z });
const dot = (a, b) => a.x * b.x + a.y * b.y + a.z * b.z;
const scaled = (a, factor) => ({ x: a.x * factor, y: a.y * factor, z: a.z * factor });
const lengthOf = (a) => Math.sqrt(dot(a, a));

// The capsule fitted to a box: { key, top, bottom, topRadius, bottomRadius, midHeight }, with top and
// bottom the centres of its end hemispheres. Its axis is the box's longest axis, the first on a tie, so
// it stays fixed to the box while the box turns. Its radius gives a disc the area of the box's cross
// section. A box is the same at both ends, so both radii are equal.
export function fitCapsuleToBox(box) {
	const half = box.halfExtents;
	const along = AXES.reduce((longest, axis) => (half[axis] > half[longest] ? axis : longest), "x");
	const [first, second] = AXES.filter((axis) => axis !== along);
	const radius = Math.sqrt((4 * half[first] * half[second]) / Math.PI);
	const midHeight = Math.max(2 * (half[along] - radius), MINIMUM_MID_HEIGHT);
	const basis = quaternionToBasis(box.rotation), column = AXES.indexOf(along);
	const reach = midHeight / 2, position = box.position;
	const end = (sign) => ({
		x: position.x + sign * reach * basis[0][column],
		y: position.y + sign * reach * basis[1][column],
		z: position.z + sign * reach * basis[2][column],
	});
	return { key: box.key, top: end(1), bottom: end(-1), topRadius: radius, bottomRadius: radius, midHeight };
}

// The occluders of a capsule: { key, centre, radius, axis, scale }, an ellipsoid of radius across its
// axis and radius * scale along it. A sphere has scale 1.
export function occludersOfCapsule(capsule) {
	const segment = subtract(capsule.top, capsule.bottom), length = lengthOf(segment);
	const axis = length > 0 ? scaled(segment, 1 / length) : { x: 0, y: 1, z: 0 };
	if (capsule.topRadius === capsule.bottomRadius) {
		const radius = capsule.topRadius;
		return [{ key: capsule.key, centre: { x: capsule.bottom.x + segment.x / 2, y: capsule.bottom.y + segment.y / 2, z: capsule.bottom.z + segment.z / 2 }, radius, axis, scale: (length / 2 + radius) / radius }];
	}
	const smaller = Math.min(capsule.topRadius, capsule.bottomRadius);
	const count = Math.min(MOST_SPHERES_PER_CAPSULE, Math.max(2, Math.ceil(length / smaller) + 1));
	return Array.from({ length: count }, (_, index) => {
		const share = index / (count - 1);
		return {
			key: capsule.key, axis, scale: 1,
			centre: { x: capsule.bottom.x + share * segment.x, y: capsule.bottom.y + share * segment.y, z: capsule.bottom.z + share * segment.z },
			radius: capsule.bottomRadius + share * (capsule.topRadius - capsule.bottomRadius),
		};
	});
}

// The direct cone points against the direction the sun shines.
export function capsuleShadowLighting(sunDirection, sunIntensity, skyIntensity) {
	const length = Math.hypot(sunDirection.x, sunDirection.y, sunDirection.z);
	const halfAngleDegrees = SUN_SOURCE_ANGLE_DEGREES / 2;
	return {
		direct: [-sunDirection.x / length, -sunDirection.y / length, -sunDirection.z / length, radians(halfAngleDegrees)],
		strength: [sunIntensity, skyIntensity, SKY_MINIMUM_VISIBILITY, 0],
		slice: CONE_HALF_ANGLES_DEGREES.indexOf(halfAngleDegrees),
	};
}

// Where an occluder can darken a receiver: within its ambient reach, or where a cone toward the light from
// the receiver can meet it. Receivers are never below the ground (y = 0), which ends the direct shadow.
// In the occluder's sphere space the cone keeps its angle; back in the world it is at most scale times
// wider. Each region is given as a sphere { centre, radius }.
export function occluderInfluence(occluder, lighting) {
	const [x, y, z, cone] = lighting.direct, toward = { x, y, z };
	const bound = occluder.radius * Math.max(1, occluder.scale);
	const worldCone = Math.min(Math.PI / 2, Math.atan(Math.max(1, occluder.scale) * Math.tan(cone)));
	const lowestRise = toward.y * Math.cos(worldCone) - Math.sqrt(Math.max(0, 1 - toward.y * toward.y)) * Math.sin(worldCone);
	const reach = lowestRise > 0 ? Math.max(0, occluder.centre.y + bound) / lowestRise : FAR;
	return {
		ambient: { centre: occluder.centre, radius: AMBIENT_REACH_RADII * bound },
		direct: { centre: subtract(occluder.centre, scaled(toward, reach / 2)), radius: reach / 2 + bound + reach * worldCone },
	};
}

// The occluders the target draws this frame: those of the capsules nearest the camera, up to the cap,
// packed for the shader, with each capsule's occluders together so a cube can skip its own.
export function packOccluders(capsules, cameraPosition) {
	const ordered = capsules.map((capsule) => ({ capsule, distance: lengthOf(subtract(scaled({ x: capsule.top.x + capsule.bottom.x, y: capsule.top.y + capsule.bottom.y, z: capsule.top.z + capsule.bottom.z }, 0.5), cameraPosition)) }))
		.sort((a, b) => a.distance - b.distance);
	const occluders = [], ranges = new Map();
	for (const { capsule } of ordered) {
		const own = occludersOfCapsule(capsule);
		if (occluders.length + own.length > OCCLUDER_CAP) break;
		ranges.set(capsule.key, [occluders.length, occluders.length + own.length]);
		occluders.push(...own);
	}
	// Two texels a row: the sphere (centre, radius), then the axis and the scale along it.
	const texels = new Float32Array(8 * OCCLUDER_CAP);
	occluders.forEach((occluder, index) => texels.set([occluder.centre.x, occluder.centre.y, occluder.centre.z, occluder.radius,
		occluder.axis.x, occluder.axis.y, occluder.axis.z, occluder.scale], 8 * index));
	return { occluders, ranges, texels, count: occluders.length };
}

// The tiles of a target and the occluders each must evaluate. The view is { eye, forward, right, up,
// tanHalfWidth, tanHalfHeight } in world terms; a pixel's ray is forward + sx * right + sy * up, so a
// point at view depth z along it is eye + z * ray. Rows count up from the bottom, as GL draws.
// A tile's pixels lie on the ground (y = 0) or on a receiver's bounding sphere { centre, radius }; the box
// around them in view space is tested against each occluder's spheres of influence. A tile's list is
// LIST_TEXELS texels of four bytes: its count, then the indices of its occluders.
export const LIST_TEXELS = Math.ceil((1 + OCCLUDER_CAP) / 4);
export function tileOccluderLists(view, targetWidth, targetHeight, receivers, occluders, lighting) {
	const tilesAcross = Math.ceil(targetWidth / TILE_PIXELS), tilesUp = Math.ceil(targetHeight / TILE_PIXELS);
	const lists = new Uint8Array(4 * LIST_TEXELS * tilesAcross * tilesUp);
	const toView = (point) => { const offset = subtract(point, view.eye); return { x: dot(offset, view.right), y: dot(offset, view.up), z: dot(offset, view.forward) }; };
	const influences = occluders.map((occluder) => {
		const { ambient, direct } = occluderInfluence(occluder, lighting);
		return [{ centre: toView(ambient.centre), radius: ambient.radius }, { centre: toView(direct.centre), radius: direct.radius }];
	});
	const receiverSpheres = receivers.map((receiver) => ({ centre: toView(receiver.centre), radius: receiver.radius }));
	const slope = (pixel, size, tan) => ((2 * pixel) / size - 1) * tan;
	for (let tileUp = 0; tileUp < tilesUp; tileUp++) for (let tileAcross = 0; tileAcross < tilesAcross; tileAcross++) {
		const left = slope(tileAcross * TILE_PIXELS, targetWidth, view.tanHalfWidth), right = slope(Math.min(targetWidth, (tileAcross + 1) * TILE_PIXELS), targetWidth, view.tanHalfWidth);
		const bottom = slope(tileUp * TILE_PIXELS, targetHeight, view.tanHalfHeight), top = slope(Math.min(targetHeight, (tileUp + 1) * TILE_PIXELS), targetHeight, view.tanHalfHeight);
		let near = Infinity, far = -Infinity;
		// The ground: depth along a ray is linear in 1/z across the tile, so its extremes are at the corners.
		let missed = false;
		for (const sx of [left, right]) for (const sy of [bottom, top]) {
			const fall = view.forward.y + sx * view.right.y + sy * view.up.y;
			if (fall < 0 && view.eye.y > 0) { const depth = -view.eye.y / fall; near = Math.min(near, depth); far = Math.max(far, depth); } else missed = true;
		}
		if (missed && near < Infinity) far = FAR;
		if (view.eye.y <= 0) { near = 0; far = FAR; }
		// A receiver sphere inside the tile's four side planes.
		for (const sphere of receiverSpheres) {
			const { x, y, z } = sphere.centre, r = sphere.radius;
			const outside = (slopeValue, coordinate, sign) => sign * (coordinate - slopeValue * z) / Math.hypot(1, slopeValue) > r;
			if (z + r <= 0 || outside(left, x, -1) || outside(right, x, 1) || outside(bottom, y, -1) || outside(top, y, 1)) continue;
			near = Math.min(near, z - r); far = Math.max(far, z + r);
		}
		if (near === Infinity) continue;
		near = Math.max(near, 0);
		const low = { x: Math.min(left * near, left * far), y: Math.min(bottom * near, bottom * far), z: near };
		const high = { x: Math.max(right * near, right * far), y: Math.max(top * near, top * far), z: far };
		const tile = 4 * LIST_TEXELS * (tileUp * tilesAcross + tileAcross);
		influences.forEach((spheres, index) => {
			const meets = spheres.some(({ centre, radius }) => {
				let gap = 0;
				for (const axis of AXES) {
					const outsideBy = Math.max(low[axis] - centre[axis], 0, centre[axis] - high[axis]);
					gap += outsideBy * outsideBy;
				}
				return gap <= radius * radius;
			});
			if (meets) lists[tile + 1 + lists[tile]++] = index;
		});
	}
	return { lists, tilesAcross, tilesUp };
}

const TABLE_BYTES = Uint8Array.from(atob(CONE_OCCLUSION_TABLE), (character) => character.charCodeAt(0));
// The table as the shader's bilinear lookup reads it: the same texel centres as the GLSL below.
export function sampleConeTable(across, band, slice) {
	const x = Math.min(Math.max(across, 0), 1) * (TABLE_WIDTH - 1), y = Math.min(Math.max(band, 0), 1) * (TABLE_HEIGHT - 1);
	const column = Math.min(Math.floor(x), TABLE_WIDTH - 2), row = Math.min(Math.floor(y), TABLE_HEIGHT - 2);
	const sideways = x - column, upward = y - row;
	const at = (c, r) => TABLE_BYTES[(slice * TABLE_HEIGHT + r) * TABLE_WIDTH + c] / 255;
	const lower = at(column, row) * (1 - sideways) + at(column + 1, row) * sideways;
	const upper = at(column, row + 1) * (1 - sideways) + at(column + 1, row + 1) * sideways;
	return lower * (1 - upward) + upper * upward;
}

export const OCCLUDER_FUNCTIONS = `
float occluderDirect(float pointX, float pointY, float pointZ, float towardX, float towardY, float towardZ, float cone,
		float centreX, float centreY, float centreZ, float radius, float axisX, float axisY, float axisZ, float scale) {
	// Into the space where the ellipsoid is a sphere: squash along its axis.
	float squash = 1.0 - 1.0 / scale;
	float offsetX = centreX - pointX;
	float offsetY = centreY - pointY;
	float offsetZ = centreZ - pointZ;
	float offsetAlong = offsetX * axisX + offsetY * axisY + offsetZ * axisZ;
	offsetX = offsetX - squash * offsetAlong * axisX;
	offsetY = offsetY - squash * offsetAlong * axisY;
	offsetZ = offsetZ - squash * offsetAlong * axisZ;
	float towardAlong = towardX * axisX + towardY * axisY + towardZ * axisZ;
	float squashedX = towardX - squash * towardAlong * axisX;
	float squashedY = towardY - squash * towardAlong * axisY;
	float squashedZ = towardZ - squash * towardAlong * axisZ;
	float squashedLength = sqrt(squashedX * squashedX + squashedY * squashedY + squashedZ * squashedZ);
	float distance = sqrt(offsetX * offsetX + offsetY * offsetY + offsetZ * offsetZ);
	if (distance <= radius) return 1.0;
	float sphereAngle = asin(radius / distance);
	float angle = acos(clamp((offsetX * squashedX + offsetY * squashedY + offsetZ * squashedZ) / (distance * squashedLength), -1.0, 1.0));
	float bandStart = abs(sphereAngle - cone);
	float bandEnd = sphereAngle + cone;
	if (angle >= bandEnd) return 0.0;
	return occluderConeTable(sqrt(sphereAngle / 1.5707963267948966), max(angle - bandStart, 0.0) / (bandEnd - bandStart));
}

float occluderAmbient(float pointX, float pointY, float pointZ, float normalX, float normalY, float normalZ,
		float centreX, float centreY, float centreZ, float radius, float axisX, float axisY, float axisZ, float scale, float reach) {
	float squash = 1.0 - 1.0 / scale;
	float offsetX = centreX - pointX;
	float offsetY = centreY - pointY;
	float offsetZ = centreZ - pointZ;
	float offsetAlong = offsetX * axisX + offsetY * axisY + offsetZ * axisZ;
	offsetX = offsetX - squash * offsetAlong * axisX;
	offsetY = offsetY - squash * offsetAlong * axisY;
	offsetZ = offsetZ - squash * offsetAlong * axisZ;
	// A normal stretches where a surface squashes.
	float normalAlong = normalX * axisX + normalY * axisY + normalZ * axisZ;
	float stretchedX = normalX + (scale - 1.0) * normalAlong * axisX;
	float stretchedY = normalY + (scale - 1.0) * normalAlong * axisY;
	float stretchedZ = normalZ + (scale - 1.0) * normalAlong * axisZ;
	float stretchedLength = sqrt(stretchedX * stretchedX + stretchedY * stretchedY + stretchedZ * stretchedZ);
	float distance = sqrt(offsetX * offsetX + offsetY * offsetY + offsetZ * offsetZ);
	if (distance <= radius) return 1.0;
	if (distance >= reach * radius) return 0.0;
	// The cosine lobe over the sphere's solid angle, over the cosine lobe over the hemisphere.
	float sine = radius / distance;
	float facing = clamp((offsetX * stretchedX + offsetY * stretchedY + offsetZ * stretchedZ) / (distance * stretchedLength), 0.0, 1.0);
	return facing * sine * sine * (1.0 - smoothstep(0.5 * reach * radius, reach * radius, distance));
}

float occluderVisibility(float directOcclusion, float ambientOcclusion, float normalDotSun, float sunIntensity, float skyIntensity, float skyMinimumVisibility) {
	float sunLight = sunIntensity * max(normalDotSun, 0.0);
	float light = sunLight + skyIntensity;
	if (light <= 0.0) return 1.0;
	float skyVisibility = mix(skyMinimumVisibility, 1.0, 1.0 - ambientOcclusion);
	return (sunLight * (1.0 - directOcclusion) + skyIntensity * skyVisibility) / light;
}
`;

const TABLE_LOOKUP = `
uniform sampler2D coneTable;
uniform float coneSlice;
float occluderConeTable(float across, float band) {
	float column = clamp(across, 0.0, 1.0) * ${TABLE_WIDTH - 1}.0 + 0.5;
	float row = coneSlice * ${TABLE_HEIGHT}.0 + clamp(band, 0.0, 1.0) * ${TABLE_HEIGHT - 1}.0 + 0.5;
	return texture2D(coneTable, vec2(column / ${TABLE_WIDTH}.0, row / ${TABLE_HEIGHT * CONE_HALF_ANGLES_DEGREES.length}.0)).r;
}
`;

const TARGET_VERTEX = `
precision highp float;
attribute vec3 position;
attribute vec3 normal;
uniform mat4 world;
uniform mat4 viewProjection;
varying vec3 worldPosition;
varying vec3 worldNormal;
void main(void) {
	vec4 placed = world * vec4(position, 1.0);
	worldPosition = placed.xyz;
	worldNormal = mat3(world) * normal;
	gl_Position = viewProjection * placed;
}
`;

export const TARGET_FRAGMENT = `
precision highp float;
varying vec3 worldPosition;
varying vec3 worldNormal;
uniform sampler2D occluders;
uniform float occluderCount;
uniform vec2 ownOccluders;
uniform vec4 directCone;
uniform vec3 tileGrid;
uniform sampler2D tileLists;
${TABLE_LOOKUP}
${OCCLUDER_FUNCTIONS}
vec4 tileListTexel(vec2 tile, float texel) {
	return floor(texture2D(tileLists, vec2((tile.x * ${LIST_TEXELS}.0 + texel + 0.5) / (tileGrid.x * ${LIST_TEXELS}.0), (tile.y + 0.5) / tileGrid.y)) * 255.0 + 0.5);
}
void main(void) {
	vec3 normal = normalize(worldNormal);
	vec2 tile = floor(gl_FragCoord.xy / tileGrid.z);
	float listed = tileListTexel(tile, 0.0).x;
	float directLeft = 1.0;
	float ambientLeft = 1.0;
	// A tile's pixels share its count, so the loop ends for all of them at once.
	for (int slot = 1; slot <= ${OCCLUDER_CAP}; slot++) {
		if (float(slot) > listed) break;
		vec4 texel = tileListTexel(tile, floor(float(slot) / 4.0));
		float lane = mod(float(slot), 4.0);
		float index = lane < 0.5 ? texel.x : lane < 1.5 ? texel.y : lane < 2.5 ? texel.z : texel.w;
		if (index >= ownOccluders.x && index < ownOccluders.y) continue;
		vec4 sphere = texture2D(occluders, vec2(0.25, (index + 0.5) / ${OCCLUDER_CAP}.0));
		vec4 axis = texture2D(occluders, vec2(0.75, (index + 0.5) / ${OCCLUDER_CAP}.0));
		directLeft *= 1.0 - occluderDirect(worldPosition.x, worldPosition.y, worldPosition.z, directCone.x, directCone.y, directCone.z, directCone.w,
			sphere.x, sphere.y, sphere.z, sphere.w, axis.x, axis.y, axis.z, axis.w);
		ambientLeft *= 1.0 - occluderAmbient(worldPosition.x, worldPosition.y, worldPosition.z, normal.x, normal.y, normal.z,
			sphere.x, sphere.y, sphere.z, sphere.w, axis.x, axis.y, axis.z, axis.w, ${AMBIENT_REACH_RADII}.0);
	}
	gl_FragColor = vec4(directLeft, ambientLeft, 0.0, 1.0);
}
`;

const RECEIVER_UNIFORMS = [["capsuleShadowViewport", 4, "vec4"], ["capsuleShadowDirect", 4, "vec4"], ["capsuleShadowStrength", 4, "vec4"], ["capsuleShadowEnabled", 1, "float"]];
export const RECEIVER_APPLY = `
#ifdef CAPSULE_SHADOW
	if (capsuleShadowEnabled > 0.5) {
		vec2 capsuleShadowLeft = texture2D(capsuleShadowTarget, (gl_FragCoord.xy - capsuleShadowViewport.xy) / capsuleShadowViewport.zw).rg;
		color.rgb *= occluderVisibility(1.0 - capsuleShadowLeft.r, 1.0 - capsuleShadowLeft.g, dot(normalW, capsuleShadowDirect.xyz),
			capsuleShadowStrength.x, capsuleShadowStrength.y, capsuleShadowStrength.z);
	}
#endif
`;
// A sampler is never in a uniform buffer, so it is declared with the functions.
const RECEIVER_DEFINITIONS = "#ifdef CAPSULE_SHADOW\nuniform sampler2D capsuleShadowTarget;\n#endif\n" + OCCLUDER_FUNCTIONS.slice(OCCLUDER_FUNCTIONS.indexOf("float occluderVisibility("));

// The view of a Babylon camera, in the terms of tileOccluderLists.
function viewOf(BABYLON, camera, aspect) {
	const tanHalfHeight = Math.tan(camera.fov / 2);
	const vector = (axis) => { const v = camera.getDirection(axis); return { x: v.x, y: v.y, z: v.z }; };
	const eye = camera.globalPosition;
	return { eye: { x: eye.x, y: eye.y, z: eye.z }, forward: vector(BABYLON.Axis.Z), right: vector(BABYLON.Axis.X), up: vector(BABYLON.Axis.Y), tanHalfWidth: tanHalfHeight * aspect, tanHalfHeight };
}

// Draws capsule shadows for one camera, the page's own. Other cameras, as in immersive VR, draw none.
// casters() gives the boxes that cast and receive: { key, position, rotation, halfExtents, mesh }.
export function capsuleShadowRenderer(BABYLON, scene, camera, { sun, sky, ground, casters }) {
	const engine = scene.getEngine();
	const tableRgba = new Uint8Array(TABLE_BYTES.length * 4);
	TABLE_BYTES.forEach((value, index) => tableRgba.set([value, value, value, 255], 4 * index));
	const table = BABYLON.RawTexture.CreateRGBATexture(tableRgba, TABLE_WIDTH, TABLE_HEIGHT * CONE_HALF_ANGLES_DEGREES.length, scene, false, false, BABYLON.Texture.BILINEAR_SAMPLINGMODE);
	table.wrapU = table.wrapV = BABYLON.Texture.CLAMP_ADDRESSMODE;
	const targetSize = () => ({ width: Math.max(1, Math.ceil(engine.getRenderWidth() / TARGET_DIVISOR)), height: Math.max(1, Math.ceil(engine.getRenderHeight() / TARGET_DIVISOR)) });
	const target = new BABYLON.RenderTargetTexture("capsuleShadowTarget", targetSize(), scene, { generateMipMaps: false, generateDepthBuffer: true });
	target.activeCamera = camera;
	target.clearColor = new BABYLON.Color4(1, 1, 1, 1);
	target.renderList = [];
	target.wrapU = target.wrapV = BABYLON.Texture.CLAMP_ADDRESSMODE;
	// The terms change only when the view, the light or an occluder does, so the target draws only then.
	target.refreshRate = BABYLON.RenderTargetTexture.REFRESHRATE_RENDER_ONCE;
	camera.customRenderTargets.push(target);
	let drawn = new Float32Array(0);
	engine.onResizeObservable.add(() => { target.resize(targetSize()); drawn = new Float32Array(0); });
	const terms = new BABYLON.ShaderMaterial("capsuleShadowTerms", scene, { vertexSource: TARGET_VERTEX, fragmentSource: TARGET_FRAGMENT }, {
		attributes: ["position", "normal"],
		uniforms: ["world", "viewProjection", "occluderCount", "ownOccluders", "directCone", "tileGrid", "coneSlice"],
		samplers: ["tileLists", "occluders", "coneTable"],
	});
	terms.setTexture("coneTable", table);
	const occluderTexture = BABYLON.RawTexture.CreateRGBATexture(new Float32Array(8 * OCCLUDER_CAP), 2, OCCLUDER_CAP, scene, false, false, BABYLON.Texture.NEAREST_SAMPLINGMODE, BABYLON.Constants.TEXTURETYPE_FLOAT);
	terms.setTexture("occluders", occluderTexture);
	let listsTexture = null, packed = { ranges: new Map(), count: 0 }, lighting = capsuleShadowLighting(sun.direction, sun.intensity, sky.intensity);
	const keyOf = new Map();
	terms.onBindObservable.add((mesh) => {
		const own = packed.ranges.get(keyOf.get(mesh)) ?? [-1, -1];
		terms.getEffect()?.setFloat2("ownOccluders", own[0], own[1]);
	});
	scene.onBeforeCameraRenderObservable.add((rendering) => {
		if (rendering !== camera) return;
		lighting = capsuleShadowLighting(sun.direction, sun.intensity, sky.intensity);
		const boxes = casters().filter((box) => box.mesh.isVisible);
		const now = packOccluders(boxes.map(fitCapsuleToBox), camera.globalPosition);
		const state = Float32Array.from([...camera.getViewMatrix().m, ...camera.getProjectionMatrix().m, ...lighting.direct, now.count, ...now.texels]);
		if (state.length === drawn.length && state.every((value, index) => value === drawn[index])) return;
		drawn = state;
		packed = now;
		target.resetRefreshCounter();
		const { width, height } = target.getSize();
		const receivers = boxes.map((box) => ({ centre: box.position, radius: Math.hypot(box.halfExtents.x, box.halfExtents.y, box.halfExtents.z) }));
		const { lists, tilesAcross, tilesUp } = tileOccluderLists(viewOf(BABYLON, camera, width / height), width, height, receivers, packed.occluders, lighting);
		if (!listsTexture || listsTexture.getSize().width !== tilesAcross * LIST_TEXELS || listsTexture.getSize().height !== tilesUp) {
			listsTexture?.dispose();
			listsTexture = BABYLON.RawTexture.CreateRGBATexture(lists, tilesAcross * LIST_TEXELS, tilesUp, scene, false, false, BABYLON.Texture.NEAREST_SAMPLINGMODE);
			terms.setTexture("tileLists", listsTexture);
		} else listsTexture.update(lists);
		occluderTexture.update(packed.texels);
		terms.setFloat("occluderCount", packed.count);
		terms.setVector4("directCone", new BABYLON.Vector4(...lighting.direct));
		terms.setVector3("tileGrid", new BABYLON.Vector3(tilesAcross, tilesUp, TILE_PIXELS));
		terms.setFloat("coneSlice", lighting.slice);
	});

	class CapsuleShadowPlugin extends BABYLON.MaterialPluginBase {
		constructor(material) {
			super(material, "CapsuleShadow", 200, { CAPSULE_SHADOW: false });
			this._enable(true);
		}
		getClassName() { return "CapsuleShadowPlugin"; }
		prepareDefines(defines) { defines.CAPSULE_SHADOW = true; }
		getSamplers(samplers) { samplers.push("capsuleShadowTarget"); }
		getUniforms() {
			return {
				ubo: RECEIVER_UNIFORMS.map(([name, size, type]) => ({ name, size, type })),
				fragment: `#ifdef CAPSULE_SHADOW\n${RECEIVER_UNIFORMS.map(([name, , type]) => `uniform ${type} ${name};`).join("\n")}\n#endif`,
			};
		}
		getCustomCode(shaderType) {
			return shaderType === "fragment" ? { CUSTOM_FRAGMENT_DEFINITIONS: RECEIVER_DEFINITIONS, CUSTOM_FRAGMENT_BEFORE_FOG: RECEIVER_APPLY } : null;
		}
		bindForSubMesh(uniformBuffer) {
			const enabled = scene.activeCamera === camera;
			const viewport = camera.viewport.toGlobal(engine.getRenderWidth(), engine.getRenderHeight());
			uniformBuffer.setTexture("capsuleShadowTarget", target);
			uniformBuffer.updateFloat4("capsuleShadowViewport", viewport.x, viewport.y, viewport.width, viewport.height);
			uniformBuffer.updateFloat4("capsuleShadowDirect", ...lighting.direct);
			uniformBuffer.updateFloat4("capsuleShadowStrength", ...lighting.strength);
			uniformBuffer.updateFloat("capsuleShadowEnabled", enabled ? 1 : 0);
		}
	}
	const receive = (mesh) => {
		new CapsuleShadowPlugin(mesh.material);
		target.renderList.push(mesh);
		target.setMaterialForRendering(mesh, terms);
	};
	receive(ground);
	return {
		addReceiver(mesh, key) { keyOf.set(mesh, key); receive(mesh); },
		target,
	};
}
