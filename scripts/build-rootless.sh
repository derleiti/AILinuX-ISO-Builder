#!/bin/sh
set -eu

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cache_dir=${AILINUX_BUILDER_CACHE:-"$HOME/.cache/ailinux-distro-builder"}
rootfs="$cache_dir/resolute-rootfs"
debootstrap_root="$cache_dir/debootstrap-package"
bootstrap_marker="$rootfs/.ailinux-builder-ready"
mirror="https://archive.ubuntu.com/ubuntu"
ubuntu_keyring=/usr/share/keyrings/ubuntu-archive-keyring.gpg

create_preflight_ready=0
if [ "${AILINUX_CREATE_READY:-0}" = "1" ] && \
    [ -n "${AILINUX_BUILD_LOCK_PID:-}" ] && \
    [ -s "$project_dir/.build.lock" ] && \
    [ "$(sed -n '1p' "$project_dir/.build.lock")" = "$AILINUX_BUILD_LOCK_PID" ]
then
    create_preflight_ready=1
fi
if [ "$create_preflight_ready" -ne 1 ]; then
    ./scripts/preflight-build.sh rootless
    ./scripts/validate-project.sh
fi
test -s "$project_dir/config/archives/ailinux.key.chroot" || {
    echo "Repository-pinned AILinuX keyring is missing." >&2
    exit 1
}
mkdir -p "$cache_dir"

if [ ! -x "$debootstrap_root/usr/sbin/debootstrap" ]; then
    package_dir="$cache_dir/packages"
    official_apt="$cache_dir/official-apt"
    official_lists="$official_apt/lists"
    official_archives="$official_apt/archives"
    official_sources="$official_apt/sources.list"
    official_config="$official_apt/apt.conf"
    official_conf_parts="$official_apt/apt.conf.d"
    official_status="$official_apt/status"
    mkdir -p \
        "$package_dir" \
        "$debootstrap_root" \
        "$official_lists/partial" \
        "$official_archives/partial" \
        "$official_conf_parts"
    : > "$official_status"
    printf '%s\n' \
        "deb [signed-by=$ubuntu_keyring] $mirror resolute main universe" \
        > "$official_sources"

    # Sources, Listen und Archive laufen bereits isoliert vom Host - die Hooks
    # aus /etc/apt/apt.conf.d taten es bisher nicht. Ein Host mit KDE-neon-
    # Quellen bringt dort einen Post-Invoke-Hook mit, der nach jedem Update
    # einen Symlink unterhalb /etc/apt anlegen will. Dem Builder gehoert das
    # Verzeichnis nicht, der Hook scheitert, apt meldet einen Fehler - und der
    # Build bricht ab, obwohl am Update selbst nichts falsch war.
    #
    # Nachtraeglich entfernen laesst sich das nicht: APT_CONFIG wird vor
    # apt.conf.d gelesen, ein #clear dort kommt also zu frueh, und -o auf der
    # Kommandozeile kommt zu spaet. Wohl aber laesst sich per APT_CONFIG
    # umlenken, wo apt seine Hooks ueberhaupt sucht - ein leeres Verzeichnis
    # nimmt dem Host jeden Zugriff auf diesen Lauf. Das gebootstrappte Rootfs
    # bleibt davon unberuehrt, dort ist apt ohnehin sauber.
    printf 'Dir::Etc::parts "%s";\n' "$official_conf_parts" > "$official_config"
    apt_get_official() {
        # Auch die beiden Paketcaches gehoeren in das isolierte Verzeichnis:
        # sonst greift apt auf /var/cache/apt zu, das dem Builder nicht
        # gehoert, und meldet bei jedem Lauf Permission-denied-Warnungen.
        APT_CONFIG="$official_config" apt-get \
            -o "Dir::Etc::sourcelist=$official_sources" \
            -o "Dir::Etc::sourceparts=-" \
            -o "Dir::State::lists=$official_lists" \
            -o "Dir::State::status=$official_status" \
            -o "Dir::Cache::archives=$official_archives" \
            -o "Dir::Cache::pkgcache=$official_apt/pkgcache.bin" \
            -o "Dir::Cache::srcpkgcache=$official_apt/srcpkgcache.bin" \
            -o "APT::Get::List-Cleanup=0" \
            "$@"
    }
    apt_get_official update
    (
        cd "$package_dir"
        rm -f debootstrap_*.deb
        apt_get_official download debootstrap
        package=$(find . -maxdepth 1 -type f -name 'debootstrap_*.deb' -print -quit)
        test -n "$package"
        dpkg-deb -x "$package" "$debootstrap_root"
    )
