#!/bin/bash
# Use interpreted Lua for mpv scripts. LuaJIT can execute unsigned pages
# during script startup, which aborts a hardened Mavlo process.
set -eu
root="$1"
mkdir -p "$root"
cd "$root"
archive=lua-5.2.4.tar.gz
if [ ! -f "$archive" ]; then
    curl -fsSL "https://www.lua.org/ftp/$archive" -o "$archive.tmp"
    mv "$archive.tmp" "$archive"
fi
echo "b9e2e4aad6789b3b63a056d442f7b39f0ecfca3ae0f1fc0ae4e9614401b69f4b  $archive" | shasum -a 256 -c -
if [ ! -f lua-5.2.4/src/liblua.a ]; then
    tar -xzf "$archive"
    make -C lua-5.2.4/src -j6 SYSCFLAGS=-DLUA_USE_MACOSX liblua.a
fi
cat > lua5.2.pc <<'PC'
Name: Lua
Description: Lua interpreter for Mavlo
Version: 5.2.4
Libs: "${pcfiledir}/lua-5.2.4/src/liblua.a"
Cflags: -I"${pcfiledir}/lua-5.2.4/src"
PC
