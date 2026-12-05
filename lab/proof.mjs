// proof.mjs <scenario> [options] -- drive Windows Edge over the Chrome DevTools Protocol against the lab
// page, on Node 22 with no npm packages (built-in fetch and WebSocket). WSL's mirrored networking
// shares 127.0.0.1 with Windows, so Edge reaches the lab and this script reaches Edge's debug port.
//
//   play   increment 1b: window A throws, window B sees it move; window B joins late (after the cubes
//          rest) and is checked for what it shows; then B throws and A sees it move.
//
// Options: --url <page url> (required), --out <dir> for screenshots and the JSON result,
//          --headless to run Edge headless (the proof), --keep to leave the windows open.
import { execFileSync, spawn } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const EDGE = "/mnt/c/Program Files (x86)/Microsoft/Edge/Application/msedge.exe";
// Edge keeps its profiles in the Windows temp dir, read at run time so that no account name is written here.
const edgeProfile = (name) => `${execFileSync("/mnt/c/Windows/System32/cmd.exe", ["/d", "/c", "echo", "%TEMP%"],
	{ cwd: "/mnt/c", encoding: "utf8" }).trim()}\\hidama-lab-edge-${name}`;
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const stamp = () => new Date().toISOString().slice(11, 23);
const log = (...parts) => console.error(stamp(), ...parts);

class Cdp {
	static async open(port, timeoutMs = 20000) {
		const deadline = Date.now() + timeoutMs;
		for (;;) {
			try {
				const targets = await (await fetch(`http://127.0.0.1:${port}/json/list`)).json();
				const page = targets.find((t) => t.type === "page" && t.url.startsWith("http://127.0.0.1"));
				if (page) return await new Cdp().connect(page.webSocketDebuggerUrl);
			} catch { /* Edge is still starting */ }
			if (Date.now() > deadline) throw new Error(`no lab page on debug port ${port}`);
			await sleep(250);
		}
	}
	connect(url) {
		this.next = 1;
		this.pending = new Map();
		this.socket = new WebSocket(url);
		this.socket.onmessage = (message) => {
			const reply = JSON.parse(message.data);
			const waiter = this.pending.get(reply.id);
			if (!waiter) return;
			this.pending.delete(reply.id);
			reply.error ? waiter.reject(new Error(reply.error.message)) : waiter.resolve(reply.result);
		};
		return new Promise((resolve, reject) => {
			this.socket.onopen = () => resolve(this);
			this.socket.onerror = () => reject(new Error(`cannot open ${url}`));
		});
	}
	send(method, params = {}) {
		const id = this.next++;
		this.socket.send(JSON.stringify({ id, method, params }));
		return new Promise((resolve, reject) => this.pending.set(id, { resolve, reject }));
	}
	async eval(expression) {
		const result = await this.send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true });
		if (result.exceptionDetails) throw new Error(result.exceptionDetails.exception?.description ?? "eval failed");
		return result.result.value;
	}
	close() { this.socket.close(); }
}

// What a window shows: the authority status line and every cube's visibility and drawn position.
const PROBE = `(() => {
	const scene = BABYLON.Engine.LastCreatedScene, engine = scene.getEngine();
	const canvas = engine.getRenderingCanvas(), rect = canvas.getBoundingClientRect();
	const viewport = scene.activeCamera.viewport.toGlobal(engine.getRenderWidth(), engine.getRenderHeight());
	const scale = rect.width / engine.getRenderWidth();
	const cubes = scene.meshes.filter((m) => /^cube\\d+$/.test(m.name)).map((m) => {
		const p = BABYLON.Vector3.Project(m.getAbsolutePosition(), BABYLON.Matrix.Identity(), scene.getTransformMatrix(), viewport);
		return { name: m.name, visible: m.isVisible, held: m.metadata?.held ?? null, pos: [m.position.x, m.position.y, m.position.z].map((v) => +v.toFixed(3)),
			screen: [rect.left + p.x * scale, rect.top + p.y * scale] };
	});
	return { status: document.body.innerText.match(/authority[^\\n]*|connecting[^\\n]*/)?.[0] ?? "", cubes };
})()`;

async function launch(name, port, url, headless) {
	const args = [`--remote-debugging-port=${port}`, `--user-data-dir=${edgeProfile(name)}`, "--no-first-run",
		"--no-default-browser-check", "--disable-features=msEdgeSidebarV2", "--window-size=960,760", "--new-window",
		// Both windows must keep rendering and sending: an occluded or background window is throttled.
		"--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding",
		"--disable-background-timer-throttling", `--window-position=${name === "a" ? 0 : 970},0`];
	if (headless) args.push("--headless=new", '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1');
	spawn(EDGE, [...args, url], { detached: true, stdio: "ignore" }).unref();
	const cdp = await Cdp.open(port);
	await cdp.send("Runtime.enable");
	await cdp.send("Page.enable");
	return cdp;
}

async function waitOnline(cdp, name, timeoutMs = 20000) {
	const deadline = Date.now() + timeoutMs;
	for (;;) {
		const view = await cdp.eval(PROBE).catch(() => null);
		if (view?.status.startsWith("authority online")) return view;
		if (Date.now() > deadline) throw new Error(`${name} not online: ${view?.status}`);
		await sleep(250);
	}
}

async function mouse(cdp, type, [x, y]) {
	await cdp.send("Input.dispatchMouseEvent", { type, x, y, button: "left", buttons: type === "mouseReleased" ? 0 : 1, clickCount: 1 });
}

