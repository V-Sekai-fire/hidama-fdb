// The 100-byte all-integer fabric EntityPacket codec — a JS port of
// spec/Hidama/EntityPacket.lean (contract-entity-packet, RFD 2442/2443). Little-endian; nothing
// on the wire is a float. pos (Int64) and hlc (UInt64) are BigInt so the wire stays exact.

import { readPropPayload } from "./entity_prop_payload.mjs";

export const SIZE = 100;
export const PAYLOAD_OFFSET = 62;
export const RESERVED_LEN = 2;
export const PAYLOAD_LEN = SIZE - PAYLOAD_OFFSET - RESERVED_LEN; // 36

export const OFF = {
	GID: 0, POS: 4, VEL: 28, ACCEL: 34, HLC: 40,
	CLASS_OWNER: 48, SUB_INDEX: 52, ROT: 56,
	ANGVEL: PAYLOAD_OFFSET, // angular velocity claims the payload's first slot (bytes 62..67)
	RESERVED: SIZE - RESERVED_LEN,
};

export const V_MAX_UM_PER_TICK = 500000;
export const A_MAX_UM_PER_TICK2 = 2 * V_MAX_UM_PER_TICK; // 1000000

// The `rot` field (OFF.ROT) is three Int16 swing-twist codes — a FIXED wire definition (swing
// rotation-vector X, swing rotation-vector Z, twist about +Y). The codes ↔ orientation math lives in
// net/rot.mjs (a port of domain/rot/HidamaRot.lean); the codec keeps `rot` verbatim as raw Int16.
//
// Angular velocity rides OFF.ANGVEL (bytes 62..67) as three Int16 codes: a rotation-vector rate,
// rad/s × ANGVEL_PER_RADPS, so ±32767 is ±~31.999 rad/s, with 1/1024 rad/s resolution.
export const ANGVEL_PER_RADPS = 1024;

const clampI16 = (n) => (n > 32767 ? 32767 : n < -32768 ? -32768 : n);
// Round half away from zero (mirrors predict.mjs rdiv) so quantization is deterministic and odd.
const iround = (x) => (x >= 0 ? Math.round(x) : -Math.round(-x));
export const quantAngVel = (radps) => clampI16(iround(radps * ANGVEL_PER_RADPS));
export const dequantAngVel = (code) => code / ANGVEL_PER_RADPS;

export const Class = Object.freeze({
	unset: 0, avatar: 1, trackedPart: 2, persona: 3, prop: 4,
	camera: 5, light: 6, node: 7, command: 128,
});
const CLASS_BYTES = new Set(Object.values(Class));

const viewOf = (bytes) => new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);

/** Decode a >=100-byte Uint8Array into a packet (pos/hlc as BigInt). */
export function decode(bytes) {
	const dv = viewOf(bytes);
	const i16 = (o) => dv.getInt16(o, true);
	const i64 = (o) => dv.getBigInt64(o, true);
	return {
		gid: dv.getUint32(OFF.GID, true),
		posUm: [i64(OFF.POS), i64(OFF.POS + 8), i64(OFF.POS + 16)],
		vel: [i16(OFF.VEL), i16(OFF.VEL + 2), i16(OFF.VEL + 4)],
		accel: [i16(OFF.ACCEL), i16(OFF.ACCEL + 2), i16(OFF.ACCEL + 4)],
		hlc: dv.getBigUint64(OFF.HLC, true),
		classOwner: dv.getUint32(OFF.CLASS_OWNER, true),
		subIndex: dv.getUint32(OFF.SUB_INDEX, true),
		rot: [i16(OFF.ROT), i16(OFF.ROT + 2), i16(OFF.ROT + 4)],
		angVel: [i16(OFF.ANGVEL), i16(OFF.ANGVEL + 2), i16(OFF.ANGVEL + 4)],
		payload: bytes.slice(PAYLOAD_OFFSET, PAYLOAD_OFFSET + PAYLOAD_LEN),
		// A prop's island tick (net/entity_prop_payload.mjs); 0 when the sender does not stamp it.
		tick: readPropPayload(bytes.subarray(0, SIZE))?.tick ?? 0n,
	};
}

