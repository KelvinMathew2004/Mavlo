#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
go_bin=${MAVLO_GO:-}
if [ -z "$go_bin" ]; then
    if [ -x ../.build/direct-go/go/bin/go ]; then
        go_bin="$PWD/../.build/direct-go/go/bin/go"
    else
        go_bin=$(command -v go || true)
    fi
fi
if [ -z "$go_bin" ]; then
    echo 'Go is required to build the Mavlo direct streaming helper. Install Go or set MAVLO_GO.' >&2
    exit 1
fi
target=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$1")
mkdir -p "$(dirname "$target")"
CGO_ENABLED=0 "$go_bin" build -mod=readonly -trimpath -ldflags '-s -w' -o "$target" .
if [ "$#" -eq 2 ]; then
    notices="$2"
    mkdir -p "$notices"
    "$go_bin" version -m "$target" > "$notices/build-info.txt"
    go_root=$("$go_bin" env GOROOT)
    cp "$go_root/LICENSE" "$notices/Go-LICENSE"
    while IFS=$'\t' read -r mod version dir; do
        [ -n "$dir" ] || continue
        name=${mod//\//_}
        for license in LICENSE LICENSE.txt LICENSE.md COPYING NOTICE; do
            if [ -f "$dir/$license" ]; then cp "$dir/$license" "$notices/$name-$version-$license"; fi
        done
    done < <("$go_bin" list -mod=readonly -m -f '{{if not .Main}}{{.Path}}{{"\t"}}{{.Version}}{{"\t"}}{{.Dir}}{{end}}' all)
fi
