// proof.mjs <scenario> [options] -- drive the lab page with Playwright (the pinned playwright-core, which
// works offline) and act only through the page's WebMCP tools (net/webmcp.mjs). A test-only
// document.modelContext, installed before the page's own scripts, records the tools the page registers;
// nothing here ships with the page.
//
//   rtt    one player grabs and releases cubes; each grab_cube is timed from the call to the authority's
//          reply, which is the authority op round trip the player sees
//   play   two players: A throws and B sees the cube move; B joins late, after the cubes rest, and is
//          checked for what it draws; then B throws and A sees it move
//
// Options: --url <page url> (required), --out <dir> for screenshots and the JSON result, --keep to leave
// the browsers open, --engine chromium|edge:
//   chromium (default) headless Chromium on SwiftShader. WSLg's WAYLAND_DISPLAY and DISPLAY are removed:
//            with them ANGLE asks SwiftShader for a Wayland surface and the page loses WebGL.
//   edge     Windows Edge on the Windows GPU, reached over CDP through WSL's mirrored 127.0.0.1, with the
//            flags that keep a covered or background window rendering. Use it when frame timing matters.
// lab.sh proof sets LAB_PLAYWRIGHT_CORE and PLAYWRIGHT_BROWSERS_PATH from lab.env.
import { execFileSync, spawn } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import { join } from "node:path";

const { chromium } = createRequire(import.meta.url)(process.env.LAB_PLAYWRIGHT_CORE ?? "playwright-core");
const EDGE = "/mnt/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe";
// Edge keeps its profiles in the Windows temp dir, read at run time so that no account name is written here.
const edgeProfile = (name) => `${execFileSync("/mnt/c/Windows/System32/cmd.exe", ["/d", "/c", "echo", "%TEMP%"],
	{ cwd: "/mnt/c", encoding: "utf8" }).trim()}\\hidama-lab-edge-${name}`;
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const stamp = () => new Date().toISOString().slice(11, 23);
const log = (...parts) => console.error(stamp(), ...parts);

// Runs in the page before its scripts: record every WebMCP tool, and keep each WebTransport for getStats.
const INIT = () => {
	window.__webmcpTools = {};
	const recorder = { registerTool(tool) { window.__webmcpTools[tool.name] = tool; return Promise.resolve(); } };
	Object.defineProperty(document, "modelContext", { value: recorder, configurable: true });
	window.__labTransports = [];
	const Native = window.WebTransport;
	if (Native) window.WebTransport = class extends Native {
		constructor(...args) { super(...args); window.__labTransports.push(this); }
	};
};

async function callTool(page, name, input = {}) {
	return page.evaluate(async ([toolName, toolInput]) => {
		const tool = window.__webmcpTools[toolName];
		if (!tool) return { missing: toolName, registered: Object.keys(window.__webmcpTools) };
		const result = await tool.execute(toolInput, {});
		const text = result?.content?.[0]?.text ?? "";
		try { return { isError: !!result?.isError, value: JSON.parse(text) }; } catch { return { isError: !!result?.isError, value: text }; }
	}, [name, input]);
}
const getSpace = async (player) => (await callTool(player.page, "get_space")).value;

async function waitOnline(player, timeoutMs = 20000) {
	const deadline = Date.now() + timeoutMs;
	for (;;) {
		const space = await callTool(player.page, "get_space").catch(() => null);
		if (space?.value?.authorityOnline) return space.value;
		if (Date.now() > deadline) throw new Error(`${player.label}: authority never came online: ${JSON.stringify(space).slice(0, 200)}`);
		await sleep(250);
	}
}

// A late joiner on main draws nothing until something moves; RESET makes the authority send every cube.
async function ensureCubes(player, expected = 1) {
	let space = await getSpace(player);
	if (space.cubes.length >= expected) return { reset: false, cubes: space.cubes.length };
	await callTool(player.page, "reset_world");
	for (let i = 0; i < 20 && space.cubes.length < expected; i++) {
		await sleep(250);
		space = await getSpace(player);
	}
	return { reset: true, cubes: space.cubes.length };
}

