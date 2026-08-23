#!/bin/bash
# Build a Linux kernel and a small initramfs for the assignment 3 QEMU target.
# Author: Siddhant Jajoo.

set -euo pipefail

if [ "$#" -gt 1 ]; then
	printf 'Usage: %s [outdir]\n' "$0" >&2
	exit 1
fi

OUTDIR=${1:-/tmp/aeld}

if ! mkdir -p -- "$OUTDIR"; then
	echo "Unable to create output directory ${OUTDIR}" >&2
	exit 1
fi
OUTDIR=$(realpath -- "$OUTDIR")

FINDER_APP_DIR=$(realpath -- "$(dirname -- "$0")")
KERNEL_DIR=${OUTDIR}/linux-stable
BUSYBOX_DIR=${OUTDIR}/busybox
ROOTFS=${OUTDIR}/rootfs
KERNEL_IMAGE=${KERNEL_DIR}/arch/arm64/boot/Image

KERNEL_REPO=https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git
KERNEL_VERSION=v5.15.163
BUSYBOX_REPO=https://git.busybox.net/busybox
BUSYBOX_VERSION=1_33_1
ARCH=arm64

if [ -n "${CROSS_COMPILE:-}" ]; then
	:
elif command -v aarch64-none-linux-gnu-gcc >/dev/null 2>&1; then
	CROSS_COMPILE=aarch64-none-linux-gnu-
elif command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
	CROSS_COMPILE=aarch64-linux-gnu-
else
	echo "Unable to find an AArch64 cross compiler" >&2
	exit 1
fi

if ! command -v "${CROSS_COMPILE}gcc" >/dev/null 2>&1; then
	echo "Cross compiler ${CROSS_COMPILE}gcc was not found" >&2
	exit 1
fi

READELF=${CROSS_COMPILE}readelf
if ! command -v "$READELF" >/dev/null 2>&1; then
	READELF=readelf
fi

if [ -n "${JOBS:-}" ]; then
	BUILD_JOBS=$JOBS
else
	BUILD_JOBS=$(nproc)
fi

if [ "$(id -u)" -ne 0 ] && [ -z "${AELD_FAKEROOT_REEXEC:-}" ]; then
	if ! command -v sudo >/dev/null 2>&1 || ! sudo -n true >/dev/null 2>&1; then
		if command -v fakeroot >/dev/null 2>&1; then
			export AELD_FAKEROOT_REEXEC=1
			exec fakeroot -- "$0" "$@"
		fi
	fi
fi

run_privileged()
{
	if [ "$(id -u)" -eq 0 ]; then
		"$@"
	elif command -v sudo >/dev/null 2>&1; then
		sudo "$@"
	else
		echo "Root privileges are required for: $*" >&2
		return 1
	fi
}

echo "Using output directory ${OUTDIR}"
echo "Using cross compiler prefix ${CROSS_COMPILE}"

if [ ! -d "${KERNEL_DIR}/.git" ]; then
	if [ -e "$KERNEL_DIR" ]; then
		echo "${KERNEL_DIR} exists but is not a git repository" >&2
		exit 1
	fi
	echo "Cloning Linux ${KERNEL_VERSION} into ${KERNEL_DIR}"
	git clone --depth 1 --single-branch --branch "$KERNEL_VERSION" \
		"$KERNEL_REPO" "$KERNEL_DIR"
fi

if ! git -C "$KERNEL_DIR" checkout --detach "$KERNEL_VERSION" >/dev/null 2>&1; then
	git -C "$KERNEL_DIR" fetch --depth 1 origin \
		"refs/tags/${KERNEL_VERSION}:refs/tags/${KERNEL_VERSION}"
	git -C "$KERNEL_DIR" checkout --detach "$KERNEL_VERSION"
fi

if [ ! -s "$KERNEL_IMAGE" ]; then
	echo "Configuring and building the Linux kernel"
	make -C "$KERNEL_DIR" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" defconfig
	make -C "$KERNEL_DIR" -j"$BUILD_JOBS" ARCH="$ARCH" \
		CROSS_COMPILE="$CROSS_COMPILE" Image
