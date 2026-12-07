#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="${CARGO_HOME:-$HOME/.cargo}/bin:$PATH"
export MACOSX_DEPLOYMENT_TARGET=14.0
cd "$ROOT/rust-core"
cargo build --locked --release -p conndock-apple-ffi --lib --target aarch64-apple-darwin
