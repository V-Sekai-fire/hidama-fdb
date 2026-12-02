// Gateway endpoint config for the WebTransport client. Kept tiny and overridable so S2 can point the
// live GitHub-Pages client at the Fly fdbserver without editing the page: query params win over the
// baked defaults (?gw=https://host:port/wt&cert=<base64url sha-256>&zone=7777). The cert hash is the
// fz_ca self-signed leaf's SHA-256 (base64url) that the browser pins via serverCertificateHashes;
// there is no public CA, so an empty hash means "pin nothing" (works only for a trusted dev cert).

const params = new URLSearchParams(globalThis.location?.search ?? "");

export const CONFIG = Object.freeze({
	// Default to the local S0 server; S2 flips this to the Fly dedicated-IP UDP endpoint.
	url: params.get("gw") ?? "https://127.0.0.1:7443/wt",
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
