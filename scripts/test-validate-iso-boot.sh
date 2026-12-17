#!/bin/sh
# Exercise the validator with fixture xorriso output; no image, mount or VM.
set -eu

project_dir=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT HUP INT TERM
mkdir "$tmp/bin"
: > "$tmp/sentinel.iso"

cat > "$tmp/bin/xorriso" <<'MOCK'
#!/bin/sh
set -eu
case " $* " in
    *" -report_el_torito plain -report_system_area plain "*)
        if [ -n "$FIXTURE_VOLUME_LINE" ]; then
            printf '%s\n' "$FIXTURE_VOLUME_LINE"
        fi
        printf '%s\n' 'El Torito boot img :   1  BIOS  y   none  0x0000  0x00  4  100'
        if [ "$FIXTURE_UEFI" = 1 ]; then
            printf '%s\n' 'El Torito boot img :   2  UEFI  y   none  0x0000  0x00  4  200'
        fi
        printf '%s\n' 'Boot record  : El Torito , MBR isohybrid , GPT'
        ;;
    *" -ls /casper "*)
        printf '%s\n' 'filesystem.squashfs' 'initrd.img-fixture' 'vmlinuz-fixture'
        ;;
    *" -extract /boot/grub/grub.cfg "*)
        for dest; do :; done
        printf '%s\n' '# AILINUX_SEARCH_ROOT' "$FIXTURE_GRUB_LABEL" \
            'if [ ! -e /.disk/info ]; then' \
            '    search --no-floppy --set=root --file /.disk/info' \
            'fi' 'linux /casper/vmlinuz-fixture boot=casper' \
            'initrd /casper/initrd.img-fixture' > "$dest"
        ;;
    *) printf 'Unexpected xorriso call: %s\n' "$*" >&2; exit 99 ;;
esac
MOCK
chmod +x "$tmp/bin/xorriso"

check_case() {
    label=$1 volume_line=$2 uefi=$3 expected_rc=$4 expected_text=$5
    grub_label=${6-"search --no-floppy --set=root --label AILINUX_2605"}
    rc=0
    FIXTURE_VOLUME_LINE="$volume_line" FIXTURE_UEFI="$uefi" \
        FIXTURE_GRUB_LABEL="$grub_label" PATH="$tmp/bin:$PATH" \
        sh "$project_dir/scripts/validate-iso-boot.sh" "$tmp/sentinel.iso" \
        > "$tmp/out" 2>&1 || rc=$?
    if [ "$rc" -ne "$expected_rc" ] || ! grep -Fq "$expected_text" "$tmp/out"; then
        printf 'FAIL: %s (wanted exit %s, got %s)\n' "$label" "$expected_rc" "$rc" >&2
        cat "$tmp/out" >&2
        exit 1
    fi
    printf 'PASS: %s\n' "$label"
}

wrong_volume="ISO volume ID is not AILINUX_2605."
pass="ISO boot structure passed:"
check_case "standard quoted volume" "Volume id    : 'AILINUX_2605'" 1 0 "$pass"
check_case "wrong suffix" "Volume id    : 'AILINUX_2605_WRONG'" 1 1 "$wrong_volume"
check_case "report whitespace" "$(printf "Volume id\t:\t'AILINUX_2605' \t")" 1 0 "$pass"
check_case "wrong prefix" "Volume id    : 'WRONG_AILINUX_2605'" 1 1 "$wrong_volume"
check_case "unquoted volume" "Volume id    : AILINUX_2605" 1 1 "$wrong_volume"
check_case "malformed quote boundary" "Volume id    : !AILINUX_2605!" 1 1 "$wrong_volume"
check_case "trailing data" "Volume id    : 'AILINUX_2605' trailing" 1 1 "$wrong_volume"
check_case "missing volume" "" 1 1 "$wrong_volume"
check_case "missing UEFI still rejected" "Volume id    : 'AILINUX_2605'" 0 1 \
    "ISO has no bootable El Torito UEFI image."

wrong_grub="GRUB is missing the exact AILINUX_2605 label search."
valid_volume="Volume id    : 'AILINUX_2605'"
check_case "wrong GRUB label suffix despite file fallback" "$valid_volume" 1 1 "$wrong_grub" \
    'search --no-floppy --set=root --label AILINUX_2605_WRONG'
check_case "commented GRUB label is not a command" "$valid_volume" 1 1 "$wrong_grub" \
    '# search --no-floppy --set=root --label AILINUX_2605'
check_case "indented exact GRUB label" "$valid_volume" 1 0 "$pass" \
    '    search --no-floppy --set=root --label AILINUX_2605   '
