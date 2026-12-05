// Gates for offline assets: the page loads Babylon from vendor/, pinned by URL and SHA-256 in one
// manifest that the Pages workflow and the lab's prefetch both read, and loads no remote script. CI
// has no network and never sees the fetched files, so this checks the page against the manifest and
// leaves the bytes to tools/fetch-vendor.sh at deploy.
// Run: node net/offline-assets.mjs

import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { suite } from "./check.mjs";

const { test, run } = suite("offline assets");
const pageDirectory = fileURLToPath(new URL("..", import.meta.url));
const read = (relativePath) => readFileSync(join(pageDirectory, relativePath), "utf8");
const MANIFEST = "vendor/manifest.txt";

function manifestEntries() {
	return read(MANIFEST).split("\n").map((line) => line.trim()).filter((line) => line && !line.startsWith("#"))
		.map((line) => { const [sha256, path, url, ...extra] = line.split(/\s+/); return { sha256, path, url, extra }; });
}
const scriptSources = (html) => [...html.matchAll(/<script\b[^>]*\bsrc\s*=\s*["']([^"']+)["']/gi)].map((match) => match[1]);
const isRemote = (source) => /^[a-z][a-z0-9+.-]*:/i.test(source) || source.startsWith("//");
const pagePath = (source) => source.replace(/^\.\//, "");

test("the vendor manifest pins every file by an exact-version https URL and a SHA-256", () => {
	const entries = manifestEntries();
	assert.ok(entries.length > 0, "the manifest lists nothing");
	for (const entry of entries) {
		assert.match(entry.sha256, /^[0-9a-f]{64}$/, `bad sha256 for ${entry.path}`);
		assert.match(entry.path, /^vendor\/[A-Za-z0-9._-]+\/[A-Za-z0-9._-]+$/, `bad path ${entry.path}`);
		assert.match(entry.url, /^https:\/\/[^\s]+@\d+\.\d+\.\d+\//, `unpinned url ${entry.url}`);
		assert.deepEqual(entry.extra, [], `extra fields on ${entry.path}`);
	}
	assert.equal(new Set(entries.map((entry) => entry.path)).size, entries.length, "a path is listed twice");
});

test("every vendored package ships its license and notice", () => {
	const paths = new Set(manifestEntries().map((entry) => entry.path));
	for (const path of paths) {
		const packageDirectory = path.slice(0, path.lastIndexOf("/"));
		assert.ok(paths.has(`${packageDirectory}/license.md`), `${packageDirectory} has no license.md`);
		assert.ok(paths.has(`${packageDirectory}/NOTICE.md`), `${packageDirectory} has no NOTICE.md`);
	}
});

test("the page loads no remote script, and each vendor script it loads is in the manifest", () => {
	assert.ok(scriptSources('<script src="https://cdn.jsdelivr.net/npm/x@1.0.0/x.js"></script>').some(isRemote),
		"the planted CDN script was not flagged");
	const sources = scriptSources(read("index.html"));
	assert.deepEqual(sources.filter(isRemote), [], "the page loads a remote script");
	const listed = new Set(manifestEntries().map((entry) => entry.path));
	const vendored = sources.map(pagePath).filter((path) => path.startsWith("vendor/"));
	assert.ok(vendored.some((path) => path.endsWith("/babylon.js")), "Babylon is not loaded from vendor/");
	for (const path of vendored) assert.ok(listed.has(path), `${path} is not in the manifest`);
});

test("the fetch script reads the manifest and is executable", () => {
	const script = "tools/fetch-vendor.sh";
	assert.ok(existsSync(join(pageDirectory, script)), `${script} is missing`);
	assert.ok(read(script).includes(MANIFEST), `${script} does not read ${MANIFEST}`);
	assert.ok(statSync(join(pageDirectory, script)).mode & 0o100, `${script} is not executable`);
});

test("the page's module script parses", () => {
	const modules = [...read("index.html").matchAll(/<script type="module">([\s\S]*?)<\/script>/g)].map((match) => match[1]);
	assert.equal(modules.length, 1);
	const file = join(mkdtempSync(join(tmpdir(), "cube-sandbox-")), "page.mjs");
	writeFileSync(file, modules[0]);
	execFileSync(process.execPath, ["--check", file], { stdio: "pipe" });
});

await run();
