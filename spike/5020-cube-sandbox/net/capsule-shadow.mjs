// Capsule shadows: every cube stands in as one tapered capsule, and the ground and the cubes darken where
// those capsules hide the light. The capsule is the tapered capsule of Godot PR 116707: a segment of
// mid_height between two hemispheres, top_radius at its top end and bottom_radius at its bottom end.
//
// Each receiver pixel looks from its own point along two cones. The direct cone points at the sun, and
// its half-angle is half the sun's source angle, so the penumbra widens with the gap between caster and
// receiver. The sky cone points straight up and is broad: it darkens the ground under a cube, and under
// a held cube it shows where the cube falls. Each capsule hides the part of a cone that the sphere at its
// point nearest the cone's axis covers. That is an approximation, the same one for both cones.
//
// The occlusion math is GLSL in CAPSULE_SHADOW_FUNCTIONS, written in scalar floats only, so the gate runs
// this same text in node. Everything is in the frame the page draws, in metres, with up +Y.

import { quaternionToBasis } from "./rot.mjs";

// A receiver takes the CAPSULE_SHADOW_CAP capsules nearest to it. The shader loop has this fixed bound.
export const CAPSULE_SHADOW_CAP = 16;
export const SUN_SOURCE_ANGLE_DEGREES = 8; // the one softness tunable: wider is a softer penumbra
export const SKY_CONE_HALF_ANGLE_DEGREES = 20;
export const SKY_MINIMUM_VISIBILITY = 0.25; // the sky shadow is never darker than this
export const MINIMUM_MID_HEIGHT = 0.001; // as Godot: a capsule keeps a positive mid_height

const AXES = ["x", "y", "z"];
const radians = (degrees) => (degrees * Math.PI) / 180;

// The capsule fitted to a box: { key, top, bottom, topRadius, bottomRadius, midHeight }, with top and
// bottom the centres of its end hemispheres. Its axis is the box's longest axis, the first on a tie, so
// it stays fixed to the box while the box turns. Its radius gives a disc the area of the box's cross
// section. A box is the same at both ends, so both radii are equal; a taper is for casters that are not.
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

// The cones of the page's lights. The direct cone points against the direction the sun shines.
export function capsuleShadowLighting(sunDirection, sunIntensity, skyIntensity) {
	const length = Math.hypot(sunDirection.x, sunDirection.y, sunDirection.z);
	const directHalfAngle = radians(SUN_SOURCE_ANGLE_DEGREES) / 2, skyHalfAngle = radians(SKY_CONE_HALF_ANGLE_DEGREES);
	return {
		direct: [-sunDirection.x / length, -sunDirection.y / length, -sunDirection.z / length, radians(SUN_SOURCE_ANGLE_DEGREES) / 2],
		sky: [0, 1, 0, radians(SKY_CONE_HALF_ANGLE_DEGREES)],
		strength: [sunIntensity, skyIntensity, SKY_MINIMUM_VISIBILITY, 0],
		cones: [Math.cos(directHalfAngle), Math.sin(directHalfAngle), Math.cos(skyHalfAngle), Math.sin(skyHalfAngle)],
	};
}

const distanceSquared = (point, capsule) => {
	const x = (capsule.top.x + capsule.bottom.x) / 2 - point.x;
	const y = (capsule.top.y + capsule.bottom.y) / 2 - point.y;
	const z = (capsule.top.z + capsule.bottom.z) / 2 - point.z;
	return x * x + y * y + z * z;
};

// The uniforms for one receiver: the nearest capsules but its own, so a cube never shadows itself.
export function capsuleShadowUniforms(capsules, receiverPoint, receiverKey, lighting) {
	const chosen = capsules.filter((capsule) => capsule.key !== receiverKey)
		.map((capsule) => ({ capsule, distance: distanceSquared(receiverPoint, capsule) }))
		.sort((a, b) => a.distance - b.distance).slice(0, CAPSULE_SHADOW_CAP);
	const top = new Float32Array(4 * CAPSULE_SHADOW_CAP), bottom = new Float32Array(4 * CAPSULE_SHADOW_CAP);
	chosen.forEach(({ capsule }, index) => {
		top.set([capsule.top.x, capsule.top.y, capsule.top.z, capsule.topRadius], 4 * index);
		bottom.set([capsule.bottom.x, capsule.bottom.y, capsule.bottom.z, capsule.bottomRadius], 4 * index);
	});
	return { top, bottom, count: chosen.length, keys: chosen.map(({ capsule }) => capsule.key), ...lighting };
}

