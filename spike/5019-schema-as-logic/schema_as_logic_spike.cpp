// schema_as_logic_spike.cpp — RFD66606 Plan E spike: "storage schema uses the logic language."
//
// Claim to prove: the PHYSICAL storage layout of every relation (which columns are the key, which are
// the value, the key encoding) is DATA — a `schema` relation — not per-relation C++. The irreducible
// C++ is only: (1) an untyped byte key-value primitive (here a std::map; in prod the FDB get/set/range),
// (2) ONE generic, schema-driven tuple codec, and (3) ONE bootstrap: the meta-schema (the schema of the
// `schema` relation itself). Everything else — including each relation's key layout — is read as data
// through that bootstrap. Adding a relation with a DIFFERENT physical shape must need only new data.
//
// Build/run:  g++ -std=c++20 schema_as_logic_spike.cpp -o spike && ./spike

#include <cassert>
#include <cstdint>
#include <iostream>
#include <map>
#include <sstream>
#include <string>
#include <vector>

// (1) The untyped byte KV primitive — the ENTIRE storage substrate C++ is allowed to know about.
//     Ordered (std::map) = key-ordered range semantics, like an FDB getRange; deterministic.
using KV = std::map<std::string, std::string>;

// (2) The one generic tuple codec: a list of byte-string elements <-> one byte string. Length-prefixed
//     (4-byte big-endian len + bytes). Not relation-specific; the only encoder in the system.
static std::string packElems(const std::vector<std::string>& e) {
	std::string s;
	for (const auto& x : e) {
		uint32_t n = (uint32_t)x.size();
		s.push_back((char)(n >> 24)); s.push_back((char)(n >> 16)); s.push_back((char)(n >> 8)); s.push_back((char)n);
		s += x;
	}
	return s;
}
static std::vector<std::string> unpackElems(const std::string& s) {
	std::vector<std::string> e;
	size_t i = 0;
	while (i + 4 <= s.size()) {
		uint32_t n = ((uint8_t)s[i] << 24) | ((uint8_t)s[i + 1] << 16) | ((uint8_t)s[i + 2] << 8) | (uint8_t)s[i + 3];
		i += 4;
		e.push_back(s.substr(i, n));
		i += n;
	}
	return e;
}

static std::vector<int> csvInts(const std::string& csv) {
	std::vector<int> v; std::stringstream ss(csv); std::string t;
	while (std::getline(ss, t, ',')) if (!t.empty()) v.push_back(std::stoi(t));
	return v;
}

// A schema descriptor is DATA: how a relation's columns split into key vs value. No encoding field here
// for the spike (one codec), but it would live here too — the point is the layout is data, not code.
struct Schema { int arity; std::vector<int> keyCols; std::vector<int> valCols; };

// (3) THE ONE BOOTSTRAP — the meta-schema: the schema of the `schema` relation itself, the one thing
//     C++ hardcodes (a system catalog's root). schema(rel, arity, keyCSV, valCSV): key=[rel], val=rest.
static const Schema META{ 4, { 0 }, { 1, 2, 3 } };

// Generic, schema-driven physical encode — identical for EVERY relation, including `schema`.
static std::string physKey(const std::string& rel, const Schema& sc, const std::vector<std::string>& row) {
	std::vector<std::string> k{ rel };
	for (int c : sc.keyCols) k.push_back(row[c]);
	return packElems(k);
}
static std::string physVal(const Schema& sc, const std::vector<std::string>& row) {
	std::vector<std::string> v;
	for (int c : sc.valCols) v.push_back(row[c]);
	return packElems(v);
}
static void storeRow(KV& kv, const std::string& rel, const Schema& sc, const std::vector<std::string>& row) {
	kv[physKey(rel, sc, row)] = physVal(sc, row);
}
// Query by bound key-column values -> full rows (spike: functional lookup by exact key).
static std::vector<std::vector<std::string>> queryRow(KV& kv, const std::string& rel, const Schema& sc,
                                                      const std::vector<std::string>& keyVals) {
	std::vector<std::string> k{ rel };
	for (const auto& v : keyVals) k.push_back(v);
	auto it = kv.find(packElems(k));
	if (it == kv.end()) return {};
	auto vals = unpackElems(it->second);
	std::vector<std::string> row(sc.arity);
	for (size_t i = 0; i < sc.keyCols.size(); i++) row[sc.keyCols[i]] = keyVals[i];
	for (size_t i = 0; i < sc.valCols.size() && i < vals.size(); i++) row[sc.valCols[i]] = vals[i];
	return { row };
}

// Read a relation's schema BY QUERYING the `schema` relation through the META bootstrap. THIS is where
// "storage schema is logic" lives: a relation's layout is data, fetched the same way as any other row.
static Schema readSchema(KV& kv, const std::string& rel) {
	auto rows = queryRow(kv, "schema", META, { rel });
	assert(!rows.empty() && "schema not registered");
	auto& r = rows[0]; // [rel, arity, keyCSV, valCSV]
	return Schema{ std::stoi(r[1]), csvInts(r[2]), csvInts(r[3]) };
}
// Register a relation = store a row in `schema`. Pure DATA; no code is written per relation.
static void registerSchema(KV& kv, const std::string& rel, int arity, const std::string& keyCSV,
                           const std::string& valCSV) {
	storeRow(kv, "schema", META, { rel, std::to_string(arity), keyCSV, valCSV });
}

int main() {
	KV kv;
	int checks = 0;

	// Relation A: mime(ext, type) — key=[ext] (1 col), val=[type]. Registered as DATA only.
	registerSchema(kv, "mime", 2, "0", "1");
	storeRow(kv, "mime", readSchema(kv, "mime"), { "html", "text/html" });
	auto a = queryRow(kv, "mime", readSchema(kv, "mime"), { "html" });
	assert(a.size() == 1 && a[0][1] == "text/html"); checks++;

	// Relation B: a DIFFERENT physical shape — holds(zone, gid, player), key=[zone,gid] (2 cols),
	// val=[player]. Added with NEW DATA ONLY; not one new line of relation-specific C++.
	registerSchema(kv, "holds", 3, "0,1", "2");
	storeRow(kv, "holds", readSchema(kv, "holds"), { "7", "42", "101" });
	auto b = queryRow(kv, "holds", readSchema(kv, "holds"), { "7", "42" });
	assert(b.size() == 1 && b[0][0] == "7" && b[0][1] == "42" && b[0][2] == "101"); checks++;

	// Relation C: a value-heavy shape — asset(path, ctype, body), key=[path], val=[ctype,body].
	registerSchema(kv, "asset", 3, "0", "1,2");
	storeRow(kv, "asset", readSchema(kv, "asset"), { "/i.html", "text/html", "<!doctype html>" });
	auto c = queryRow(kv, "asset", readSchema(kv, "asset"), { "/i.html" });
	assert(c.size() == 1 && c[0][1] == "text/html" && c[0][2] == "<!doctype html>"); checks++;

	// The schema relation is itself readable as data through META (self-describing catalog).
	auto self = queryRow(kv, "schema", META, { "holds" });
	assert(self.size() == 1 && self[0][2] == "0,1"); checks++;

	std::cout << "SPIKE PASS (" << checks << " checks): three relations of different physical shape "
	             "stored/queried with ZERO relation-specific C++ — layout is data, read through one "
	             "meta-schema; C++ = byte-KV + one generic codec.\n";
	return 0;
}