// The largest drawn displacement of one cube (by gid) in a player's view over ms.
async function watchMotion(player, gid, ms) {
	const position = async () => (await getSpace(player)).cubes.find((cube) => cube.gid === gid)?.positionMetres ?? null;
	const start = await position();
	let moved = 0, drawn = !!start;
	const deadline = Date.now() + ms;
	while (Date.now() < deadline) {
		const now = await position();
		if (now && start) moved = Math.max(moved, Math.hypot(...now.map((v, i) => v - start[i])));
		drawn ||= !!now;
		await sleep(50);
	}
	return { gid, drawn, movedM: +moved.toFixed(3) };
}

async function throwFree(player, preferIndex, velocity = [1.0, 3.0, 0.0]) {
	const cubes = (await getSpace(player)).cubes.filter((cube) => cube.heldBy === null);
	const cube = cubes.find((entry) => entry.index === preferIndex) ?? cubes[0];
	if (!cube) throw new Error(`${player.label} draws no free cube`);
	const result = await callTool(player.page, "throw_cube", { cube: cube.index, velocity });
	log(player.label, "throw_cube", cube.index, JSON.stringify(result.value).slice(0, 80));
	return { index: cube.index, gid: cube.gid, ok: !result.isError };
}

class Lab {
	constructor(engine) { this.engine = engine; this.browsers = []; }

	async player(label, url) {
		let context;
		if (this.engine === "edge") { // one Edge instance per player, each with its own profile
			const port = 9231 + this.browsers.length;
			spawn(EDGE, [`--remote-debugging-port=${port}`, `--user-data-dir=${edgeProfile(label)}`, "--no-first-run",
				"--no-default-browser-check", "--disable-features=msEdgeSidebarV2", "--window-size=960,760", "--new-window",
				"--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding",
				"--disable-background-timer-throttling", `--window-position=${970 * this.browsers.length},0`, "about:blank"],
			{ detached: true, stdio: "ignore" }).unref();
			let browser;
			for (let i = 0; !browser; i++) {
				browser = await chromium.connectOverCDP(`http://127.0.0.1:${port}`).catch(async (error) => {
					if (i > 80) throw error;
					await sleep(250);
				});
			}
			this.browsers.push(browser);
			context = browser.contexts()[0];
		} else {
			if (!this.chromium) {
				const env = { ...process.env };
				delete env.DISPLAY;
				delete env.WAYLAND_DISPLAY;
				this.chromium = await chromium.launch({ headless: true, env,
					args: ["--enable-unsafe-swiftshader", "--use-angle=swiftshader", "--ignore-gpu-blocklist"] });
				this.browsers.push(this.chromium);
			}
			context = await this.chromium.newContext({ viewport: { width: 1100, height: 690 } });
		}
		await context.addInitScript(INIT);
		const page = context.pages()[0] ?? await context.newPage();
		page.on("pageerror", (error) => log(label, "page error:", error.message));
		await page.goto(url);
		return { label, page };
	}

	async close(keep) {
		if (keep) return;
		for (const browser of this.browsers) {
			// A browser reached over CDP only disconnects on close(); Edge itself is closed through CDP.
			if (this.engine === "edge") await (await browser.newBrowserCDPSession()).send("Browser.close").catch(() => {});
			await browser.close().catch(() => {});
		}
	}
}