else
	echo "Using existing kernel image ${KERNEL_IMAGE}"
fi

install -D -m 0644 "$KERNEL_IMAGE" "${OUTDIR}/Image"

echo "Creating the staging directory for the root filesystem"
if [ -e "$ROOTFS" ] || [ -L "$ROOTFS" ]; then
	if ! rm -rf -- "$ROOTFS"; then
		run_privileged rm -rf -- "$ROOTFS"
	fi
fi

mkdir -p -- \
	"$ROOTFS/bin" \
	"$ROOTFS/sbin" \
	"$ROOTFS/etc" \
	"$ROOTFS/home" \
	"$ROOTFS/lib" \
	"$ROOTFS/proc" \
	"$ROOTFS/sys" \
	"$ROOTFS/dev" \
	"$ROOTFS/tmp" \
	"$ROOTFS/usr/bin" \
	"$ROOTFS/usr/sbin" \
	"$ROOTFS/var"

if [ ! -d "${BUSYBOX_DIR}/.git" ]; then
	if [ -e "$BUSYBOX_DIR" ]; then
		echo "${BUSYBOX_DIR} exists but is not a git repository" >&2
		exit 1
	fi
	echo "Cloning BusyBox ${BUSYBOX_VERSION} into ${BUSYBOX_DIR}"
	git clone --depth 1 --single-branch --branch "$BUSYBOX_VERSION" \
		"$BUSYBOX_REPO" "$BUSYBOX_DIR"
fi

if ! git -C "$BUSYBOX_DIR" checkout --detach "$BUSYBOX_VERSION" >/dev/null 2>&1; then
	git -C "$BUSYBOX_DIR" fetch --depth 1 origin \
		"refs/tags/${BUSYBOX_VERSION}:refs/tags/${BUSYBOX_VERSION}"
	git -C "$BUSYBOX_DIR" checkout --detach "$BUSYBOX_VERSION"
fi

echo "Configuring and building BusyBox"
make -C "$BUSYBOX_DIR" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" defconfig
if grep -q '^# CONFIG_STATIC is not set' "${BUSYBOX_DIR}/.config"; then
	sed -i 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/' "${BUSYBOX_DIR}/.config"
elif grep -q '^CONFIG_STATIC=' "${BUSYBOX_DIR}/.config"; then
	sed -i 's/^CONFIG_STATIC=.*/CONFIG_STATIC=y/' "${BUSYBOX_DIR}/.config"
else
	printf '%s\n' 'CONFIG_STATIC=y' >> "${BUSYBOX_DIR}/.config"
fi
if grep -q '^CONFIG_TC=' "${BUSYBOX_DIR}/.config"; then
	sed -i 's/^CONFIG_TC=.*/# CONFIG_TC is not set/' "${BUSYBOX_DIR}/.config"
else
	printf '%s\n' '# CONFIG_TC is not set' >> "${BUSYBOX_DIR}/.config"
fi
make -C "$BUSYBOX_DIR" -j"$BUILD_JOBS" ARCH="$ARCH" \
	CROSS_COMPILE="$CROSS_COMPILE"
make -C "$BUSYBOX_DIR" ARCH="$ARCH" CROSS_COMPILE="$CROSS_COMPILE" \
	CONFIG_PREFIX="$ROOTFS" install

cat > "${ROOTFS}/init" <<'EOF'
#!/bin/sh

mount -t proc proc /proc 2>/dev/null || true
mount -t sysfs sysfs /sys 2>/dev/null || true
mount -t devtmpfs devtmpfs /dev 2>/dev/null || true

exec /bin/sh
EOF
chmod 0755 "${ROOTFS}/init"

echo "Library dependencies"
"$READELF" -l "${ROOTFS}/bin/busybox" | grep 'Requesting program interpreter' || true
"$READELF" -d "${ROOTFS}/bin/busybox" | grep 'Shared library' || true

SYSROOT=$(${CROSS_COMPILE}gcc -print-sysroot)
if [ -z "$SYSROOT" ]; then
	SYSROOT=/
fi

