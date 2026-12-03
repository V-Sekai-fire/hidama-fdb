// Gateway endpoint config for the WebTransport client. Kept tiny and overridable so the live
// GitHub-Pages client can be pointed at any netphys authority without editing the page: query params
// win over the baked defaults (?gw=https://host:port/zone&disc=https://host:port/cert-hash&zone=7777).
// The browser pins the authority's self-signed fz_ca leaf via serverCertificateHashes; rather than
// bake a constant that rotation would stale, the hash is fetched at connect time from the discovery
// endpoint. A manual ?cert=<base64url sha-256> still wins when given (trusted dev cert / no discovery).

const params = new URLSearchParams(globalThis.location?.search ?? "");

export const CONFIG = Object.freeze({
	// The netphys authority's WebTransport session path is /zone; a Fly deploy only swaps this host.
	url: params.get("gw") ?? "https://cube-sandbox.fly.dev/zone",
	// Discovery endpoint serving {"serverCertificateHashes":[{"algorithm","value"}]} for the pin.
	discoveryUrl: params.get("disc") ?? "https://cube-sandbox.fly.dev/cert-hash",
	// Optional manual pin; wins over discovery when set. Empty => fetch from discoveryUrl.
	certHashB64Url: params.get("cert") ?? "",
	zone: Number(params.get("zone") ?? 7777) >>> 0,
	// A cube maps 1:1 to a global id; gid 0 is reserved, so cube index i is gid i+1.
	gidOfCube: (i) => i + 1,
	cubeOfGid: (gid) => gid - 1,
});

// base64url (no padding) -> Uint8Array, for the serverCertificateHashes pin.
export function decodeCertHash(b64url) {
	if (!b64url) return null;
	const b64 = b64url.replace(/-/g, "+").replace(/_/g, "/") + "===".slice((b64url.length + 3) % 4);
	const bin = atob(b64);
	const out = new Uint8Array(bin.length);
	for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
	return out;
}

// Resolve the serverCertificateHashes to pin for a WebTransport connection. A manual ?cert= pin wins;
// otherwise the current leaf hash is fetched from the discovery endpoint so cert rotation needs no
// page edit. Returns an array of {algorithm, value: Uint8Array}, or null to connect with no pin
// (e.g. a Fly deploy fronted by a public CA, where discovery is absent and no manual pin is set).
export async function resolveCertHashes(config) {
	const manual = decodeCertHash(config.certHashB64Url);
	if (manual) return [{ algorithm: "sha-256", value: manual }];
	if (!config.discoveryUrl) return null;
	try {
		// Bound the fetch: a hung discovery endpoint must not wedge connect() on "connecting" forever.
		const ctl = new AbortController();
		const timer = setTimeout(() => ctl.abort(), 2500);
		const resp = await fetch(config.discoveryUrl, { cache: "no-store", signal: ctl.signal }).finally(() => clearTimeout(timer));
		const j = await resp.json();
		const list = Array.isArray(j.serverCertificateHashes) ? j.serverCertificateHashes : [];
		const hashes = [];
		for (const h of list) {
			const value = decodeCertHash(h?.value);
			if (value) hashes.push({ algorithm: h?.algorithm ?? "sha-256", value });
		}
		return hashes.length ? hashes : null;
	} catch (_e) {
		return null; // discovery unreachable: connect unpinned and let the handshake decide
	}
}
