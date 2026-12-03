// WebTransport client to the fdbserver netphys authority (S0). Datagrams only: the client sends
// 13-byte GRAB/TAKE/RELEASE requests and receives two datagram kinds back, told apart by length —
// a 100-byte EntityPacket on the STATE feed, or a 5-byte authority reply to a request. The fz_ca
// self-signed leaf is pinned with serverCertificateHashes, so no public CA is needed.

import { SIZE, Class, decode, decodeReply, encode, encodeRequest } from "./entity-packet.mjs";
import { resolveCertHashes } from "./config.mjs";

export const Status = Object.freeze({ down: "down", connecting: "connecting", reconnecting: "reconnecting", up: "up" });

// Sort an incoming datagram to the right handler purely by its length (the wire has no tag byte).
export function routeDatagram(bytes, handlers) {
	if (bytes.length >= SIZE) handlers.onState?.(decode(bytes));
	else if (bytes.length >= 5) handlers.onReply?.(decodeReply(bytes));
}

export class NetphysClient {
	constructor(config, handlers = {}) {
		this.config = config;
		this.handlers = handlers;
		this.transport = null;
		this.writer = null;
		this.status = Status.down;
		this.closed = false;
		this.attempt = 0;      // consecutive failed attempts; drives the backoff and the "attempt N" banner
		this.retryTimer = null;
	}

	setStatus(s) { this.status = s; this.handlers.onStatus?.(s); }

	// Exponential backoff: 500 ms, 1 s, 2 s, 4 s, … capped at 30 s, plus up to +25% jitter so clients
	// returning after a redeploy don't retry in lockstep. Retries continue at the cap indefinitely.
	backoffMs() {
		const BASE = 500, CAP = 30000;
		const delay = Math.min(CAP, BASE * 2 ** this.attempt);
		return delay + Math.floor(Math.random() * delay * 0.25);
	}

	async connect() {
		if (typeof WebTransport === "undefined") { this.setStatus(Status.down); return false; }
		this.setStatus(this.attempt === 0 ? Status.connecting : Status.reconnecting);
		try {
			// Re-fetched EVERY attempt: the fz_ca leaf rotates and a redeploy mints a new one, so a stale
			// pinned hash must never wedge reconnect.
			const hashes = await resolveCertHashes(this.config);
			const opts = hashes ? { serverCertificateHashes: hashes } : {};
			const wt = new WebTransport(this.config.url, opts);
			await wt.ready;
			this.transport = wt;
			this.writer = wt.datagrams.writable.getWriter();
			this.attempt = 0; // success: reset the backoff to base
			this.setStatus(Status.up);
			this.pumpDatagrams(wt.datagrams.readable);
			wt.closed.catch(() => {}).finally(() => this.onDrop());
			return true;
		} catch (_e) { this.scheduleReconnect(); return false; }
	}

	async pumpDatagrams(readable) {
		const reader = readable.getReader();
		try {
			for (;;) {
				const { value, done } = await reader.read();
				if (done) break;
				if (value) routeDatagram(new Uint8Array(value), this.handlers);
			}
		} catch (_e) { /* reader torn down on drop */ }
	}

	onDrop() { this.scheduleReconnect(); }

	// Tear the dead session down and queue the next attempt with exponential backoff. The guard keeps a
	// single pending timer even when both the failed write and wt.closed report the same drop.
	scheduleReconnect() {
		this.transport = null; this.writer = null;
		if (this.closed || this.retryTimer) return;
		const delay = this.backoffMs();
		this.attempt++;
		this.setStatus(Status.reconnecting);
		this.retryTimer = setTimeout(() => { this.retryTimer = null; if (!this.closed) this.connect(); }, delay);
	}

	// Fire one GRAB/TAKE/RELEASE for a cube; drops silently when the link is down (toy-sim covers it).
	async send(action, gid, player) {
		if (!this.writer) return false;
		try { await this.writer.write(encodeRequest(action, this.config.zone, gid, player)); return true; }
		catch (_e) { this.onDrop(); return false; }
	}

	// Push the transform of a cube this session holds: a full 100-byte EntityPacket upstream. The
	// authority verifies the sender owns the gid (STATE op), commits it, and rebroadcasts on the feed.
	async sendState(gid, player, posUm, vel, rot) {
		if (!this.writer) return false;
		const bytes = encode({
			gid, posUm, vel, accel: [0, 0, 0], hlc: 0n,
			classOwner: (Class.prop << 24) | (player & 0xffffff), subIndex: 0, rot, payload: new Uint8Array(0),
		});
		try { await this.writer.write(bytes); return true; } catch (_e) { this.onDrop(); return false; }
	}

	async close() {
		this.closed = true;
		if (this.retryTimer) { clearTimeout(this.retryTimer); this.retryTimer = null; }
		try { await this.transport?.close(); } catch (_e) { /* already gone */ }
		this.transport = null; this.writer = null;
	}
}
