#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPOSITORY_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
NODE_22=/opt/homebrew/opt/node@22/bin/node
FLUTTER="$REPOSITORY_ROOT/.fvm/flutter_sdk/bin/flutter"
if [ ! -x "$FLUTTER" ]; then
  FLUTTER=/Users/xavier/mellon-chat/.fvm/flutter_sdk/bin/flutter
fi
DART=$(dirname -- "$FLUTTER")/cache/dart-sdk/bin/dart

if [ ! -x "$NODE_22" ]; then
  NODE_22=$(command -v node)
fi
if [ ! -x "$FLUTTER" ] || [ ! -x "$DART" ]; then
  echo "repo-local Flutter is unavailable: $FLUTTER" >&2
  exit 1
fi

cd "$REPOSITORY_ROOT"

"$NODE_22" scripts/mellon_v2/check_architecture.mjs
"$NODE_22" scripts/mellon_v2/check_protocol.mjs
"$NODE_22" scripts/mellon_v2/check_web_edge.mjs
"$NODE_22" scripts/mellon_v2/check_secrets.mjs

cargo fmt --all --check
cargo test --workspace --locked

(cd services/mellon_control_plane && "$NODE_22" --test --test-concurrency=1 test/*.test.js)

(cd packages/mellon_protocol_dart && "$DART" pub get && "$DART" analyze && "$DART" test)
(cd apps/mellon_v2_flutter && "$FLUTTER" pub get && "$FLUTTER" analyze && "$FLUTTER" test)

"$NODE_22" scripts/mellon_v2/generate_sbom.mjs
"$NODE_22" scripts/mellon_v2/check_supply_chain.mjs