target_file_for()
{
	local requested=$1
	local basename=${requested##*/}
	local candidate
	local root
	local path

	candidate=$(${CROSS_COMPILE}gcc "-print-file-name=${basename}")
	if [ -f "$candidate" ]; then
		printf '%s\n' "$candidate"
		return 0
	fi

	for root in "$SYSROOT" /usr/aarch64-linux-gnu /usr/lib/aarch64-linux-gnu; do
		for path in \
			"${root}/lib/${basename}" \
			"${root}/usr/lib/${basename}" \
			"${root}/lib/aarch64-linux-gnu/${basename}" \
			"${root}/usr/lib/aarch64-linux-gnu/${basename}"; do
			if [ -f "$path" ]; then
				printf '%s\n' "$path"
				return 0
			fi
		done
	done

	return 1
}

copy_runtime_dependencies()
{
	local binary=$1
	local interpreter
	local source
	local destination
	local library

	interpreter=$($READELF -l "$binary" | awk -F': ' \
		'/Requesting program interpreter/ { sub(/].*$/, "", $2); print $2; exit }')
	if [ -n "$interpreter" ]; then
		if ! source=$(target_file_for "$interpreter"); then
			echo "Unable to find ${interpreter} for ${binary}" >&2
			exit 1
		fi
		destination="${ROOTFS}${interpreter}"
		install -D -m 0755 "$source" "$destination"
	fi

	while IFS= read -r library; do
		[ -n "$library" ] || continue
		if ! source=$(target_file_for "$library"); then
			echo "Unable to find ${library} for ${binary}" >&2
			exit 1
		fi
		destination="${ROOTFS}/lib/${library}"
		install -D -m 0755 "$source" "$destination"
	done < <($READELF -d "$binary" | awk \
		'/\(NEEDED\)/ { gsub(/[\[\]]/, "", $NF); print $NF }')
}

echo "Cleaning and building the writer utility"
make -C "$FINDER_APP_DIR" clean
make -C "$FINDER_APP_DIR" CROSS_COMPILE="$CROSS_COMPILE"
install -m 0755 "${FINDER_APP_DIR}/writer" "${ROOTFS}/home/writer"

copy_runtime_dependencies "${ROOTFS}/bin/busybox"
copy_runtime_dependencies "${ROOTFS}/home/writer"

echo "Creating device nodes"
run_privileged mknod -m 0622 "${ROOTFS}/dev/console" c 5 1
run_privileged mknod -m 0666 "${ROOTFS}/dev/null" c 1 3

echo "Copying finder application files"
install -m 0755 "${FINDER_APP_DIR}/finder.sh" "${ROOTFS}/home/finder.sh"
mkdir -p -- "${ROOTFS}/home/conf"
install -m 0644 "${FINDER_APP_DIR}/../conf/username.txt" \
	"${ROOTFS}/home/conf/username.txt"
install -m 0644 "${FINDER_APP_DIR}/../conf/assignment.txt" \
	"${ROOTFS}/home/conf/assignment.txt"
install -m 0755 "${FINDER_APP_DIR}/finder-test.sh" \
	"${ROOTFS}/home/finder-test.sh"
sed -i 's#../conf/assignment.txt#conf/assignment.txt#g' \
	"${ROOTFS}/home/finder-test.sh"
install -m 0755 "${FINDER_APP_DIR}/autorun-qemu.sh" \
	"${ROOTFS}/home/autorun-qemu.sh"

echo "Setting root ownership on the root filesystem"
if [ "${AELD_FAKEROOT_REEXEC:-0}" = 1 ]; then
	echo "fakeroot is supplying root ownership for the initramfs archive"
else
	run_privileged chown -R 0:0 "$ROOTFS"
fi

echo "Creating ${OUTDIR}/initramfs.cpio.gz"
cd "$ROOTFS"
find . -print0 | cpio --null --create --format=newc | gzip -9 > \
	"${OUTDIR}/initramfs.cpio.gz"
chmod 0644 "${OUTDIR}/initramfs.cpio.gz"

echo "Build complete"
echo "Kernel: ${OUTDIR}/Image"
echo "Initramfs: ${OUTDIR}/initramfs.cpio.gz"
