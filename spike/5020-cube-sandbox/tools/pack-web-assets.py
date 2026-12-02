#!/usr/bin/env python3
# Pack a static-site directory into FoundationDB under ("web", <path>, <chunk:int>) -> <=64 KB bytes,
# so the fdbserver fz_quic HTTP/3 GET handler can range-read ("web", path, *), concat in order, and
# stream the asset. The store is the web server: no container filesystem, no CDN. Content-type is
# inferred from the path extension by the GET handler, so values are raw bytes with no metadata.
#
# Run where libfdb_c + the fdb python binding are present (the cube-sandbox deploy). --dry-run needs
# neither and just prints the manifest, so it is runnable + testable offline.
import argparse
import os
import sys

CHUNK = 64 * 1024                 # under FoundationDB's 100 KB value hard-limit
TXN_LIMIT = 10 * 1024 * 1024      # FDB transaction size limit; one asset per txn must fit under it
EXCLUDE_DIRS = {".git", ".github", "engine", "node_modules", "tools"}
EXCLUDE_FILES = {"README.md", ".gitignore"}


def iter_assets(root):
	for dirpath, dirs, files in os.walk(root):
		dirs[:] = [d for d in dirs if d not in EXCLUDE_DIRS]
		for name in files:
			if name in EXCLUDE_FILES:
				continue
			full = os.path.join(dirpath, name)
			rel = "/" + os.path.relpath(full, root).replace(os.sep, "/")
			with open(full, "rb") as handle:
				yield rel, handle.read()


def chunk(data):
	if not data:
		return [(0, b"")]
	return [(i // CHUNK, data[i:i + CHUNK]) for i in range(0, len(data), CHUNK)]


def main():
	ap = argparse.ArgumentParser(description="Pack a static site into FDB under ('web', path, chunk).")
	ap.add_argument("root", help="static-site directory to pack")
	ap.add_argument("--cluster-file", default=os.environ.get("FDB_CLUSTER_FILE"))
	ap.add_argument("--prefix", default="web", help="tuple subspace prefix (default: web)")
	ap.add_argument("--dry-run", action="store_true", help="print the manifest, write nothing")
	args = ap.parse_args()

	assets = list(iter_assets(args.root))
	for path, data in assets:
		if len(data) > TXN_LIMIT:
			sys.exit(f"asset {path} is {len(data)} B > 10 MB txn limit; split it or batch across txns")

	if args.dry_run:
		total = 0
		for path, data in assets:
			total += len(data)
			print(f"  {path:42s} {len(data):>9} B  {len(chunk(data)):>4} chunk(s)")
		print(f"  --- {len(assets)} assets, {total} B, keyed ({args.prefix!r}, path, chunk) ---")
		return

	import fdb

	fdb.api_version(800)
	db = fdb.open(args.cluster_file)
	sub = fdb.Subspace((args.prefix,))

	@fdb.transactional
	def write_asset(tr, path, data):
		tr.clear_range_startswith(sub.pack((path,)))   # drop any stale chunks of this path first
		for index, piece in chunk(data):
			tr[sub.pack((path, index))] = piece

	for path, data in assets:
		write_asset(db, path, data)
		print(f"  wrote {path} ({len(data)} B, {len(chunk(data))} chunk(s))")
	print(f"packed {len(assets)} assets under ({args.prefix!r}, path, chunk)")


if __name__ == "__main__":
	main()
