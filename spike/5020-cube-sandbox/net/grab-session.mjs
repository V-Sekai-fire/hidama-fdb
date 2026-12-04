// The client's side of the grab/release conversation with the authority: which cubes this tab holds,
// the watchdog on each unanswered GRAB, and what a reply does. Pure of the DOM and of real timers so
// node can drive it with a fake clock; index.html supplies the transport, the UI hook and the timers.

import { Op, Outcome } from "./entity-packet.mjs";

export class GrabSession {
	constructor({ send, onRevert, replyTimeoutMs, setTimer = setTimeout, clearTimer = clearTimeout }) {
		this.send = send; // (op, gid) -> void
		this.onRevert = onRevert; // (gid, reason) -> void; reason is "timeout" or "refused"
		this.replyTimeoutMs = replyTimeoutMs;
		this.setTimer = setTimer;
		this.clearTimer = clearTimer;
		this.mine = new Set(); // gids this tab holds and streams upstream
		this.replyWatch = new Map(); // gid -> watchdog timer for a pending grab reply
	}

	isHeld(gid) { return this.mine.has(gid); }
	heldGids() { return [...this.mine]; }

	grab(gid) {
		this.mine.add(gid);
		this.send(Op.GRAB, gid);
		// Datagrams are unreliable: with no reply in time the grab is let go rather than freezing a live scene.
		this.replyWatch.set(gid, this.setTimer(() => { this.replyWatch.delete(gid); this.revert(gid, "timeout"); }, this.replyTimeoutMs));
	}

	release(gid, linkUp) {
		if (this.mine.has(gid) && linkUp) this.send(Op.RELEASE, gid);
		this.mine.delete(gid);
	}

	revert(gid, reason) { this.mine.delete(gid); this.onRevert(gid, reason); }

	onReply(reply) {
		const watch = this.replyWatch.get(reply.gid);
		if (watch) { this.clearTimer(watch); this.replyWatch.delete(reply.gid); }
		if (reply.outcome !== Outcome.COMMITTED && this.mine.has(reply.gid)) this.revert(reply.gid, "refused");
	}

	// Called from the page's interval; the hook for work that must happen later than a call (resends).
	tick(_nowMs) {}

	// The authority is gone: local holds mean nothing now.
	loseAuthority() {
		this.mine.clear();
		for (const watch of this.replyWatch.values()) this.clearTimer(watch);
		this.replyWatch.clear();
	}
}
