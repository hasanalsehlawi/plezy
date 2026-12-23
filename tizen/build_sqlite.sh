#!/usr/bin/env bash
# Builds libsqlite3.so for Samsung TVs into the given directory.
#
# The one package:sqlite3 downloads is hard-float and needs glibc 2.34, so a TV
# (soft-float, older glibc) cannot load it. Needs Python's `ziglang` package.
set -euo pipefail

out="${1:?usage: build_sqlite.sh OUTPUT_DIR}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The SQLite 3.53.2 amalgamation, as published inside better-sqlite3.
curl -fsSL -o "$work/src.tgz" \
  https://registry.npmjs.org/better-sqlite3/-/better-sqlite3-12.11.1.tgz
echo "ebf0ed75a7a59dbcb3b24bbd014ef49d9f15bc328e4adcbf516f2a8fadfa2835  $work/src.tgz" | sha256sum -c --quiet
tar -xzf "$work/src.tgz" -C "$work" package/deps/sqlite3/sqlite3.c

# The same compile options as package:sqlite3's own binaries.
defines=(
  ENABLE_DBSTAT_VTAB ENABLE_FTS5 ENABLE_RTREE ENABLE_MATH_FUNCTIONS DQS=0
  DEFAULT_MEMSTATUS=0 TEMP_STORE=2 MAX_EXPR_DEPTH=0 STRICT_SUBTYPE=1
  OMIT_AUTHORIZATION OMIT_DECLTYPE OMIT_DEPRECATED OMIT_PROGRESS_CALLBACK
  OMIT_SHARED_CACHE OMIT_TCL_VARIABLE OMIT_TRACE USE_ALLOCA ENABLE_SESSION
  ENABLE_PREUPDATE_HOOK UNTESTABLE HAVE_ISNAN HAVE_LOCALTIME_R
  HAVE_MALLOC_USABLE_SIZE HAVE_STRCHRNUL
)

mkdir -p "$out"
# -Bsymbolic keeps these symbols apart from a system SQLite in the same process.
python3 -m ziglang cc -target arm-linux-gnueabi.2.17 -mcpu=cortex_a7 \
  -shared -fPIC -O2 -s -Wl,-Bsymbolic "${defines[@]/#/-DSQLITE_}" \
  "$work/package/deps/sqlite3/sqlite3.c" -o "$out/libsqlite3.so" -lm
