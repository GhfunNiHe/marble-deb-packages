#!/usr/bin/env bash
# Run from the checkout root: bash .obs/publish.sh UPLOAD_DIR|--configure
set -euo pipefail
source .obs/plan.sh
shopt -s nullglob dotglob
fail() { echo "OBS: $*" >&2; exit 1; }

dirs=()
if [[ $1 != --configure ]]; then
    upload=$(realpath "$1")
    dirs=("$upload"/*)
    (( ${#dirs[@]} )) || fail "No source packages in $upload"
fi
[[ ${OBS_PROJECT:-} =~ ^home:([a-zA-Z0-9_.-]+):[a-zA-Z0-9_.+-]+$ ]] || fail 'Set OBS_PROJECT to home:USER:PROJECT'
user=${BASH_REMATCH[1]}
[[ ${GITHUB_SHA:-} =~ ^[0-9a-f]+$ ]] || fail 'Missing GitHub commit SHA'
[[ -n ${OBS_SSH_PRIVATE_KEY:-} ]] || fail 'Set OBS_SSH_PRIVATE_KEY in Actions secrets'
base=/source/$OBS_PROJECT
umask 077
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
printf '%s\n' "$OBS_SSH_PRIVATE_KEY" > "$tmp/key"
unset OBS_SSH_PRIVATE_KEY
cat > "$tmp/oscrc" <<EOF
[general]
apiurl = https://api.opensuse.org
cookiejar = $tmp/cookies
http_retries = 3
[https://api.opensuse.org]
user = $user
pass =
sshkey = $tmp/key
EOF
api() {
    env -i PATH="$PATH" XDG_CONFIG_HOME="$tmp" XDG_STATE_HOME="$tmp" osc --config "$tmp/oscrc" --no-keyring api "$@"
}

# Keep unrelated metadata, including additional repositories and maintainers.
meta() {
    local url=$1 initial=$2
    shift 2
    if ! api "$url/_meta" > "$tmp/meta" 2> "$tmp/error"; then
        grep -q 'HTTP Error 404:' "$tmp/error" || { cat "$tmp/error" >&2; exit 1; }
        echo "$initial" > "$tmp/meta"
    fi
    xmlstarlet ed -O "$tmp/meta" > "$tmp/before"
    xmlstarlet ed -O "$@" "$tmp/before" > "$tmp/after"
    if ! cmp -s "$tmp/before" "$tmp/after"; then
        echo "Updating $url/_meta"
        api -T "$tmp/after" "$url/_meta" >/dev/null
    fi
}

project_meta() {
    local repo parent paths path xpath
    local edits=(-s '/project[not(publish)]' -t elem -n publish
        -d '/project/publish/disable[not(@*)]'
        -s '/project/publish[not(enable[not(@*)])]' -t elem -n enable)
    repositories > "$tmp/repos"
    while read -r repo parent paths; do
        xpath="/project/repository[@name='$repo']"
        edits+=(-s "/project[not(repository[@name='$repo'])]" -t elem -n repository
            -i '/project/repository[not(@name)]' -t attr -n name -v "$repo"
            -d "$xpath/path" -d "$xpath/arch")
        for path in $paths; do
            edits+=(-s "$xpath" -t elem -n path
                -i "$xpath/path[last()]" -t attr -n project -v "$parent"
                -i "$xpath/path[last()]" -t attr -n repository -v "$path")
        done
        edits+=(-s "$xpath" -t elem -n arch -v aarch64)
    done < "$tmp/repos"
    meta "$base" "<project name='$OBS_PROJECT'><title>Marble Debian and Ubuntu packages</title>
        <description/><person userid='$user' role='maintainer'/></project>" "${edits[@]}"
}

project_config() {
    # Only replace the part owned by this workflow.
    api "$base/_config" > "$tmp/current-config"
    {
        sed '/^# BEGIN marble-deb-packages$/,/^# END marble-deb-packages$/d' "$tmp/current-config"
        echo '# BEGIN marble-deb-packages'
        cat .obs/prjconf
        echo '# END marble-deb-packages'
    } > "$tmp/config"
    if ! cmp -s "$tmp/current-config" "$tmp/config"; then
        echo "Updating $base/_config"
        api -T "$tmp/config" "$base/_config" >/dev/null
    fi
}

package_meta() {
    local name=$1 repo
    local edits=(-s '/package[not(build)]' -t elem -n build
        -d '/package/build/*[not(@*)]' -s '/package/build' -t elem -n disable)
    while read -r repo _; do
        edits+=(-d "/package/build/*[@repository='$repo']")
    done < "$tmp/repos"
    package_repositories "$name" > "$tmp/targets"
    while read -r repo; do
        edits+=(-s '/package/build' -t elem -n enable
            -i '/package/build/enable[last()]' -t attr -n repository -v "$repo")
    done < "$tmp/targets"
    meta "$base/$name" "<package project='$OBS_PROJECT' name='$name'>
        <title>$name</title><description/></package>" "${edits[@]}"
}

checksums() {
    awk '/^Checksums-Sha256:/ {read_files=1; next} /^[^ ]/ {read_files=0}
        read_files {print $1 "  " $3}' "$1"
}

publish() {
    local name=${1##*/} url=$base/${1##*/} file attempt result root=$PWD
    cd "$1"
    local dsc=(*.dsc)
    (( ${#dsc[@]} == 1 )) || fail "$name: expected a single .dsc"
    checksums "${dsc[0]}" > "$tmp/checksums"
    { echo "${dsc[0]}"; awk '{print $2}' "$tmp/checksums"; } | sort > "$tmp/files"
    printf '%s\n' * | sort | diff -u "$tmp/files" -
    for file in *; do
        [[ -f $file && ! -L $file && $file =~ ^[a-zA-Z0-9][a-zA-Z0-9_.+~-]*$ ]] || fail "Invalid source: $file"
    done
    sha256sum --quiet -c "$tmp/checksums"
    md5sum -- * | sort > "$tmp/local"
    (cd "$root"; package_meta "$name")
    api "$url?rev=latest" > "$tmp/current"
    xmlstarlet sel -t -m '/directory/entry' -v 'concat(@md5,"  ",@name)' -n -b -n "$tmp/current" |
        sed '/^$/d' | sort > "$tmp/remote"
    if cmp -s "$tmp/local" "$tmp/remote"; then
        echo "$name: unchanged"
        return
    fi
    # Only retire files listed in the previous .dsc. Never fetch old tarballs.
    if [[ -s $tmp/remote ]]; then
        local previous
        previous=$(awk '$2 ~ /\.dsc$/ {print $2}' "$tmp/remote")
        [[ $previous =~ ^[a-zA-Z0-9][a-zA-Z0-9_.+~-]*\.dsc$ ]] || fail "$name: unexpected OBS sources"
        api "$url/${previous//+/%2B}" > "$tmp/previous"
        { echo "$previous"; checksums "$tmp/previous" | awk '{print $2}'; } | sort > "$tmp/owned"
        awk '{print $2}' "$tmp/remote" | sort | diff -u "$tmp/owned" - || fail "$name: unexpected OBS files"
    fi

    # osc commit protocol: stage only missing blobs, then commit the list atomically.
    {
        echo '<directory>'
        while read -r md5 file; do
            printf '<entry name="%s" md5="%s" hash="sha256:%s"/>\n' "$file" "$md5" "$(sha256sum "$file" | cut -d' ' -f1)"
        done < "$tmp/local"
        echo '</directory>'
    } > "$tmp/list"
    for attempt in 1 2 3; do
        api -X POST -T "$tmp/list" "$url?cmd=commitfilelist&noservice=1&comment=GitHub%20$GITHUB_SHA" > "$tmp/result"
        result=$(xmlstarlet sel -t -v 'concat(/directory/@error,":",/directory/@rev)' "$tmp/result")
        if [[ $result == :?* ]]; then
            echo "$name: committed revision ${result#:}"
            return
        fi
        [[ $result == missing:* && $attempt != 3 ]] || fail "$name: commit failed ($result)"
        xmlstarlet sel -t -m '/directory/entry' -v '@name' -n "$tmp/result" > "$tmp/missing"
        while read -r file; do
            grep -Fxq -- "$file" "$tmp/files" || fail "$name: unexpected file request"
            echo "$name: uploading $file"
            api -T "$file" "$url/${file//+/%2B}?rev=repository" >/dev/null
        done < "$tmp/missing"
    done
}

sources > "$tmp/sources"
for dir in "${dirs[@]}"; do
    if [[ ! -d $dir || -L $dir ]] || ! grep -Fxq -- "${dir##*/}" "$tmp/sources"; then
        fail "Unexpected source: $dir"
    fi
done
project_meta
project_config
failed=()
for dir in "${dirs[@]}"; do
    # Keep errexit inside each package, but let the other uploads finish.
    set +e
    ( set -e; publish "$dir" )
    status=$?
    set -e
    if (( status )); then failed+=("${dir##*/}"); fi
done
(( ${#failed[@]} == 0 )) || fail "Failed packages: ${failed[*]}"
