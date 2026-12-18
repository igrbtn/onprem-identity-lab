#!/usr/bin/env bash
# Console of a silent VM as PNG (stuck UEFI prompt, OOBE, BSOD, logon screen).
#   ./bin/screenshot.sh DC01 [out.png]
set -euo pipefail
. "$(dirname "$0")/../lib/common.sh"
load_env
NAME="${1:?usage: screenshot.sh <VM> [out.png]}"
OUT="${2:-$NAME.png}"
vmid=$(vm_field "$NAME" 1); node=$(vm_field "$NAME" 3)
[ -n "$vmid" ] || { echo "unknown VM: $NAME" >&2; exit 1; }
tmp=$(mktemp -d)
on_node "$node" "echo 'screendump /tmp/lab-$vmid.ppm' | qm monitor $vmid >/dev/null 2>&1"
on_node "$node" "cat /tmp/lab-$vmid.ppm; rm -f /tmp/lab-$vmid.ppm" > "$tmp/shot.ppm"
if python3 -c "import PIL" 2>/dev/null; then
    python3 -c "from PIL import Image; Image.open('$tmp/shot.ppm').save('$OUT'); print('saved $OUT')"
else
    mv "$tmp/shot.ppm" "${OUT%.png}.ppm"; echo "saved ${OUT%.png}.ppm (Pillow converts to PNG)"
fi
rm -rf "$tmp"