fi

if [ ! -e "$bootstrap_marker" ]; then
    if [ -d "$rootfs" ] && [ -n "$(find "$rootfs" -mindepth 1 -maxdepth 1 -print -quit)" ]; then
        failed_rootfs="$cache_dir/resolute-rootfs.failed.$(date -u +%Y%m%dT%H%M%SZ)"
        mv "$rootfs" "$failed_rootfs"
        echo "Moved incomplete build root to: $failed_rootfs"
    fi
    mkdir -p "$rootfs"
    # This host has an IPv6 default route but the Ubuntu mirror TCP connect
    # occasionally stalls in SYN-SENT. Scope wget IPv4 to debootstrap only.
    printf '%s\n' 'inet4_only = on' > "$cache_dir/wget-bootstrap-ipv4.conf"
    DEBOOTSTRAP_DIR="$debootstrap_root/usr/share/debootstrap" \
        WGETRC="$cache_dir/wget-bootstrap-ipv4.conf" \
        unshare --user --map-root-user --map-auto --mount --pid --fork --mount-proc \
        "$debootstrap_root/usr/sbin/debootstrap" \
        --arch=amd64 \
        --variant=minbase \
        --keyring="$ubuntu_keyring" \
        resolute \
        "$rootfs" \
        "$mirror"
    touch "$bootstrap_marker"
fi

unshare --user --map-root-user --map-auto --mount --pid --fork --mount-proc \
    sh -eu -c '
        rootfs=$1
        project_dir=$2

        mkdir -p "$rootfs/workspace" "$rootfs/dev" "$rootfs/proc" "$rootfs/sys"
        mount --bind "$project_dir" "$rootfs/workspace"
        mount --rbind /dev "$rootfs/dev"
        mount --make-rslave "$rootfs/dev"
        mount -t proc proc "$rootfs/proc"
        mount --rbind /sys "$rootfs/sys"
        mount --make-rslave "$rootfs/sys"
        cp /etc/resolv.conf "$rootfs/etc/resolv.conf"
        install -m 0644 \
            "$project_dir/config/archives/ailinux.key.chroot" \
            "$rootfs/usr/share/keyrings/ailinux-archive-keyring.gpg"

        # Keep network fetches in the isolated build mount/chroot on IPv4.
        # The host IPv6 route can hang wget SYN-SENT for each ISO package.
        printf "%s\n" "inet4_only = on" > "$rootfs/etc/ailinux-wget-ipv4.conf"
        printf "%s\n" \
            "deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://archive.ubuntu.com/ubuntu resolute main restricted universe multiverse" \
            "deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://archive.ubuntu.com/ubuntu resolute-updates main restricted universe multiverse" \
            "deb [signed-by=/usr/share/keyrings/ubuntu-archive-keyring.gpg] https://security.ubuntu.com/ubuntu resolute-security main restricted universe multiverse" \
            > "$rootfs/etc/apt/sources.list"

        cleanup() {
            umount -R "$rootfs/sys" 2>/dev/null || true
            umount "$rootfs/proc" 2>/dev/null || true
            umount -R "$rootfs/dev" 2>/dev/null || true
            umount "$rootfs/workspace" 2>/dev/null || true
        }
        trap cleanup EXIT HUP INT TERM

        chroot "$rootfs" /usr/bin/env \
            WGETRC=/etc/ailinux-wget-ipv4.conf \
            HOME=/root \
            DEBIAN_FRONTEND=noninteractive \
            PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
            /bin/sh -eu -c "
                apt-get update
                apt-get install --yes \
                    live-build \
                    python3 \
                    debootstrap \
                    xorriso \
                    squashfs-tools \
                    isolinux \
                    syslinux-common \
                    syslinux-utils \
                    grub-pc-bin \
                    grub-efi-amd64-bin \
                    mtools \
                    dosfstools \
                    ca-certificates \
                    curl \
                    gzip gnupg
                cd /workspace
                ./scripts/patch-live-build-rootless.sh
                ./scripts/patch-live-build-mounts.sh
                ./scripts/patch-live-build-squashfs.sh
                ./scripts/patch-live-build-iso.sh
                ./scripts/build.sh
            "
    ' sh "$rootfs" "$project_dir"
