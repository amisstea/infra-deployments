#!/usr/bin/env bash
# namespace, hub_kubeconfig and the spoke arrays are set by the calling script.
# shellcheck disable=SC2154

fail() {
    printf 'FAIL %s\n' "$*" >&2
    exit 1
}

cluster_oc() {
    local kubeconfig=$1
    shift
    oc --request-timeout=15s --kubeconfig="$kubeconfig" -n "$namespace" "$@"
}

terminal_color_enabled() {
    [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]
}

event() {
    local cluster=$1 run=$2 message=$3 color='' reset=''
    if terminal_color_enabled; then
        case "$cluster" in
            HUB) color=$'\e[1;36m' ;;
            SPOKE-A) color=$'\e[1;35m' ;;
            SPOKE-B) color=$'\e[1;34m' ;;
            PASS) color=$'\e[1;32m' ;;
        esac
        reset=$'\e[0m'
    fi
    printf '%3ss  %s%-7s%s  %-26s  %s\n' "$SECONDS" "$color" "$cluster" "$reset" "$run" "$message"
}

has_route() {
    local queue=$1
    jq -e --arg queue "$queue" '
        .metadata.labels["kueue.x-k8s.io/queue-name"] == $queue and
        ((.spec.managedBy == "kueue.x-k8s.io/multikueue") == ($queue == "spoke-pipelines-queue"))
    ' >/dev/null
}

