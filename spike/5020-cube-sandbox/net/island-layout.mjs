// STOPGAP until PR E sends world origins. netphysd's wire positions are island-local, so every island
// would draw at the origin. The page places islands on screen only: a square grid in zone order, which
// ?islands= can fix. Pushes subtract the offset again, so the wire never sees it. Drop this with PR E.

export const ISLAND_SPACING_M = 4;

/** zone -> [x, y, z] screen offset in metres, canonical frame (x and z horizontal). */
export function islandLayout(zones, order = null) {
	const listed = [...new Set(order ?? [])];
	const rest = [...new Set(zones)].filter((zone) => !listed.includes(zone)).sort((a, b) => a - b);
	const slots = [...listed, ...rest];
	const columns = Math.max(1, Math.ceil(Math.sqrt(slots.length)));
	const rows = Math.max(1, Math.ceil(slots.length / columns));
	const centred = (index, count) => (index - (count - 1) / 2) * ISLAND_SPACING_M;
	return new Map(slots.map((zone, slot) => [zone, [centred(slot % columns, columns), 0, centred(Math.floor(slot / columns), rows)]]));
}
