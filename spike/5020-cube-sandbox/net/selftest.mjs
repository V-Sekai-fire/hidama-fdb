// Offline port-correctness checks for the EntityPacket codec + the Makima predictor.
// Run: node net/selftest.mjs   (no browser, no server, no FDB).
import assert from "node:assert/strict";
import * as EP from "./entity-packet.mjs";
import { dispUm, predictPosUm } from "./predict.mjs";

let pass = 0;
const ok = (c, m) => { assert.ok(c, m); console.log("  ok:", m); pass++; };

// 1. class/owner + command sub_index — the #guard vectors in EntityPacket.lean
{
	const a = EP.splitClassOwner(0x80000009);
	ok(a && a.cls === EP.Class.command && a.owner === 9, "splitClassOwner 0x80000009 -> (command, 9)");
	ok(EP.splitClassOwner(0x09000001) === null, "splitClassOwner 0x09000001 -> null (unlisted class)");
	const c = EP.splitCommandSubIndex(0x004e0065);
	ok(c && c.type === 101 && c.used === 78, "splitCommandSubIndex 0x004E0065 -> (101, 78)");
	ok(EP.splitCommandSubIndex(0x004f0065) === null, "splitCommandSubIndex 0x004F0065 -> null (used > 78)");
}

// 2. codec round-trip (decode(encode p) == p) + reserved tail zeroed
{
	const p = {
		gid: 42, posUm: [1234567890123n, -9999n, 1n],
		vel: [100, -200, 32767], accel: [-1, 2, -1000],
		hlc: (123456n << 16n) | 7n, classOwner: (EP.Class.node << 24) | 0x010203,
		subIndex: 9, rot: [10, -20, 30], payload: new Uint8Array(EP.PAYLOAD_LEN).fill(0xab),
	};
	const b = EP.encode(p);
	ok(b.length === EP.SIZE, "encode -> 100 bytes");
	const q = EP.decode(b);
	ok(
		q.gid === p.gid && q.posUm[0] === p.posUm[0] && q.posUm[1] === p.posUm[1] && q.posUm[2] === p.posUm[2] &&
		q.vel[2] === 32767 && q.accel[2] === -1000 && q.hlc === p.hlc &&
		q.classOwner === (p.classOwner >>> 0) && q.subIndex === 9 && q.rot[1] === -20 &&
		q.payload[0] === 0xab && q.payload.length === EP.PAYLOAD_LEN,
		"decode(encode(p)) == p",
	);
	ok(b[98] === 0 && b[99] === 0, "reserved tail bytes zeroed");
}

// 3. request/reply framing (big-endian)
{
	const r = EP.encodeRequest(EP.Op.GRAB, 7, 101, 202);
	ok(r.length === 13 && r[0] === 0 && r[4] === 7 && r[8] === 101 && r[12] === 202,
		"encodeRequest GRAB zone=7 gid=101 player=202 (big-endian)");
	const rep = new Uint8Array([EP.Outcome.CONFLICT, 0, 0, 0, 101]);
	const d = EP.decodeReply(rep);
	ok(d.outcome === EP.Outcome.CONFLICT && d.gid === 101, "decodeReply -> (CONFLICT, 101)");
}

// 4. predictor: zero displacement, and the constant-velocity cap (dispUm const-max == vmax*lag)
{
	for (const lag of [1, 2, 6, 30, 255]) for (const vmax of [500000, 1000000]) {
		ok(dispUm(0, 0, 0, 0, lag, vmax) === 0n, `dispUm zero (lag=${lag}) == 0`);
		ok(dispUm(32767, 32767, 32767, 32767, lag, vmax) === BigInt(vmax) * BigInt(lag),
			`dispUm const-max (lag=${lag}, vmax=${vmax}) == vmax*lag`);
	}
}

// 5. odd-symmetry over the spec's exact predictVectors LCG: dispUm(-v..) == -dispUm(v..)
{
	const MASK = (1n << 64n) - 1n;
	let x = 0x9e3779b97f4a7c15n;
	const lags = [1, 2, 6, 30, 255, 7, 100];
	const vmaxs = [500000, 166667, 1000000, 333333];
	let checked = 0;
	for (let i = 0; i < 200; i++) {
		const v = [];
		for (let j = 0; j < 4; j++) {
			x = (x * 6364136223846793005n + 1442695040888963407n) & MASK;
			const raw = Number((x >> 33n) % 65535n) - 32767;
			const pick = (x >> 20n) % 16n;
			v.push(pick === 0n ? 32767 : pick === 1n ? -32767 : pick === 2n ? 0 : raw);
		}
		const lag = lags[i % lags.length];
		const vmax = vmaxs[Math.floor(i / 7) % vmaxs.length];
		const d = dispUm(v[0], v[1], v[2], v[3], lag, vmax);
		const dn = dispUm(-v[0], -v[1], -v[2], -v[3], lag, vmax);
		assert.ok(dn === -d, `odd-symmetry failed at i=${i}: ${dn} != ${-d}`);
		checked++;
	}
	ok(checked === 200, `odd-symmetry holds over ${checked} predictVectors inputs`);
}

// 6. predictPosUm saturates to Int64
ok(
	predictPosUm(9223372036854775807n, 32767, 32767, 32767, 32767, 255, 1000000) === 9223372036854775807n,
	"predictPosUm saturates to I64_MAX",
);

console.log(`\nALL ${pass} CHECKS PASSED`);
