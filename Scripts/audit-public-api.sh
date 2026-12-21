#!/bin/bash
# Rule 6 of the 1.0 bar: no type from a 0.x package in a public signature.
#
# Dumps MCPClient's public symbol graph and lists every type that a public declaration names
# and that is defined outside this package. Fails if any of them comes from a module that is
# not on the allow list below (the Swift standard library, Foundation, Crypto, and the 1.x or
# calendar-versioned packages this client is built on). Run after any change to a public
# signature; CHANGELOG 1.0.0 records the result.
set -euo pipefail
cd "$(dirname "$0")/.."

swift package dump-symbol-graph --minimum-access-level public >/dev/null
GRAPH=".build/out/symbolgraph/MCPClient.symbols.json"

python3 -I - "$GRAPH" <<'PY'
import json, re, sys
allowed = {"Swift", "Foundation", "CryptoKit", "Crypto", "MCP", "SwiftOAuthCore", "SwiftOAuthClient", "ObjectiveC", "Dispatch"}
g = json.load(open(sys.argv[1]))
own = {s["identifier"]["precise"] for s in g["symbols"]}
bad = {}
for s in g["symbols"]:
    for f in s["declarationFragments"]:
        pid = f.get("preciseIdentifier")
        if f["kind"] != "typeIdentifier" or not pid or pid in own:
            continue
        m = re.match(r"s:(\d+)", pid)
        module = None
        if m:
            n = int(m.group(1)); module = pid[2 + len(m.group(1)):2 + len(m.group(1)) + n]
        elif pid.startswith("s:"):
            module = "Swift"
        elif pid.startswith("c:"):
            module = "Foundation"
        if module and module not in allowed:
            bad.setdefault(module, set()).add(f["spelling"] + " in " + ".".join(s["pathComponents"]))
if bad:
    for module, uses in sorted(bad.items()):
        print(f"FAIL: {module}")
        for u in sorted(uses): print("   ", u)
    sys.exit(1)
print(f"public API audit passed: {len(g['symbols'])} public symbols, no type from a module outside the allow list")
PY