/** Encode a packet to a fresh 100-byte Uint8Array. Senders zero the two reserved tail bytes. */
export function encode(p) {
	const b = new Uint8Array(SIZE);
	const dv = new DataView(b.buffer);
	dv.setUint32(OFF.GID, p.gid >>> 0, true);
	dv.setBigInt64(OFF.POS, BigInt(p.posUm[0]), true);
	dv.setBigInt64(OFF.POS + 8, BigInt(p.posUm[1]), true);
	dv.setBigInt64(OFF.POS + 16, BigInt(p.posUm[2]), true);
	dv.setInt16(OFF.VEL, p.vel[0], true);
	dv.setInt16(OFF.VEL + 2, p.vel[1], true);
	dv.setInt16(OFF.VEL + 4, p.vel[2], true);
	dv.setInt16(OFF.ACCEL, p.accel[0], true);
	dv.setInt16(OFF.ACCEL + 2, p.accel[1], true);
	dv.setInt16(OFF.ACCEL + 4, p.accel[2], true);
	dv.setBigUint64(OFF.HLC, BigInt(p.hlc), true);
	dv.setUint32(OFF.CLASS_OWNER, p.classOwner >>> 0, true);
	dv.setUint32(OFF.SUB_INDEX, p.subIndex >>> 0, true);
	dv.setInt16(OFF.ROT, p.rot[0], true);
	dv.setInt16(OFF.ROT + 2, p.rot[1], true);
	dv.setInt16(OFF.ROT + 4, p.rot[2], true);
	if (p.payload) b.set(p.payload.subarray(0, PAYLOAD_LEN), PAYLOAD_OFFSET);
	// Angular velocity overlays the payload's first slot after any raw payload bytes are laid down.
	if (p.angVel) {
		dv.setInt16(OFF.ANGVEL, p.angVel[0], true);
		dv.setInt16(OFF.ANGVEL + 2, p.angVel[1], true);
		dv.setInt16(OFF.ANGVEL + 4, p.angVel[2], true);
	}
	return b;
}

/** (class, owner) from classOwner, or null when the class byte is unlisted (drop the packet). */
export function splitClassOwner(w) {
	w = w >>> 0;
	const cls = w >>> 24;
	if (!CLASS_BYTES.has(cls)) return null;
	return { cls, owner: w & 0xffffff };
}

export const COMMAND_DATA_LEN = 78;

/** A command's sub_index: low 16 bits = type, high 16 bits = used bytes (<= 78), else null. */
export function splitCommandSubIndex(w) {
	w = w >>> 0;
	const used = w >>> 16;
	if (used <= COMMAND_DATA_LEN) return { type: w & 0xffff, used };
	return null;
}

// ── authority request/reply framing (the gateway's WT datagram; big-endian, unlike the packet) ──

export const Op = Object.freeze({ GRAB: 0, TAKE: 1, STATE: 2, RELEASE: 3, RESET: 4 });
// REDIRECT (5) is a netphysd-level outcome above the carved 0..3 space: the node reached is not this
// island's owner, so the client re-resolves the owner endpoint from discovery and reconnects there.
export const Outcome = Object.freeze({ COMMITTED: 0, DENIED: 1, CONFLICT: 2, ERR: 3, REDIRECT: 5 });
/** An outcome's name, e.g. "DENIED"; "?" for a code the wire does not define. */
export const outcomeName = (outcome) => Object.keys(Outcome).find((name) => Outcome[name] === outcome) ?? "?";

/** 13-byte request: action u8, then zone/gid/player as big-endian u32. */
export function encodeRequest(action, zone, gid, player) {
	const b = new Uint8Array(13);
	const dv = new DataView(b.buffer);
	dv.setUint8(0, action & 0xff);
	dv.setUint32(1, zone >>> 0, false);
	dv.setUint32(5, gid >>> 0, false);
	dv.setUint32(9, player >>> 0, false);
	return b;
}

export const REPLY_SIZE = 5;

/** Reply: outcome u8 + gid big-endian u32. */
export function decodeReply(bytes) {
	const dv = viewOf(bytes);
	return { outcome: dv.getUint8(0), gid: bytes.length >= 5 ? dv.getUint32(1, false) : 0 };
}
