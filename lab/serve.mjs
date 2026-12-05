// serve.mjs <root> <host> <port> -- a static file server for the cube-sandbox page, on Node 22 with no
// npm packages. It serves files under <root> only, never a directory listing, and never caches, so a
// page swap (lab.sh page) is live on the next load.
import { createServer } from "node:http";
import { readFile, stat } from "node:fs/promises";
import { extname, join, normalize, resolve, sep } from "node:path";

const [root = ".", host = "127.0.0.1", port = "8080"] = process.argv.slice(2);
const base = resolve(root);
const TYPES = {
	".html": "text/html; charset=utf-8",
	".js": "text/javascript; charset=utf-8",
	".mjs": "text/javascript; charset=utf-8",
	".css": "text/css; charset=utf-8",
	".json": "application/json; charset=utf-8",
	".svg": "image/svg+xml",
	".png": "image/png",
	".wasm": "application/wasm",
	".md": "text/markdown; charset=utf-8",
	".txt": "text/plain; charset=utf-8",
};

async function fileFor(urlPath) {
	const decoded = decodeURIComponent(urlPath.split("?")[0]);
	const candidate = resolve(base, "." + normalize("/" + decoded));
	if (candidate !== base && !candidate.startsWith(base + sep)) return null;
	const info = await stat(candidate).catch(() => null);
	if (info?.isDirectory()) return fileFor(join(decoded, "index.html"));
	return info?.isFile() ? candidate : null;
}

createServer(async (request, response) => {
	const path = await fileFor(request.url ?? "/").catch(() => null);
	if (!path || (request.method !== "GET" && request.method !== "HEAD")) {
		response.writeHead(path ? 405 : 404, { "content-type": "text/plain" }).end(path ? "method" : "not found");
		return;
	}
	const body = await readFile(path);
	response.writeHead(200, {
		"content-type": TYPES[extname(path)] ?? "application/octet-stream",
		"cache-control": "no-store",
	});
	response.end(request.method === "HEAD" ? undefined : body);
}).listen(Number(port), host, () => console.log(`serving ${base} on http://${host}:${port}/`));
