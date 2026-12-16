# Stage MultiKueue smoke test

Submit PipelineRuns on the Stage hub and verify where they execute and which pod result the hub reports.
Run from the repository root with Bash, `oc`, `jq`, and access to the Stage clusters.

## Set up the tenant

Use a dedicated kubeconfig for each Stage cluster. The commands below save each login to
its cluster's file. Rerun the corresponding login when a session expires.

```bash
kubeconfig_dir="$HOME/.kube/stage-multikueue-smoke-test"
(
  set -e
  umask 077
  mkdir -p "$kubeconfig_dir"

  oc --kubeconfig="$kubeconfig_dir/h01" login --web \
    https://db2f9i5w0oagnq3v683g.vpe.private.us-east.containers.cloud.ibm.com:30974
  oc --kubeconfig="$kubeconfig_dir/s01a" login --web \
    https://db46s4ow0aisav09urtg.vpe.private.us-east.containers.cloud.ibm.com:32252
  oc --kubeconfig="$kubeconfig_dir/s01b" login --web \
    https://db46s5cw093ke2lmfb40.vpe.private.us-east.containers.cloud.ibm.com:30487

  oc --kubeconfig="$kubeconfig_dir/h01" apply -f hack/stage-multikueue-smoke-test/hub.yaml
  oc --kubeconfig="$kubeconfig_dir/s01a" apply -f hack/stage-multikueue-smoke-test/spoke.yaml
  oc --kubeconfig="$kubeconfig_dir/s01b" apply -f hack/stage-multikueue-smoke-test/spoke.yaml
)
```

## Run the demo

The demo defaults to `amisstea-tenant`, which the setup manifests create. To use another tenant,
prefix the command with `SMOKE_NAMESPACE=my-tenant`. The tenant needs `spoke-pipelines-queue` on
the hub and both spokes, plus `pipelines-queue` on the hub for local execution. Kyverno generates
`pipelines-queue` for tenants.

```bash
kubeconfig_dir="$HOME/.kube/stage-multikueue-smoke-test"
./hack/stage-multikueue-smoke-test/demo.sh --step \
  "$kubeconfig_dir/h01" "$kubeconfig_dir/s01a" "$kubeconfig_dir/s01b"
```

Pass the kubeconfigs in hub, spoke 01a, spoke 01b order. Use `--step` to show the manifests and
pause before each scene. Omit `--step` to run all scenes automatically.