export const CAPSULE_SHADOW_FUNCTIONS = `
float capsuleShadowConeOcclusion(float coneHalfAngle, float sphereAngularRadius, float angleToSphere) {
	float overlapStart = abs(coneHalfAngle - sphereAngularRadius);
	float overlapEnd = coneHalfAngle + sphereAngularRadius;
	float coveredShare = min(1.0, (1.0 - cos(sphereAngularRadius)) / (1.0 - cos(coneHalfAngle)));
	return coveredShare * (1.0 - smoothstep(overlapStart, overlapEnd, angleToSphere));
}

float capsuleShadowOcclusion(float pointX, float pointY, float pointZ, float axisX, float axisY, float axisZ, float coneHalfAngle,
		float topX, float topY, float topZ, float topRadius, float bottomX, float bottomY, float bottomZ, float bottomRadius) {
	float segmentX = topX - bottomX;
	float segmentY = topY - bottomY;
	float segmentZ = topZ - bottomZ;
	float offsetX = bottomX - pointX;
	float offsetY = bottomY - pointY;
	float offsetZ = bottomZ - pointZ;
	float segmentDotSegment = segmentX * segmentX + segmentY * segmentY + segmentZ * segmentZ;
	float segmentDotAxis = segmentX * axisX + segmentY * axisY + segmentZ * axisZ;
	float offsetDotAxis = offsetX * axisX + offsetY * axisY + offsetZ * axisZ;
	float offsetDotSegment = offsetX * segmentX + offsetY * segmentY + offsetZ * segmentZ;
	float denominator = segmentDotSegment - segmentDotAxis * segmentDotAxis;
	// The segment point nearest the cone's axis; a segment along the axis takes its middle.
	float along = denominator > 0.000001 ? clamp((offsetDotAxis * segmentDotAxis - offsetDotSegment) / denominator, 0.0, 1.0) : 0.5;
	float radius = mix(bottomRadius, topRadius, along);
	float centreX = offsetX + along * segmentX;
	float centreY = offsetY + along * segmentY;
	float centreZ = offsetZ + along * segmentZ;
	float distance = sqrt(centreX * centreX + centreY * centreY + centreZ * centreZ);
	if (distance <= radius) return 1.0;
	float sphereAngularRadius = asin(radius / distance);
	float angleToSphere = acos(clamp((centreX * axisX + centreY * axisY + centreZ * axisZ) / distance, -1.0, 1.0));
	return capsuleShadowConeOcclusion(coneHalfAngle, sphereAngularRadius, angleToSphere);
}

// 1.0 when the cone can meet the capsule's bounding sphere, so only those capsules pay for the occlusion.
// It works in the plane of the axis and the sphere's centre: along the axis, and across it.
float capsuleShadowReaches(float pointX, float pointY, float pointZ, float axisX, float axisY, float axisZ, float coneCos, float coneSin,
		float topX, float topY, float topZ, float topRadius, float bottomX, float bottomY, float bottomZ, float bottomRadius) {
	float towardX = 0.5 * (topX + bottomX) - pointX;
	float towardY = 0.5 * (topY + bottomY) - pointY;
	float towardZ = 0.5 * (topZ + bottomZ) - pointZ;
	float halfLengthX = 0.5 * (topX - bottomX);
	float halfLengthY = 0.5 * (topY - bottomY);
	float halfLengthZ = 0.5 * (topZ - bottomZ);
	float boundRadius = sqrt(halfLengthX * halfLengthX + halfLengthY * halfLengthY + halfLengthZ * halfLengthZ) + max(topRadius, bottomRadius) + 0.0001;
	float distanceSquared = towardX * towardX + towardY * towardY + towardZ * towardZ;
	float along = towardX * axisX + towardY * axisY + towardZ * axisZ;
	float across = sqrt(max(distanceSquared - along * along, 0.0));
	if (across * coneCos - along * coneSin > boundRadius) return 0.0;
	// Behind the apex, the nearest point of the cone is the apex itself.
	if (along * coneCos + across * coneSin < 0.0) return distanceSquared <= boundRadius * boundRadius ? 1.0 : 0.0;
	return 1.0;
}

float capsuleShadowVisibility(float directOcclusion, float skyOcclusion, float normalDotSun, float sunIntensity, float skyIntensity, float skyMinimumVisibility) {
	float sunLight = sunIntensity * max(normalDotSun, 0.0);
	float light = sunLight + skyIntensity;
	if (light <= 0.0) return 1.0;
	float skyVisibility = mix(skyMinimumVisibility, 1.0, 1.0 - skyOcclusion);
	return (sunLight * (1.0 - directOcclusion) + skyIntensity * skyVisibility) / light;
}
`;

const UNIFORMS = [
	["capsuleShadowTop", 4, "vec4", CAPSULE_SHADOW_CAP], ["capsuleShadowBottom", 4, "vec4", CAPSULE_SHADOW_CAP],
	["capsuleShadowDirect", 4, "vec4"], ["capsuleShadowSky", 4, "vec4"], ["capsuleShadowStrength", 4, "vec4"],
	["capsuleShadowCones", 4, "vec4"], ["capsuleShadowCount", 1, "float"],
];