task_pod() {
    jq -r '
        [.items[] | select(.kind == "Pod")] as $pods |
        first(.items[] | select(.kind == "TaskRun") as $task |
            $pods[] | select(.metadata.name == $task.status.podName) |
            [$task.metadata.name, .metadata.name, .status.phase // "Pending"] | @tsv) // empty'
}

validate_run() (
    local run=$1 queue=$2 result_file=$3
    local selector="tekton.dev/pipelineRun=$run" deadline=$((SECONDS + 300))
    local hub_run uid workload='' workload_name quota check admitted selected candidates actual_queue
    local condition reason children state previous_state='' evidence task pod phase last_pod_state=''
    local execution_pod='' actor=HUB cluster=HUB result i
    local hub_queue=cluster-pipeline-queue
    if [[ "$queue" == "spoke-pipelines-queue" ]]; then
        hub_queue='cluster-spoke-pipeline-queue'
    fi

    hub_run=$(cluster_oc "$hub_kubeconfig" get "pipelinerun/$run" -o json)
    uid=$(jq -er '.metadata.uid' <<< "$hub_run")
    has_route "$queue" <<< "$hub_run" || fail "$run did not enter the expected hub queue ($queue)."

    while (( SECONDS < deadline )); do
        # Sample the children after the hub status so a fast completion gets a fresh pod check.
        children=$(cluster_oc "$hub_kubeconfig" get taskruns,pods -l "$selector" -o json)
        if [[ "$queue" == "spoke-pipelines-queue" ]]; then
            jq -e '.items | length == 0' <<< "$children" >/dev/null ||
                fail "$run created a TaskRun or pod on the hub."
        fi

        workload=$(cluster_oc "$hub_kubeconfig" get workloads -o json | jq -c --arg uid "$uid" '
            first(.items[] | select(any(.metadata.ownerReferences[]?; .uid == $uid))) // empty')
        if [[ -n "$workload" ]]; then
            state=$(jq -r '
                def condition($type): first(.status.conditions[]? | select(.type == $type) | .status) // "-";
                [.metadata.name, condition("QuotaReserved"),
                 (first(.status.admissionChecks[]? | select(.name == "multikueue-spokes") | .state) // "-"),
                 condition("Admitted"), .status.clusterName // "-",
                 ((.status.nominatedClusterNames // [] | join(",")) | if . == "" then "-" else . end),
                 .status.admission.clusterQueue // "-"] | @tsv' <<< "$workload")
            IFS=$'\t' read -r workload_name quota check admitted selected candidates actual_queue <<< "$state"
            if [[ "$state" != "$previous_state" ]]; then
                if [[ -z "$previous_state" ]]; then
                    event HUB "$run" "Workload $workload_name"
                fi
                if [[ "$queue" == "spoke-pipelines-queue" ]]; then
                    event HUB "$run" "Quota=$quota  MultiKueue=$check  Admitted=$admitted"
                    [[ "$candidates" == - ]] || event HUB "$run" "Considering $candidates"
                    [[ "$selected" == - ]] || event HUB "$run" "Selected $selected"
                else
                    event HUB "$run" "Quota=$quota  Admitted=$admitted  Queue=$actual_queue"
                fi
                previous_state=$state
            fi

            if [[ "$queue" == "pipelines-queue" && ( "$selected" != - || "$check" != - || "$candidates" != - ) ]]; then
                fail "$run entered MultiKueue admission for a non-build run."
            fi

            if [[ "$admitted" == True && "$actual_queue" == "$hub_queue" ]]; then
                evidence=''
                if [[ "$queue" == "pipelines-queue" ]]; then
                    evidence=$(task_pod <<< "$children")
                elif [[ "$check" == Ready && "$selected" != - ]]; then
                    for i in "${!spoke_kubeconfigs[@]}"; do
                        if [[ -n ${spoke_names[i]:-} && ${spoke_names[i]} != "$selected" ]]; then
                            continue
                        fi
                        evidence=$(cluster_oc "${spoke_kubeconfigs[i]}" get taskruns,pods -l "$selector" -o json | task_pod)
                        if [[ -n "$evidence" ]]; then
                            cluster=$selected
                            actor=${spoke_actors[i]:-SPOKE}
                            break
                        fi
                    done
                fi
                if [[ -n "$evidence" && "$evidence" != "$last_pod_state" ]]; then
                    IFS=$'\t' read -r task pod phase <<< "$evidence"
                    if [[ -z "$last_pod_state" ]]; then
                        event "$actor" "$run" "TaskRun $task"
                    fi
                    event "$actor" "$run" "Pod $pod [$phase]"
                    last_pod_state=$evidence
                    if [[ "$phase" == Running || "$phase" == Succeeded ]]; then
                        execution_pod=$pod
                    fi
                fi
            fi
        fi

        condition=$(jq -r '.status.conditions[]? | select(.type == "Succeeded") | .status' <<< "$hub_run")
        if [[ "$condition" == False ]]; then
            jq '.status.conditions' <<< "$hub_run" >&2
            fail "$run failed as reported by the hub."
        fi
        if [[ "$condition" == True ]]; then
            [[ -n "$execution_pod" ]] || fail "$run succeeded before execution was observed on the expected cluster."
            result=$(jq -r '.status.results[]? | select(.name == "pod-name") | .value' <<< "$hub_run")
            [[ "$result" == "$execution_pod" ]] || fail "Expected $run to return pod-name=$execution_pod, got '$result'."
            event HUB "$run" "Succeeded=True  pod-name=$result"
            if [[ "$queue" == "spoke-pipelines-queue" ]]; then
                event PASS "$run" "Executed on $cluster, no hub TaskRun or pod observed"
            else
                event PASS "$run" "Executed on the hub through pipelines-queue"
            fi
            printf '%s\n' "$cluster" > "$result_file"
            return 0
        fi

        sleep 2
        hub_run=$(cluster_oc "$hub_kubeconfig" get "pipelinerun/$run" -o json)
    done

    if [[ -n "$workload" ]]; then
        jq '{name: .metadata.name, status: .status}' <<< "$workload" >&2
    fi
    reason=$(jq -r '.status.conditions[]? | select(.type == "Succeeded") | .reason' <<< "$hub_run")
    fail "Timed out waiting for $run (hub Succeeded=${condition:-unset}, reason=${reason:-unset})."
)