// Grab a visible cube, drag it along a short arc and let go: the page streams the drag velocity, so the
// release is a throw. Returns the cube's name.
async function throwCube(cdp, name) {
	const view = await cdp.eval(PROBE);
	const free = (c) => c.visible && !c.held;
	const cube = view.cubes.find((c) => free(c) && c.name === name) ?? view.cubes.find(free);
	if (!cube) throw new Error("no visible, unheld cube to throw");
	let [x, y] = cube.screen;
	await mouse(cdp, "mousePressed", [x, y]);
	for (let step = 0; step < 8; step++) {
		x += 18;
		y -= 6;
		await mouse(cdp, "mouseMoved", [x, y]);
		await sleep(16);
	}
	await mouse(cdp, "mouseReleased", [x, y]);
	await sleep(300);
	const outcome = (await cdp.eval(PROBE)).status.match(/COMMITTED|DENIED|CONFLICT|ERR/g)?.at(-1) ?? "no reply";
	log("throw", cube.name, outcome);
	return cube.name;
}

async function watchMotion(cdp, cubeName, ms) { // the largest drawn displacement of one cube over ms
	const start = (await cdp.eval(PROBE)).cubes.find((c) => c.name === cubeName);
	let moved = 0, visible = start?.visible ?? false;
	const deadline = Date.now() + ms;
	while (Date.now() < deadline) {
		const now = (await cdp.eval(PROBE)).cubes.find((c) => c.name === cubeName);
		visible ||= now.visible;
		moved = Math.max(moved, Math.hypot(...now.pos.map((v, i) => v - start.pos[i])));
		await sleep(50);
	}
	return { cube: cubeName, visibleInWatcher: visible, movedM: +moved.toFixed(3) };
}

async function screenshot(cdp, path) {
	const shot = await cdp.send("Page.captureScreenshot", { format: "png" });
	writeFileSync(path, Buffer.from(shot.data, "base64"));
}

async function play({ url, out, headless, keep }) {
	const result = { url, startedAt: new Date().toISOString() };
	const a = await launch("a", 9231, url, headless);
	result.aOnline = (await waitOnline(a, "A")).status;
	await sleep(2500); // the world settles in about a second
	let view = await a.eval(PROBE);
	result.aVisibleCubesAtStart = view.cubes.filter((c) => c.visible).length;
	if (result.aVisibleCubesAtStart === 0) { // nothing drawn yet: ask the authority to re-init the world
		await a.eval(`document.getElementById("reset").click()`);
		result.aNeededReset = true;
		await sleep(2500);
	}
	const firstThrow = await throwCube(a, "cube5");
	log("A threw", firstThrow);
	await sleep(4000); // let it come to rest before B joins
	const b = await launch("b", 9232, url, headless);
	result.bOnline = (await waitOnline(b, "B")).status;
	await sleep(3000);
	view = await b.eval(PROBE);
	result.lateJoinerVisibleCubes = view.cubes.filter((c) => c.visible).length;
	await screenshot(b, join(out, "b-late-join.png"));
	log("B joined late and draws", result.lateJoinerVisibleCubes, "cubes");
	const watchB = watchMotion(b, "cube9", 4000);
	await sleep(300);
	const secondThrow = await throwCube(a, "cube9");
	result.aThrowSeenByB = { thrown: secondThrow, ...(await watchB) };
	view = await b.eval(PROBE);
	result.lateJoinerVisibleCubesAfterMotion = view.cubes.filter((c) => c.visible).length;
	if (result.lateJoinerVisibleCubesAfterMotion < 16) { // the second remedy for a late joiner: RESET
		await b.eval(`document.getElementById("reset").click()`);
		await sleep(3000);
		result.lateJoinerVisibleCubesAfterReset = (await b.eval(PROBE)).cubes.filter((c) => c.visible).length;
	}
	for (const candidate of ["cube12", "cube13", "cube14"]) { // a cube another session holds is DENIED: try the next
		const watchA = watchMotion(a, candidate, 4000);
		await sleep(300);
		const thirdThrow = await throwCube(b, candidate);
		result.bThrowSeenByA = { thrown: thirdThrow, ...(await watchA) };
		if (thirdThrow === candidate && result.bThrowSeenByA.movedM > 0.05) break;
	}
	await screenshot(a, join(out, "a.png"));
	await screenshot(b, join(out, "b.png"));
	result.pass = result.aThrowSeenByB.movedM > 0.05 && result.bThrowSeenByA.movedM > 0.05;
	writeFileSync(join(out, "play.json"), JSON.stringify(result, null, 1));
	console.log(JSON.stringify(result, null, 1));
	if (!keep) for (const cdp of [a, b]) await cdp.send("Browser.close").catch(() => {});
	a.close();
	b.close();
}

const [scenario, ...rest] = process.argv.slice(2);
const options = { headless: rest.includes("--headless"), keep: rest.includes("--keep") };
for (const key of ["url", "out"]) {
	const at = rest.indexOf(`--${key}`);
	if (at >= 0) options[key] = rest[at + 1];
}
options.out ??= ".";
mkdirSync(options.out, { recursive: true });
switch (scenario) {
	case "play":
		await play(options);
		break;
	case "probe": { // probe <debug-port> [cube to throw]: what an open window shows, after an optional throw
		const cdp = await Cdp.open(Number(rest[0]));
		if (rest[1] === "reset") await cdp.eval(`document.getElementById("reset").click()`);
		else if (rest[1]) log("threw", await throwCube(cdp, rest[1]));
		await sleep(rest[1] ? 1500 : 0);
		const view = await cdp.eval(PROBE);
		console.log(JSON.stringify({ status: view.status, visible: view.cubes.filter((c) => c.visible).length,
			cubes: view.cubes.map((c) => `${c.name}${c.visible ? "" : "(hidden)"} ${c.pos} @${c.screen.map(Math.round)}`) }, null, 1));
		cdp.close();
		break;
	}
	default:
		console.error("usage: proof.mjs play --url <page url> [--out dir] [--headless] [--keep]");
		process.exit(64);
}
