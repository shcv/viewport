#!/bin/sh
# Copy the parts of Isoform that the wire format uses into this repository.
#   tools/vendor-isoform.sh [checkout] [revision]
set -eu
cd "$(dirname "$0")/.."
from=${1:-../isoform}
revision=$(git -C "$from" rev-parse "${2:-HEAD}")
copy() { # directory in Isoform, directory here, files
    dir=$1 to=$2
    shift 2
    mkdir -p "$to"
    for file; do git -C "$from" show "$revision:$dir/$file" > "$to/$file"; done
    for file in LICENSE NOTICE; do git -C "$from" show "$revision:$file" > "$to/$file"; done
    echo "Isoform, Apache-2.0. Copied from commit $revision by tools/vendor-isoform.sh. Do not edit." > "$to/README"
}
copy ts/src src/vendor/isoform tagged.ts varint.ts errors.ts schema.ts blake3.ts
copy zig/src zig/src/vendor/isoform reader.zig writer.zig varint.zig errors.zig budgets.zig schema.zig positioned.zig snapshot.zig
