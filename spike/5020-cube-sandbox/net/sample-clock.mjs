// When each cube last got an authoritative sample, so the renderer can tell how many ticks to
// dead-reckon past it. Lives here, not in index.html, so node can test it.

export class SampleClock {
	constructor() { this.sampledAtMs = new Map(); }

	static key(_zone, gid) { return String(gid >>> 0); }

	record(zone, gid, nowMs) { this.sampledAtMs.set(SampleClock.key(zone, gid), nowMs); }

	// Whole ticks since the last sample, clamped to [0, maxTicks]; a cube never sampled reads as stale.
	lagTicks(zone, gid, nowMs, tickMs, maxTicks) {
		const sampledAt = this.sampledAtMs.get(SampleClock.key(zone, gid)) ?? 0;
		return Math.min(maxTicks, Math.max(0, Math.round((nowMs - sampledAt) / tickMs)));
	}
}
