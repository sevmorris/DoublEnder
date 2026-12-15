#!/bin/bash
# Delete DoublEnder Cloud recordings from a Mac's Desktop that are already in
# the bucket.
#
# Up to 2.11.8 DoublEnder Cloud left every take on the Desktop after it
# uploaded, and kept no list of what it had uploaded. This script works that
# out from the bucket: a recording on the Desktop is deleted only when the
# bucket holds an object of exactly the same bytes (same size and same MD5).
# Anything else stays: a take that never uploaded, one edited since, or one
# whose upload was never finished.
#
# It looks at the .m4a and .wav files directly in the folder (the Desktop by
# default), not in folders inside it. A file with a .pcmrec crash backup beside
# it is a take still being recorded or not yet recovered, and is left alone.
#
# Nothing is deleted without --delete; without it the script only says what
# it would delete. Deleting is outright, not to the Trash, to free the space.
# It refuses to delete while DoublEnder is running.
#
# It needs nothing a Mac doesn't come with (bash, openssl, base64, pgrep),
# except gcloud on the Mac that reads the bucket.
#
# Usually you list the bucket on your Mac and the host checks their Desktop
# against that list; the host's Mac needs no gcloud and no access to the
# bucket:
#
#   On your Mac (gcloud signed in to an account that can read the bucket):
#     tools/cleanup-uploaded.sh --bucket gs://BUCKET/DoublEnderCloud --save-list uploaded.txt
#
#   Send uploaded.txt and this script to the host. On their Mac, DoublEnder quit:
#     bash cleanup-uploaded.sh --list uploaded.txt             # what would go
#     bash cleanup-uploaded.sh --list uploaded.txt --delete    # delete it
#
# Or, on a Mac with gcloud and the recordings both:
#     tools/cleanup-uploaded.sh --bucket gs://BUCKET/DoublEnderCloud [--delete]
#
# The list file holds one line per object, its size and its MD5 in base64,
# with no names in it.

set -u

usage() {
    awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"
    echo "Usage:"
    echo "  $0 --bucket gs://BUCKET/PREFIX --save-list FILE"
    echo "  $0 --list FILE [--dir FOLDER] [--delete]"
    echo "  $0 --bucket gs://BUCKET/PREFIX [--dir FOLDER] [--delete]"
    exit 2
}

fail() {
    echo "error: $*" >&2
    exit 1
}

bucket=""
list=""
save_list=""
dir="$HOME/Desktop"
delete=0
while [ $# -gt 0 ]; do
    case "$1" in
        --bucket) [ $# -ge 2 ] || usage; bucket="$2"; shift 2 ;;
        --list) [ $# -ge 2 ] || usage; list="$2"; shift 2 ;;
        --save-list) [ $# -ge 2 ] || usage; save_list="$2"; shift 2 ;;
        --dir) [ $# -ge 2 ] || usage; dir="$2"; shift 2 ;;
        --delete) delete=1; shift ;;
        -h|--help) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done
if [ -n "$bucket" ] && [ -n "$list" ]; then fail "give --bucket or --list, not both"; fi
if [ -z "$bucket" ] && [ -z "$list" ]; then usage; fi
if [ -n "$save_list" ] && [ -z "$bucket" ]; then fail "--save-list goes with --bucket"; fi

# Every object under the gs:// URL as "SIZE MD5", one a line. An object with
# no MD5 (a composite one) can't be checked and is left out.
list_bucket() {
    local url="${1%/}"
    case "$url" in gs://*) ;; *) fail "--bucket takes a gs:// URL, such as gs://BUCKET/DoublEnderCloud" ;; esac
    command -v gcloud >/dev/null 2>&1 \
        || fail "gcloud is not installed here. Save a list with --save-list on a Mac that has it, and use --list."
    local out
    out=$(gcloud storage objects list "$url/**" --format='value(size,md5_hash)' 2>&1) \
        || fail "gcloud could not list $url/**:"$'\n'"$out"
    printf '%s\n' "$out" | awk 'NF == 2 && $1 ~ /^[0-9]+$/ { print $1, $2 }'
}

md5_base64() {
    openssl dgst -md5 -binary "$1" | base64
}

file_size() {
    local size
    size=$(wc -c < "$1") || return 1
    echo $((size))
}

megabytes() {
    awk -v b="$1" 'BEGIN { printf "%d MB", (b + 524288) / 1048576 }'
}

# The list, as a file of "SIZE MD5" lines.
work=$(mktemp -d "${TMPDIR:-/tmp}/cleanup-uploaded.XXXXXX") || fail "could not make a temporary folder"
trap 'rm -rf "$work"' EXIT
prints="$work/prints"

if [ -n "$bucket" ]; then
    list_bucket "$bucket" > "$prints" || exit 1
    if [ -n "$save_list" ]; then
        {
            echo "# DoublEnder uploads in $bucket, listed $(date -u '+%Y-%m-%d %H:%M UTC'): size and MD5 (base64)"
            cat "$prints"
        } > "$save_list" || fail "could not write $save_list"
        echo "Saved $(wc -l < "$prints" | tr -d ' ') objects to $save_list"
        exit 0
    fi
else
    [ -r "$list" ] || fail "can't read $list"
    awk 'NF == 2 && $1 ~ /^[0-9]+$/ { print $1, $2 }' "$list" > "$prints"
fi
objects=$(wc -l < "$prints" | tr -d ' ')
[ "$objects" -gt 0 ] || fail "the list holds no objects with an MD5, so nothing can be checked"

[ -d "$dir" ] || fail "no folder at $dir"
if [ "$delete" -eq 1 ]; then
    for name in "DoublEnder Cloud" "DoublEnder"; do
        if pgrep -x "$name" >/dev/null 2>&1; then
            fail "$name is running. Quit it, then run this again."
        fi
    done
fi

echo "Bucket: $objects objects"
echo "Folder: $dir"
echo

matched="$work/matched"
: > "$matched"
total=0
shopt -s nullglob nocaseglob
for path in "$dir"/*.m4a "$dir"/*.wav; do
    [ -f "$path" ] || continue
    name=$(basename "$path")
    if [ -e "$path.pcmrec" ]; then
        echo "  crash backup    $name  (kept: recording, or to recover)"
        continue
    fi
    size=$(file_size "$path") || { echo "  unreadable      $name  (kept)"; continue; }
    # The size first: only a file of a size the bucket has is worth hashing.
    if grep -q "^$size " "$prints" && grep -Fxq "$size $(md5_base64 "$path")" "$prints"; then
        echo "  in the bucket   $name  ($(megabytes "$size"))"
        printf '%s\n' "$path" >> "$matched"
        total=$((total + size))
    else
        echo "  NOT in bucket   $name  (kept)"
    fi
done
shopt -u nullglob nocaseglob
echo

count=$(wc -l < "$matched" | tr -d ' ')
if [ "$count" -eq 0 ]; then
    echo "Nothing to delete."
    exit 0
fi
if [ "$delete" -eq 0 ]; then
    echo "Would delete $count recordings, $(megabytes "$total"). Run again with --delete to delete them."
    exit 0
fi

deleted=0
freed=0
failed=0
while IFS= read -r path; do
    size=$(file_size "$path") || size=0
    if rm -f -- "$path" && [ ! -e "$path" ]; then
        deleted=$((deleted + 1))
        freed=$((freed + size))
    else
        echo "Could not delete $(basename "$path")" >&2
        failed=1
    fi
done < "$matched"
echo "Deleted $deleted recordings, $(megabytes "$freed")."
exit "$failed"
