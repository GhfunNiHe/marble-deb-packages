#!/usr/bin/env bash
# Watch one OBS source without using upload credentials.
set -euo pipefail
source .obs/plan.sh
name=${1:?Usage: bash .obs/watch.sh SOURCE [REVISION]}
revision=${2:-}
: "${OBS_PROJECT:?Set OBS_PROJECT to the OBS subproject}"
api=https://api.opensuse.org/public
web=https://build.opensuse.org
get() {
    curl -fsS --connect-timeout 10 --max-time 30 --retry 4 --retry-all-errors "$api/$1"
}

sources | grep -Fx -- "$name" >/dev/null || { echo "Unknown OBS source: $name" >&2; exit 1; }
if [[ -z $revision ]]; then
    revision=$(get "source/$OBS_PROJECT/$name?rev=latest" | xmlstarlet sel -t -v '/directory/@rev')
fi
[[ $revision =~ ^[0-9]+$ ]] || { echo "No source revision for $name" >&2; exit 1; }
repos=$(package_repositories "$name")
mapfile -t targets <<< "$repos"
echo "$name revision $revision: $web/package/show/$OBS_PROJECT/$name"

# Only wait for a provider in the same repository. Unrelated builds (notably
# the kernel) can keep the whole repository in the building state for hours.
pending='^(scheduled|dispatching|building|signing|finished|blocked)$'
waiting_for_dependency() {
    local provider state
    while read -r provider state; do
        [[ $state =~ $pending ]] || continue
        case $provider in
            libcamera-*) provider=libcamera ;;
            libssc|libmbim|libqmi) ;;
            *) continue ;;
        esac
        [[ $details == *"$provider"* ]] && return 0
    done < <(xmlstarlet sel -t -m "$path/status" -v 'concat(@package," ",@code)' -n <<< "$result")
    return 1
}

declare -A previous=()
while :; do
    result=$(get "build/$OBS_PROJECT/_result?arch=aarch64&view=info")
    success=0
    failed=0
    summary="### [$name, revision $revision]($web/package/show/$OBS_PROJECT/$name)"
    for repo in "${targets[@]}"; do
        path="/resultlist/result[@repository='$repo' and @arch='aarch64']"
        pkg="$path/status[@package='$name']"
        row=$(xmlstarlet sel -T -t -v "concat($path/@dirty,'|',$pkg/@code,'|',
            $path/info[@package='$name']/rev,'|',normalize-space($pkg/details))" <<< "$result")
        IFS='|' read -r dirty code built details <<< "$row"
        log="$web/package/live_build_log/$OBS_PROJECT/$name/$repo/aarch64"
        # For a failed build, <info> can still refer to the last success.
        if [[ $dirty != true && $code == failed ]]; then
            built=$(get "build/$OBS_PROJECT/$repo/aarch64/_jobhistory?package=$name&limit=1" |
                xmlstarlet sel -t -v '/jobhistlist/jobhist[@code="failed"]/@rev' -n)
        fi
        if [[ $dirty == true ]]; then
            code=rescheduling
        elif [[ ( $code == succeeded || $code == failed ) && $built != "$revision" ]]; then
            code=outdated
            details="expected revision $revision, last built: ${built:-unknown}"
            if [[ $built =~ ^[0-9]+$ ]] && (( built > revision )); then
                code=superseded
                details="revision $revision was replaced by $built"
            fi
        elif [[ $code == unresolvable ]] && waiting_for_dependency; then
            code=blocked
        fi
        # OBS may briefly show no result or the previous revision after upload.
        case $code in
            ''|unknown|outdated|disabled|broken|unresolvable)
                if (( SECONDS < 180 )); then
                    details="${code:-missing}${details:+: $details}"
                    code=awaiting-scheduler
                elif [[ -z $code || $code == unknown || $code == outdated ]]; then
                    code=not-scheduled
                fi ;;
        esac
        status="${code}${details:+: $details}"
        summary+=$'\n'"- [$repo]($log): $status"
        prefix=
        if [[ $code == succeeded ]]; then
            ((++success))
        elif [[ ! $code =~ $pending && $code != rescheduling && $code != awaiting-scheduler ]]; then
            ((++failed))
            prefix="::error::$name "
        fi
        if [[ ${previous[$repo]:-} != "$status" ]]; then
            echo "$prefix$repo: $status — $log"
        fi
        previous[$repo]=$status
    done
    echo "$(date -u +%T) UTC: $name $success/${#targets[@]} succeeded, $failed failed"
    echo "$summary" > "${GITHUB_STEP_SUMMARY:-/dev/null}"
    if (( success + failed == ${#targets[@]} )); then
        exit "$((failed > 0))"
    fi
    # Finish before the 360-minute Actions job limit so the summary is uploaded.
    if (( SECONDS >= 345 * 60 )); then
        echo "Timed out waiting for $name revision $revision. Re-run with monitor_only to check OBS." |
            tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}" >&2
        exit 1
    fi
    sleep 60
done
