// The client's side of the grab/release conversation with the authority: which cubes this tab holds,
// the watchdog on each unanswered GRAB, the RELEASE resend, and what a reply does. Pure of the DOM and
// of real timers so node can drive it with a fake clock; index.html supplies the transport, the UI hook
// and the timers.
//
// Replies carry only (outcome, gid), no request id. So each gid keeps the requests still owed a reply,
// oldest first, and a reply answers the oldest one. A request given up on stays in the line as
// abandoned: its late reply is then consumed by it and cannot be mistaken for a newer request's. A
// reply with nothing owed is a duplicate or a stray and is ignored.

import { Op, Outcome } from "./entity-packet.mjs";

const RELEASE_MAX_ATTEMPTS = 5;
const OWED_LIMIT = 8; // bounds the line for a gid whose replies never come

export class GrabSession {
	constructor({ send, onRevert, replyTimeoutMs, now = () => performance.now(), setTimer = setTimeout, clearTimer = clearTimeout }) {
		this.send = send; // (op, gid) -> void
		this.onRevert = onRevert; // (gid, reason) -> void; reason is "timeout" or "refused"
		this.replyTimeoutMs = replyTimeoutMs;
		this.now = now;
		this.setTimer = setTimer;
		this.clearTimer = clearTimer;
		this.mine = new Set(); // gids this tab holds and streams upstream
		this.owed = new Map(); // gid -> requests awaiting a reply, oldest first
	}

	isHeld(gid) { return this.mine.has(gid); }
	heldGids() { return [...this.mine]; }

	owe(gid, request) {
		const line = this.owed.get(gid) ?? [];
		line.push(request);
		if (line.length > OWED_LIMIT) this.settle(line.shift());
		this.owed.set(gid, line);
	}

	settle(request) { if (request.timer !== undefined) this.clearTimer(request.timer); request.abandoned = true; }

	grab(gid) {
		// A RELEASE still owed is overtaken by this GRAB: stop resending it, but keep its place in line.
		for (const request of this.owed.get(gid) ?? []) if (request.op === Op.RELEASE) request.abandoned = true;
		const request = { op: Op.GRAB, abandoned: false };
		this.mine.add(gid);
		this.owe(gid, request);
		this.send(Op.GRAB, gid);
		// Datagrams are unreliable: with no reply in time the grab is let go rather than freezing a live
		// scene. Only the newest GRAB may revert, or an old watchdog would undo a regrab.
		request.timer = this.setTimer(() => {
			request.timer = undefined;
			const wasLatest = this.owed.get(gid)?.findLast((r) => r.op === Op.GRAB) === request;
			request.abandoned = true;
			if (wasLatest && this.mine.has(gid)) this.revert(gid, "timeout");
		}, this.replyTimeoutMs);
	}

	release(gid, linkUp) {
		if (this.mine.has(gid) && linkUp) {
			this.owe(gid, { op: Op.RELEASE, abandoned: false, sentAtMs: this.now(), attempts: 1 });
			this.send(Op.RELEASE, gid);
		}
		this.mine.delete(gid);
	}

	revert(gid, reason) { this.mine.delete(gid); this.onRevert(gid, reason); }

	onReply(reply) {
		const request = this.owed.get(reply.gid)?.shift();
		if (!request) return;
		const wasAbandoned = request.abandoned;
		this.settle(request);
		if (wasAbandoned || request.op !== Op.GRAB) return; // a RELEASE reply, whatever its outcome, is the ack
		if (reply.outcome !== Outcome.COMMITTED && this.mine.has(reply.gid)) this.revert(reply.gid, "refused");
	}

	// Called from the page's interval: send again every RELEASE that has gone unanswered a full timeout.
	// A reply to any copy acks it: COMMITTED, or DENIED because an earlier copy already cleared the hold.
	tick(nowMs) {
		for (const [gid, line] of this.owed) {
			for (const request of line) {
				if (request.op !== Op.RELEASE || request.abandoned) continue;
				if (nowMs - request.sentAtMs < this.replyTimeoutMs) continue;
				if (request.attempts >= RELEASE_MAX_ATTEMPTS) { request.abandoned = true; continue; }
				request.attempts++;
				request.sentAtMs = nowMs;
				this.send(Op.RELEASE, gid);
			}
		}
	}

	// The authority is gone: local holds and anything owed a reply mean nothing now.
	loseAuthority() {
		this.mine.clear();
		for (const line of this.owed.values()) for (const request of line) this.settle(request);
		this.owed.clear();
	}
}