async function rtt({ url, out, engine, keep }, cycles = 16) {
	const lab = new Lab(engine);
	const a = await lab.player("A", url);
	const result = { url, engine, startedAt: new Date().toISOString(), online: await waitOnline(a) };
	delete result.online.cubes;
	await callTool(a.page, "reset_world"); // a fresh world: a hold whose player left would keep a cube taken
	result.cubesAtStart = await ensureCubes(a, 16);
	const trips = [];
	for (let i = 0; i < cycles; i++) {
		const free = (await getSpace(a)).cubes.filter((cube) => cube.heldBy === null);
		const cube = free[i % Math.max(free.length, 1)];
		if (!cube) break;
		trips.push(await a.page.evaluate(async (index) => {
			const tools = window.__webmcpTools;
			const start = performance.now();
			const grabbed = await tools.grab_cube.execute({ cube: index }, {});
			const ms = performance.now() - start;
			await tools.release_cube.execute({ cube: index }, {});
			return { cube: index, ms: +ms.toFixed(2), reply: grabbed?.content?.[0]?.text ?? "" };
		}, cube.index));
		await sleep(250);
	}
	const committed = trips.filter((trip) => /COMMITTED/.test(trip.reply)).map((trip) => trip.ms).sort((x, y) => x - y);
	const at = (q) => committed[Math.min(committed.length - 1, Math.floor(q * committed.length))];
	result.grabRoundTripMs = { committed: committed.length, of: trips.length, min: committed[0], p50: at(0.5), p90: at(0.9), max: committed.at(-1) };
	result.quic = await a.page.evaluate(async () => Promise.all(window.__labTransports.map(async (wt) => {
		if (typeof wt.getStats !== "function") return { error: "no WebTransport.getStats" };
		const stats = await wt.getStats().catch((error) => ({ error: String(error) }));
		return stats.error ? stats : { smoothedRttMs: stats.smoothedRtt, minRttMs: stats.minRtt, rttVariationMs: stats.rttVariation };
	})));
	result.trips = trips;
	writeFileSync(join(out, "rtt.json"), JSON.stringify(result, null, 1));
	console.log(JSON.stringify({ ...result, trips: undefined }, null, 1));
	await lab.close(keep);
}

async function play({ url, out, engine, keep }) {
	const lab = new Lab(engine);
	const result = { url, engine, startedAt: new Date().toISOString() };
	const a = await lab.player("A", url);
	result.aOnline = (await waitOnline(a)).authorityOnline;
	await sleep(1500);
	result.aCubesAtStart = await ensureCubes(a, 16);
	result.aFirstThrow = await throwFree(a, 5);
	await sleep(4000); // let it come to rest before B joins
	const b = await lab.player("B", url);
	result.bOnline = (await waitOnline(b)).authorityOnline;
	await sleep(3000);
	result.lateJoinerCubes = (await getSpace(b)).cubes.length;
	await b.page.screenshot({ path: join(out, "b-late-join.png") });
	log("B joined late and draws", result.lateJoinerCubes, "cubes");
	const second = await throwFree(a, 9);
	result.aThrowSeenByB = { thrown: second, ...(await watchMotion(b, second.gid, 4000)) };
	result.lateJoinerCubesAfterMotion = (await getSpace(b)).cubes.length;
	if (result.lateJoinerCubesAfterMotion < 16) { // the second remedy for a late joiner: RESET
		await callTool(b.page, "reset_world");
		await sleep(3000);
		result.lateJoinerCubesAfterReset = (await getSpace(b)).cubes.length;
	}
	const third = await throwFree(b, 12);
	result.bThrowSeenByA = { thrown: third, ...(await watchMotion(a, third.gid, 4000)) };
	const [viewA, viewB] = [await getSpace(a), await getSpace(b)];
	const gaps = viewA.cubes.map((cube) => {
		const other = viewB.cubes.find((entry) => entry.gid === cube.gid);
		return other ? Math.hypot(...cube.positionMetres.map((v, i) => v - other.positionMetres[i])) : null;
	}).filter((gap) => gap !== null);
	result.agreement = { cubesInBoth: gaps.length, maxGapM: +Math.max(0, ...gaps).toFixed(3) };
	await a.page.screenshot({ path: join(out, "a.png") });
	await b.page.screenshot({ path: join(out, "b.png") });
	result.pass = result.aThrowSeenByB.movedM > 0.05 && result.bThrowSeenByA.movedM > 0.05;
	writeFileSync(join(out, "play.json"), JSON.stringify(result, null, 1));
	console.log(JSON.stringify(result, null, 1));
	await lab.close(keep);
}

const [scenario, ...rest] = process.argv.slice(2);
const options = { keep: rest.includes("--keep"), engine: "chromium" };
for (const key of ["url", "out", "engine"]) {
	const at = rest.indexOf(`--${key}`);
	if (at >= 0) options[key] = rest[at + 1];
}
options.out ??= ".";
mkdirSync(options.out, { recursive: true });
switch (scenario) {
	case "rtt":
		await rtt(options);
		break;
	case "play":
		await play(options);
		break;
	default:
		console.error("usage: proof.mjs rtt|play --url <page url> [--out dir] [--engine chromium|edge] [--keep]");
		process.exit(64);
}