// Each capsule hides its own share of each cone; the shares that are left multiply.
export const CAPSULE_SHADOW_APPLY = `
#ifdef CAPSULE_SHADOW
	float capsuleShadowDirectLeft = 1.0;
	float capsuleShadowSkyLeft = 1.0;
	for (int capsuleIndex = 0; capsuleIndex < ${CAPSULE_SHADOW_CAP}; capsuleIndex++) {
		if (float(capsuleIndex) >= capsuleShadowCount) break;
		vec4 capsuleTop = capsuleShadowTop[capsuleIndex];
		vec4 capsuleBottom = capsuleShadowBottom[capsuleIndex];
		if (capsuleShadowReaches(vPositionW.x, vPositionW.y, vPositionW.z, capsuleShadowDirect.x, capsuleShadowDirect.y, capsuleShadowDirect.z,
				capsuleShadowCones.x, capsuleShadowCones.y, capsuleTop.x, capsuleTop.y, capsuleTop.z, capsuleTop.w,
				capsuleBottom.x, capsuleBottom.y, capsuleBottom.z, capsuleBottom.w) > 0.0)
			capsuleShadowDirectLeft *= 1.0 - capsuleShadowOcclusion(vPositionW.x, vPositionW.y, vPositionW.z,
				capsuleShadowDirect.x, capsuleShadowDirect.y, capsuleShadowDirect.z, capsuleShadowDirect.w,
				capsuleTop.x, capsuleTop.y, capsuleTop.z, capsuleTop.w, capsuleBottom.x, capsuleBottom.y, capsuleBottom.z, capsuleBottom.w);
		if (capsuleShadowReaches(vPositionW.x, vPositionW.y, vPositionW.z, capsuleShadowSky.x, capsuleShadowSky.y, capsuleShadowSky.z,
				capsuleShadowCones.z, capsuleShadowCones.w, capsuleTop.x, capsuleTop.y, capsuleTop.z, capsuleTop.w,
				capsuleBottom.x, capsuleBottom.y, capsuleBottom.z, capsuleBottom.w) > 0.0)
			capsuleShadowSkyLeft *= 1.0 - capsuleShadowOcclusion(vPositionW.x, vPositionW.y, vPositionW.z,
				capsuleShadowSky.x, capsuleShadowSky.y, capsuleShadowSky.z, capsuleShadowSky.w,
				capsuleTop.x, capsuleTop.y, capsuleTop.z, capsuleTop.w, capsuleBottom.x, capsuleBottom.y, capsuleBottom.z, capsuleBottom.w);
	}
	color.rgb *= capsuleShadowVisibility(1.0 - capsuleShadowDirectLeft, 1.0 - capsuleShadowSkyLeft, dot(normalW, capsuleShadowDirect.xyz),
		capsuleShadowStrength.x, capsuleShadowStrength.y, capsuleShadowStrength.z);
#endif
`;

// The material plugin, made from the page's Babylon so that this module loads in node without it.
// uniformsFor(mesh) gives capsuleShadowUniforms for the mesh that is drawn.
export function capsuleShadowPlugin(BABYLON, material, uniformsFor) {
	class CapsuleShadowPlugin extends BABYLON.MaterialPluginBase {
		constructor() {
			super(material, "CapsuleShadow", 200, { CAPSULE_SHADOW: false });
			this._enable(true);
		}
		getClassName() { return "CapsuleShadowPlugin"; }
		prepareDefines(defines) { defines.CAPSULE_SHADOW = true; }
		getUniforms() {
			return {
				ubo: UNIFORMS.map(([name, size, type, arraySize]) => ({ name, size, type, arraySize })),
				fragment: `#ifdef CAPSULE_SHADOW\n${UNIFORMS.map(([name, , type, arraySize]) => `uniform ${type} ${name}${arraySize ? `[${arraySize}]` : ""};`).join("\n")}\n#endif`,
			};
		}
		getCustomCode(shaderType) {
			return shaderType === "fragment" ? { CUSTOM_FRAGMENT_DEFINITIONS: CAPSULE_SHADOW_FUNCTIONS, CUSTOM_FRAGMENT_BEFORE_FOG: CAPSULE_SHADOW_APPLY } : null;
		}
		bindForSubMesh(uniformBuffer, scene, engine, subMesh) {
			const uniforms = uniformsFor(subMesh.getMesh());
			// Without uniform buffers, a vec4 array needs the effect's four-wide setter.
			if (uniformBuffer.useUbo) {
				uniformBuffer.updateArray("capsuleShadowTop", uniforms.top);
				uniformBuffer.updateArray("capsuleShadowBottom", uniforms.bottom);
			} else {
				subMesh.effect.setArray4("capsuleShadowTop", Array.from(uniforms.top));
				subMesh.effect.setArray4("capsuleShadowBottom", Array.from(uniforms.bottom));
			}
			uniformBuffer.updateFloat4("capsuleShadowDirect", ...uniforms.direct);
			uniformBuffer.updateFloat4("capsuleShadowSky", ...uniforms.sky);
			uniformBuffer.updateFloat4("capsuleShadowStrength", ...uniforms.strength);
			uniformBuffer.updateFloat4("capsuleShadowCones", ...uniforms.cones);
			uniformBuffer.updateFloat("capsuleShadowCount", uniforms.count);
		}
	}
	return new CapsuleShadowPlugin();
}
