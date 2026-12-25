#!/bin/sh
set -eu

usage() {
  echo "usage: $0 --output DIR [--work DIR]" >&2
  exit 64
}

output=
work=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --output) output=$2; shift 2 ;;
    --work) work=$2; shift 2 ;;
    *) usage ;;
  esac
done
[ -n "$output" ] || usage
[ "$(uname -s)" = Linux ] || { echo "the agent microVM image builds only on Linux" >&2; exit 1; }
[ "$(uname -m)" = x86_64 ] || { echo "the pinned agent microVM image currently supports x86_64 only" >&2; exit 1; }

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
repo=$(CDPATH= cd -- "$here/../../../.." && pwd)
work=${work:-"${TMPDIR:-/tmp}/hal-c2-agent-microvm-build"}
if [ -e "$work" ]; then
  echo "refusing to reuse $work; choose an empty build directory" >&2
  exit 1
fi
mkdir -p "$work/downloads" "$work/rootfs"
output=$(python3 -c 'import os,sys; print(os.path.abspath(sys.argv[1]))' "$output")
if [ -e "$output" ]; then
  echo "refusing to replace $output; remove it or choose another directory" >&2
  exit 1
fi

fetch() {
  url=$1
  sum=$2
  name=$3
  file="$work/downloads/$name"
  if [ ! -f "$file" ] || ! echo "$sum  $file" | sha256sum -c - >/dev/null 2>&1; then
    curl -fL --retry 3 --connect-timeout 15 --max-time 600 "$url" -o "$file"
  fi
  echo "$sum  $file" | sha256sum -c -
}

alpine_version=3.23.7
alpine_sum=7f483b63722c9da91206a648175fdbbbf1cf0f5dc1868364a66007204618c961
vmm_version=55.0
vmm_sum=ce7133bf535ed5a4e2a63ea1f26025445a5b1241f73ddfb81ff2fbcb2e803a59
kernel_version=ch-release-v7.2.8-20261125
kernel_sum=77690853bc1ebe56aa316e602c3b98f8cbb708c280980d90c4e4d00169ae15e4
virtiofsd_version=1.15.0
virtiofsd_sum=333bb121f38f1c8afd5b9eae16f4b5267a9d8d0c6b1f0281fc03a2027346764a

fetch "https://github.com/cloud-hypervisor/cloud-hypervisor/releases/download/v$vmm_version/cloud-hypervisor-static" "$vmm_sum" cloud-hypervisor
fetch "https://github.com/cloud-hypervisor/linux/releases/download/$kernel_version/vmlinux-x86_64" "$kernel_sum" vmlinux
fetch "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/alpine-minirootfs-$alpine_version-x86_64.tar.gz" "$alpine_sum" alpine.tar.gz
fetch "https://gitlab.com/virtio-fs/virtiofsd/-/archive/v$virtiofsd_version/virtiofsd-v$virtiofsd_version.tar.gz" "$virtiofsd_sum" virtiofsd.tar.gz

tar -xzf "$work/downloads/alpine.tar.gz" -C "$work/rootfs" --no-same-owner
tar -xzf "$work/downloads/virtiofsd.tar.gz" -C "$work"
patch -s -p1 -d "$work/virtiofsd-v$virtiofsd_version" < "$here/virtiofsd-no-delete.patch"

export CARGO_BUILD_JOBS=${CARGO_BUILD_JOBS:-4}
cargo build --locked --release --manifest-path "$work/virtiofsd-v$virtiofsd_version/Cargo.toml" --target-dir "$work/virtiofsd-target"
cargo build --locked --release --manifest-path "$repo/native/agent-microvm/Cargo.toml" --target-dir "$work/launcher-target"

root=$work/rootfs
guest_apk() {
  "$root/lib/ld-musl-x86_64.so.1" --library-path "$root/lib:$root/usr/lib" "$root/sbin/apk" \
    --root "$root" \
    --repository https://dl-cdn.alpinelinux.org/alpine/v3.23/main \
    --repository https://dl-cdn.alpinelinux.org/alpine/v3.23/community \
    --no-cache "$@"
}
# The guest tracks Alpine's v3.23 stable branch, which takes only security and
# bug fixes. Alpine deletes a package's previous build when it publishes a fix,
# so exact versions can't be pinned: packages.txt names what the guest needs,
# and the image records the versions it got in PACKAGES.
guest_apk upgrade --no-scripts
guest_apk add --no-scripts $(cat "$here/packages.txt")
guest_apk list --installed > "$work/PACKAGES"

rm -rf "$root/lib/apk" "$root/etc/apk" "$root/var/cache/apk" "$root/usr/share/man" "$root/usr/share/doc"
mkdir -p "$root/usr/lib/hal-c2" "$root/tmp" "$root/proc" "$root/sys" "$root/dev"
cp "$here/guest_agent.py" "$root/usr/lib/hal-c2/guest_agent.py"
cp "$here/init" "$root/init"
chmod 0755 "$root/init" "$root/usr/lib/hal-c2/guest_agent.py"
chmod 1777 "$root/tmp"
printf 'root:x:0:0:root:/root:/bin/sh\n' > "$root/etc/passwd"
printf 'root:x:0:\n' > "$root/etc/group"

python3 "$here/build_initramfs.py" "$root" "$work/initramfs.cpio.gz"
mkdir -p "$output"
cp "$work/downloads/cloud-hypervisor" "$output/cloud-hypervisor"
cp "$work/downloads/vmlinux" "$output/vmlinux"
cp "$work/virtiofsd-target/release/virtiofsd" "$output/virtiofsd"
cp "$work/launcher-target/release/hal-c2-agent-microvm" "$output/hal-c2-agent-microvm"
cp "$work/initramfs.cpio.gz" "$output/initramfs.cpio.gz"
cp "$work/PACKAGES" "$output/PACKAGES"
# What the MC compares with its own, to refuse an image another version built.
cp "$here/guest_agent.py" "$output/guest_agent.py"
chmod 0755 "$output/cloud-hypervisor" "$output/virtiofsd" "$output/hal-c2-agent-microvm"
chmod 0644 "$output/vmlinux" "$output/initramfs.cpio.gz" "$output/PACKAGES" "$output/guest_agent.py"
(
  cd "$output"
  sha256sum cloud-hypervisor vmlinux virtiofsd hal-c2-agent-microvm initramfs.cpio.gz PACKAGES guest_agent.py > SHA256SUMS
  wc -c cloud-hypervisor vmlinux virtiofsd hal-c2-agent-microvm initramfs.cpio.gz PACKAGES guest_agent.py > SIZES
)
cat "$output/SIZES"
