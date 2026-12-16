#!/usr/bin/env bash
set -euo pipefail

step=false
if [[ ${1:-} == --step ]]; then
    step=true
    shift
fi
if (( $# != 3 )); then
    printf 'Usage: [SMOKE_NAMESPACE=namespace] %s [--step] HUB_KUBECONFIG SPOKE_01A_KUBECONFIG SPOKE_01B_KUBECONFIG\n' \
        "$0" >&2
    exit 2
fi
if "$step" && [[ ! -t 0 ]]; then
    printf '%s\n' '--step requires a terminal on stdin.' >&2
    exit 2
fi

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=hack/stage-multikueue-smoke-test/checks.sh
source "$script_dir/checks.sh"

namespace=${SMOKE_NAMESPACE:-amisstea-tenant}
hub_kubeconfig=$1
spoke_kubeconfigs=("$2" "$3")
spoke_names=(kflux-spoke-stg-01a kflux-spoke-stg-01b)
spoke_actors=(SPOKE-A SPOKE-B)
servers=()
for kubeconfig in "$@"; do
    [[ -f "$kubeconfig" ]] || fail "Kubeconfig file not found: $kubeconfig"
    server=$(oc --kubeconfig="$kubeconfig" config view --minify -o 'jsonpath={.clusters[0].cluster.server}')
    [[ -n "$server" && "$server" != "${servers[0]:-}" && "$server" != "${servers[1]:-}" ]] ||
        fail 'Supply kubeconfigs for three distinct clusters, in hub, spoke 01a, spoke 01b order.'
    servers+=("$server")
done

cluster_queue_for() {
    cluster_oc "$1" get "localqueue/$2" -o 'jsonpath={.spec.clusterQueue}'
}

show_queue_routes() {
    local hub_dispatch hub_local spoke_a_local spoke_b_local
    hub_dispatch=$(cluster_queue_for "$hub_kubeconfig" spoke-pipelines-queue)
    hub_local=$(cluster_queue_for "$hub_kubeconfig" pipelines-queue)
    spoke_a_local=$(cluster_queue_for "${spoke_kubeconfigs[0]}" spoke-pipelines-queue)
    spoke_b_local=$(cluster_queue_for "${spoke_kubeconfigs[1]}" spoke-pipelines-queue)

    printf '\nTenant queue routing for %s\n\n' "$namespace"
    awk -v dispatch="$hub_dispatch" -v hub_local="$hub_local" \
        -v spoke_a="$spoke_a_local" -v spoke_b="$spoke_b_local" \
        -v spoke_a_title="${spoke_actors[0]} / ${spoke_names[0]}" \
        -v spoke_b_title="${spoke_actors[1]} / ${spoke_names[1]}" '
        function rule(size,   line) {
            line = sprintf("%*s", size, "")
            gsub(/ /, "─", line)
            return line
        }
        function top(title, width) {
            return "┌─ " title " " rule(width - length(title) - 5) "┐"
        }
        function row(label, width) {
            return sprintf("│ %-*s │", width - 4, label)
        }
        function bottom(width, joint, column) {
            if (joint == "") return "└" rule(width - 2) "┘"
            return "└" rule(column - 1) joint rule(width - column - 2) "┘"
        }
        function enclose(content) {
            return "│ " content " │"
        }
        BEGIN {
            # Size the inner boxes for the live queue names, including the CQ prefix.
            width = 35
            split(dispatch " " hub_local " " spoke_a " " spoke_b, queues)
            for (i in queues) {
                if (length(queues[i]) + 7 > width) width = length(queues[i]) + 7
            }
            middle = int(width / 2)
            hub_width = 2 * width + 9
            spoke_width = width + 4
            exit_column = middle + 2
            gap = "     "
            arrow = sprintf("│    ↓%*s│", width - 7, "")
            dispatch_local = row("LQ spoke-pipelines-queue", width)

            print top("HUB / kflux-hub-stg-01", hub_width)
            print enclose(top("Build dispatch", width) gap top("Non-build", width))
            print enclose(dispatch_local gap row("LQ pipelines-queue", width))
            print enclose(arrow gap arrow)
            print enclose(row("CQ " dispatch, width) gap row("CQ " hub_local, width))
            print enclose(arrow gap row("", width))
            print enclose(row("Check multikueue-spokes", width) gap row("", width))
            print enclose(bottom(width, "┬", middle) gap bottom(width))
            print bottom(hub_width, "┼", exit_column)
            printf "%*s│  MultiKueue selects one spoke\n", exit_column, ""
            printf "%*s├%s┐\n", exit_column, "", rule(spoke_width)
            printf "%*s▼%*s▼\n", exit_column, "", spoke_width, ""

            print top(spoke_a_title, spoke_width) " " top(spoke_b_title, spoke_width)
            print enclose(top("Execution", width)) " " enclose(top("Execution", width))
            print enclose(dispatch_local) " " enclose(dispatch_local)
            print enclose(arrow) " " enclose(arrow)
            print enclose(row("CQ " spoke_a, width)) " " enclose(row("CQ " spoke_b, width))
            print enclose(bottom(width)) " " enclose(bottom(width))
            print bottom(spoke_width) " " bottom(spoke_width)
            print "\nLQ = LocalQueue   CQ = ClusterQueue"
        }
    '
}

show_yaml() {
    local path=$1
    if ! terminal_color_enabled; then
        cat -- "$path"
        return
    fi

    awk '
        BEGIN {
            key = "\033[1;36m"
            value = "\033[33m"
            comment = "\033[2m"
            separator = "\033[1;35m"
            reset = "\033[0m"
        }
        /^[[:space:]]*#/ { print comment $0 reset; next }
        /^---$/ { print separator $0 reset; next }
        match($0, /^[[:space:]]*(-[[:space:]]+)?[[:alnum:]_.\/-]+:/) {
            print key substr($0, 1, RLENGTH) reset value substr($0, RLENGTH + 1) reset
            next
        }
        { print }
    ' "$path"
}

pause_for_enter() {
    printf '\n'
    read -r -p "$1"
}

scene() {
    printf '\n── %s ──\n' "$1"
    if "$step"; then
        pause_for_enter 'Press Enter to submit on the hub… '
    fi
    printf '\n'
}

manifest() {
    local name=$1 queue=$2
    jq --arg name "mk-$name-" --arg queue "$queue" '
        .metadata.generateName = $name |
        if $queue == "pipelines-queue" then del(.metadata.labels["pipelines.appstudio.openshift.io/type"])
        else . end' <<< "$template"
}

submit() {
    local name=$1 queue=$2 type=build
    if [[ "$queue" == pipelines-queue ]]; then
        type=non-build
    fi
    submitted_run=$(manifest "$name" "$queue" |
        cluster_oc "$hub_kubeconfig" create -f - -o 'jsonpath={.metadata.name}')
    event HUB "$submitted_run" "Submitted $type  →  $queue"
}

placement_row() {
    local scene=$1
    shift
    awk -v scene="$scene" -v a="${spoke_names[0]}" -v b="${spoke_names[1]}" '
        { count[$0]++ }
        END { printf "  %-16s  %3d  %7d  %7d\n", scene, count["HUB"], count[a], count[b] }
    ' "$@"
}

printf '\nSTAGE MULTIKUEUE DEMO  /  PIPELINERUN ROUTING\n\n'
printf '  HUB      kflux-hub-stg-01\n  SPOKE-A  %s\n  SPOKE-B  %s\n\n' "${spoke_names[@]}"
printf 'Tenant: %s\n\nChecking queues and worker connections…\n' "$namespace"
cluster_oc "$hub_kubeconfig" wait --for=condition=Active --timeout=60s \
    admissioncheck/multikueue-spokes localqueue/spoke-pipelines-queue localqueue/pipelines-queue \
    "multikueuecluster/${spoke_names[0]}" "multikueuecluster/${spoke_names[1]}" >/dev/null
for kubeconfig in "${spoke_kubeconfigs[@]}"; do
    cluster_oc "$kubeconfig" wait --for=condition=Active --timeout=60s localqueue/spoke-pipelines-queue >/dev/null
done

template=$(cluster_oc "$hub_kubeconfig" create --dry-run=client -f "$script_dir/pipelinerun.yaml" -o json)
for queue in spoke-pipelines-queue pipelines-queue; do
    manifest preflight "$queue" | cluster_oc "$hub_kubeconfig" create --dry-run=server -f - -o json |
        has_route "$queue" || fail "Hub admission did not confirm routing through $queue."
done
printf '\nReady. The tenant queues and both spokes are active.\n'
if "$step"; then
    pause_for_enter 'Press Enter to show hub.yaml… '
    printf '\n── Hub setup manifest (hub.yaml) ──\n\n'
    show_yaml "$script_dir/hub.yaml"

    pause_for_enter 'Press Enter to show spoke.yaml… '
    printf '\n── Setup manifest for both spokes (spoke.yaml) ──\n\n'
    show_yaml "$script_dir/spoke.yaml"

    pause_for_enter 'Press Enter to show the live queue diagram… '
fi

show_queue_routes

if "$step"; then
    pause_for_enter 'Press Enter to show pipelinerun.yaml… '
    printf '\n── PipelineRun template (pipelinerun.yaml) ──\n\n'
    show_yaml "$script_dir/pipelinerun.yaml"
fi

result_dir=$(mktemp -d)
pids=()
cleanup() {
    if (( ${#pids[@]} )); then
        kill "${pids[@]}" 2>/dev/null || true
    fi
    rm -rf -- "$result_dir"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

scene '1  Single build'
submit single spoke-pipelines-queue
validate_run "$submitted_run" spoke-pipelines-queue "$result_dir/single"

scene '2  Build batch across the spokes'
for name in batch-{1..4}; do
    submit "$name" spoke-pipelines-queue
    validate_run "$submitted_run" spoke-pipelines-queue "$result_dir/$name" &
    pids+=("$!")
done
batch_passed=true
for pid in "${pids[@]}"; do
    wait "$pid" || batch_passed=false
done
pids=()
"$batch_passed" || fail 'A batch PipelineRun did not pass validation.'
placement_list=$(sort -u "$result_dir"/batch-*)
mapfile -t placements <<< "$placement_list"
(( ${#placements[@]} == ${#spoke_names[@]} )) || fail "All four batch PipelineRuns executed on $placement_list."
printf '\nBoth spokes executed a build  |  %s  +  %s\n' "${placements[@]}"

scene '3  Non-build on the hub'
submit local pipelines-queue
validate_run "$submitted_run" pipelines-queue "$result_dir/local"

printf '\nPASS  /  VERIFIED PIPELINERUNS BY EXECUTION CLUSTER\n\n'
printf '  %-16s  %3s  %7s  %7s\n' 'Scene' 'HUB' 'SPOKE-A' 'SPOKE-B'
placement_row 'Single build' "$result_dir/single"
placement_row 'Build batch' "$result_dir"/batch-*
placement_row 'Non-build' "$result_dir/local"
printf '\n'
