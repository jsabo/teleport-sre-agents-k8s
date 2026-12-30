# An AI agent that watches Kubernetes and fixes it, with a person approving every change in Teleport

[HolmesGPT](https://github.com/HolmesGPT/holmesgpt), an open source SRE
agent, runs in your Kubernetes cluster as a Machine ID bot: its own Teleport
identity, not a shared service account. It checks your workloads every five
minutes, and it can read, and nothing else, until a person approves a specific
change: when something is broken, the agent works out the root cause and
files a Teleport Access Request naming the exact change. Teleport decides
which tools it may call and records every call with its arguments. Nobody
runs the agent; the only human step is the approval.

Everything is standard parts: Teleport roles,
[Access Requests](https://goteleport.com/docs/identity-governance/access-requests/),
Machine ID and MCP access, the upstream
[kubernetes-mcp-server](https://github.com/containers/kubernetes-mcp-server),
Kubernetes RBAC, and the HolmesGPT Helm chart. There is no custom code. The
one image this repository builds is HolmesGPT's own, with Teleport's `tsh`
added.

To hand an agent one incident at a time instead, in a short-lived sandbox,
see [teleport-sre-agents-beams](https://github.com/jsabo/teleport-sre-agents-beams).

To check only when a real alert fires, instead of every five minutes
regardless of whether anything is broken, see
[teleport-agents-on-call](https://github.com/jsabo/teleport-agents-on-call):
a standing bot spawns one short-lived sandbox per alert, so cost tracks real
incidents instead of a fixed schedule.

## What you'll see

Break a workload through Teleport. The agent diagnoses it, files an Access
Request naming the exact change, and once you approve it, makes that one
change and returns to read-only. The full walkthrough with commands
is in [Run the demo](#run-the-demo); here's the architecture:

```mermaid
flowchart LR
  you([You]) -- approve --> tp
  subgraph agentns [Kubernetes: namespace sre-agent]
    op[HolmesGPT operator<br/>every 5 minutes] --> holmes[HolmesGPT]
    tbot[tbot sidecar<br/>bot sre-agent-k8s] -. identity .-> holmes
    holmes -- model API --> tbot
  end
  holmes -- tsh mcp connect --> tp[Teleport<br/>allowed tools, requests, audit]
  tbot -- model API tunnel --> tp
  tp ~~~ app
  app -- tunnel opened from the cluster --> tp
  subgraph k8s [Kubernetes cluster]
    app[Teleport Application Service] --> mcp[kubernetes-mcp-server]
    mcp -- the caller's Teleport token --> api[Kubernetes API and RBAC]
  end
```

## Quickstart: a demo cluster on your machine

The quickstart creates a local Kubernetes cluster named `kind` with
[kind](https://kind.sigs.k8s.io/), connects it to Teleport, and runs the agent
in it. Every connection starts from the cluster and goes out to Teleport over
HTTPS, so it works from a laptop behind NAT. To use a cluster you already
have, see [Use your own cluster](#use-your-own-cluster).

You need:

- A Teleport 19 cluster, for example a [Beams](https://www.beams.run/) tenant.
  `tsh` and `tctl` 19.0.0 or later, signed in
  (`tsh login --proxy=<your proxy>`) as a user who can create roles, apps,
  bots and join tokens.
- An LLM proxy app named `anthropic`: a Teleport app that forwards the
  Anthropic Messages API to a model provider. Beams tenants have one. On
  another cluster, create it with
  [Bring Your Own Inference](https://www.beams.run/docs/llm/byoi/) (Amazon
  Bedrock), and allow the model `anthropic.claude-sonnet-5`.
- Docker, [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation),
  `kubectl`, Helm and `jq`.

### 1. Get the repository and set three variables

```bash
git clone https://github.com/jsabo/teleport-sre-agents-k8s.git
cd teleport-sre-agents-k8s
PROXY=<your proxy>       # for example example.teleport.sh, without :443
CLUSTER=kind
TELEPORT_CLUSTER_NAME=$(tsh status --format=json | jq -r .active.cluster)
```

Run every command below from this directory, in this shell.

### 2. Create the roles

```bash
tctl create -f teleport/roles.yaml
```

| Role | Give it to |
|---|---|
| `sre-agent` | the agent's bot (step 5 does this) |
| `sre-agent-approver` | the people who approve changes |
| `sre-agent-write` | nobody: only an approved request grants it |

Add `sre-agent-approver` to yourself. For a local user (password or
passkey), this keeps your other roles:

```bash
me=$(tsh status --format=json | jq -r .active.username)
roles=$(tctl get "users/$me" --format=json | jq -r '.[0].spec.roles | join(",")')
tctl users update "$me" --set-roles="$roles,sre-agent-approver"
```

With SSO, map the roles in your identity provider instead. Then sign out and
in again, so your certificate carries the new roles:

```bash
tsh logout --proxy=$PROXY && tsh login --proxy=$PROXY
```

### 3. Create the demo cluster

```bash
sed "s/TELEPORT_PROXY/$PROXY/" demo/kind.yaml | kind create cluster --config=-
```

Its API server already trusts Teleport's tokens for the app `k8s-mcp-kind`.
The install steps use kind's admin context, `kind-kind`; you run the demo
itself through Teleport.

### 4. Connect the cluster to Teleport

Create the namespaces the agent may fix and install the MCP server:

```bash
kubectl --context kind-kind apply -f demo/namespaces.yaml
helm upgrade --install sre-mcp cluster/sre-mcp --kube-context kind-kind \
  --namespace sre-mcp --create-namespace \
  --set cluster=$CLUSTER --set teleportProxy=$PROXY \
  -f demo/values.yaml
```

Run a Teleport agent in the cluster. Its Application Service serves the
agent's MCP app. It joins with a token that expires after 15 minutes and
opens a tunnel out to Teleport:

```bash
helm repo add teleport https://charts.releases.teleport.dev && helm repo update
token=$(tctl tokens add --type=app --ttl=15m --format=text)
helm install teleport-sre-agent teleport/teleport-kube-agent --version 19.0.1 \
  --kube-context kind-kind --namespace teleport-sre-agent --create-namespace \
  --set roles=app --set proxyAddr=$PROXY:443 --set authToken="$token" \
  --set "appResources[0].labels.mcp-cluster=$CLUSTER"
```

Register the app and check it:

```bash
sed "s/KUBE_CLUSTER/$CLUSTER/g" cluster/mcp-app.yaml | tctl create
tsh mcp ls
```

`k8s-mcp-kind` is listed as an MCP server; its Allowed Tools column shows your
own roles' tools, not the agent's.

### 5. Create the agent's bot

The bot `sre-agent-k8s` holds the role `sre-agent`. Its join token lets only
the ServiceAccount `sre-agent/sre-agent` of this cluster join, proven by a
token the cluster signs; the command pins the cluster's public signing keys
in it:

```bash
sed "s|CLUSTER_JWKS|$(kubectl --context kind-kind get --raw /openid/v1/jwks)|" teleport/bot.yaml | tctl create -f
```

### 6. Install the agent

Create its namespace, ServiceAccount and tbot configuration, then install
HolmesGPT with its operator:

```bash
sed "s/PROXY_HOST/$PROXY/" agent/tbot.yaml | kubectl --context kind-kind apply -f -
helm repo add robusta https://robusta-charts.storage.googleapis.com && helm repo update
sed -e "s/PROXY_HOST/$PROXY/g" -e "s/TELEPORT_CLUSTER_NAME/$TELEPORT_CLUSTER_NAME/" agent/values.yaml |
  helm install sre-agent robusta/holmes --version 0.49.0 \
    --kube-context kind-kind --namespace sre-agent -f - \
    --set-file customSkills.teleport-autonomous-fix.content=agent/skills/teleport-autonomous-fix/SKILL.md \
    --wait
```

Check that the pod is `2/2 Running` and that HolmesGPT reached the cluster's
MCP server:

```bash
kubectl --context kind-kind -n sre-agent get pods
kubectl --context kind-kind -n sre-agent logs deploy/sre-agent-holmes -c holmes | grep 'Toolset kind'
```

The log shows `✅ Toolset kind` about 30 seconds after the pod starts.

### 7. Start the schedule

```bash
kubectl --context kind-kind apply -f agent/check.yaml
```

The agent now runs every five minutes, on the minute. With nothing broken,
each run passes quickly. For a live demo, pause this right after — see
[Run the demo](#run-the-demo).

## Demo scenarios

Each demo namespace holds one common failure:

| Namespace | What you see | Root cause | The fix the agent requests |
|---|---|---|---|
| `demo-oomkill` | CrashLoopBackOff, OOMKilled | the container needs 200 MiB, its limit is 128Mi | raise the memory limit |
| `demo-image-pull` | ImagePullBackOff | the image tag does not exist | set a valid tag |
| `demo-disk-full` | CrashLoopBackOff, "No space left on device" in the log | writes a 64 MiB index to a cache volume capped at 16Mi | raise the volume's `sizeLimit` |
| `demo-bad-config` | CreateContainerConfigError | refers to ConfigMap `app-confg`; the real one is `app-config` | correct the reference |
| `demo-readiness` | Running but 0/1 Ready; the Service has no endpoints | the readiness probe checks port 8080, nginx listens on 80 | point the probe at port 80 |
| `demo-pending` | Pending, FailedScheduling: Insufficient cpu | requests 64 CPUs | lower the CPU request |

Tested with all six broken at once: every request named the field, the old
value and the new value; every change matched its approved reason; no
workload got a second request while one was waiting, and every workload ended
healthy.

A denied request kept its workload untouched until the request expired; then
the next run filed a new one. So did a request left unapproved.

## Run the demo

Keep three windows open:

| Window | What it shows |
|---|---|
| A terminal watching the workloads | the broken pods, then the fix landing |
| A terminal watching the agent | each run's result |
| The Teleport Web UI | the requests to approve, then the Audit Log |

The schedule in `agent/check.yaml` checks every five minutes regardless of
what you're doing by hand, and a scheduled run can land in the middle of
yours and file duplicate requests for the same workloads — harmless
(Teleport denies the duplicate), but confusing to watch live. Pause it
first:

```bash
kubectl --context kind-kind -n sre-agent patch scheduledhealthcheck sre-agent \
  --type=merge -p '{"spec":{"enabled":false}}'
```

Drive every stage yourself with `agent/check-now.yaml` instead of waiting on
the clock. Each `kubectl create` against it starts a fresh run at once
(`generateName`, no conflict with earlier runs):

1. **Break, and run now:**

   ```bash
   kubectl --context kind-kind apply -f demo/scenarios/
   kubectl --context kind-kind create -f agent/check-now.yaml
   kubectl --context kind-kind -n sre-agent get healthchecks -w
   ```

   Wait for the newest HealthCheck to show `Completed` before continuing.

2. **Approve all six at once, then run now again:**

   ```bash
   tsh request ls --format=json | jq -r '.[] | select(.spec.state==1) | .metadata.name' \
     | xargs -I{} tsh request review --approve --reason="demo" {}
   kubectl --context kind-kind create -f agent/check-now.yaml
   kubectl --context kind-kind -n sre-agent get healthchecks -w
   ```

   Wait for `Completed` again — this run only switches to the approved
   request, it doesn't apply the fix yet.

3. **Run now a third time to apply the fixes:**

   ```bash
   kubectl --context kind-kind create -f agent/check-now.yaml
   kubectl --context kind-kind get pods -A -l demo=workload -w
   ```

   Watch the pods turn healthy in the first terminal.

Never fire `agent/check-now.yaml` again before the current HealthCheck shows
`Completed`. Overlapping runs file duplicate requests for the same
workloads, and Teleport denies the duplicates — harmless, but it adds noise
and confusion mid-demo.

When you're done, resume the schedule:

```bash
kubectl --context kind-kind -n sre-agent patch scheduledhealthcheck sre-agent \
  --type=merge -p '{"spec":{"enabled":true}}'
```

**Reset for the next demo.** Apply the scenarios again, all of them or one
file, as often as you like. Because the Deployments use the `Recreate`
strategy, the fixed pod is replaced rather than kept running beside the
broken one:

```bash
kubectl apply -f demo/scenarios/
```

An approved request stays valid for the rest of its 30-minute window (see
[Limits](#limits)), and the agent reuses it if the same workload breaks the
same way again. To make the agent ask again, delete the old request first:

```bash
tsh request ls
tctl requests rm <request ID>
```

### Run it with no manual waiting

The steps above still need you watching for `Completed` and typing the next
command. `demo/run-demo.sh` does the same stages back to back, starting the
next the instant the previous one finishes and stopping as soon as every
workload is healthy, and approves every pending request itself instead of
waiting for a click:

```bash
demo/run-demo.sh
```

It pauses the schedule first and resumes it on exit, even if you interrupt
it, so it's safe to run alongside the "three windows" above — they'll just
show the same run-now sequence happening automatically. It needs `kubectl`,
`tsh` and `jq`, already signed in and pointed at the cluster, same as the
manual steps. For a cluster other than the quickstart's, set `CONTEXT` and
`NAMESPACE`:

```bash
CONTEXT=my-cluster NAMESPACE=sre-agent demo/run-demo.sh
```

### Run it on the real 5-minute schedule

This is the product's actual steady-state behavior: no pausing, no
`agent/check-now.yaml`, each stage waits for its own slot in the schedule.
It's noticeably slower than the methods above, so it isn't the path to use
for a timed demo slot — and don't run it at the same time as the manual
path above; the two will race.

1. **Break the workloads.** Break all six and watch them. The agent reaches
   this cluster through the MCP app, not through Teleport Kubernetes Access,
   so this is plain `kubectl` against the local cluster, not something
   audited by Teleport. The `demo: workload` label on each scenario's pods
   (`demo/scenarios/`) picks out exactly these six pods across all six
   namespaces:

   ```bash
   kubectl --context kind-kind apply -f demo/scenarios/
   kubectl --context kind-kind get pods -A -l demo=workload -w
   ```

2. **Watch the agent.** In a second terminal. Each run is a HealthCheck; its
   result is `fail` while anything is broken, and its message lists each
   broken workload and what happens next:

   ```bash
   kubectl --context kind-kind -n sre-agent get healthchecks -w
   ```

   To see the latest run's message:

   ```bash
   kubectl --context kind-kind -n sre-agent get healthchecks \
     --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1].status.message}'
   ```

3. **Approve.** Within five minutes the agent files one request per broken
   workload. In the Web UI, open Access Requests, read each reason, and
   approve it. Or from a terminal:

   ```bash
   tsh request ls
   tsh request review --approve --reason="<why>" <request ID>
   ```

   Approve within the request's 30-minute window (see [Limits](#limits)) or it
   expires and the next run files a new one.

4. **Watch the fix land.** The next run switches to an approved request; the
   run after that makes the changes, checks the workloads, and returns to
   read-only. Your first terminal shows the new pods start and turn Ready.

## Where to see what the agent did

| What | Where |
|---|---|
| Each run's result and summary | `kubectl -n sre-agent get healthchecks`, and the `message` of each |
| Every tool call, its arguments, and whether it was allowed | Web UI: Audit Log, MCP events, user `bot-sre-agent-k8s` |
| Each request, its reason, and who reviewed it | Web UI: Access Requests, and the Audit Log |
| Each Kubernetes API call the agent makes | the cluster's API audit log, if enabled, as `teleport-oidc:bot-sre-agent-k8s` |

From a terminal, instead of the Web UI:

```bash
tctl investigate --user=bot-sre-agent-k8s --event-type=mcp.session.request \
  --from=10m --format=text
```

Its `Resource` column reads `UNKNOWN TARGET RESOURCE` for this event
type — the tool name is still there, in `--format=json`'s
`event_data.message.params.name`. To see just the writes, with the exact
change each one made:

```bash
tctl investigate --user=bot-sre-agent-k8s --event-type=mcp.session.request \
  --from=2h --limit=500 --format=json \
  | jq -r '.data[] | select(.event_data.message.method=="tools/call") |
      select(.event_data.message.params.name as $n |
        ["resources_create_or_update","resources_scale","pods_delete"] | index($n)) |
      "=== \(.event_data.time)  \(.event_data.message.params.name) ===\n\(.event_data.message.params.arguments.resource // .event_data.message.params.arguments)"'
```

`--limit` caps at 500 on this tenant; raise `--from` for fixes further back.

## Use your own cluster

The agent can run in any cluster and reach many: it needs only outbound HTTPS
to Teleport. The clusters it checks are those connected to Teleport as in
quickstart steps 3 and 4.

**Connect each cluster to check.** The steps are quickstart steps 3 and 4,
with four differences. You need admin `kubectl` access and the ability to
configure the cluster's API server.

1. **Name it.** Set `CLUSTER=<name>`, for example its name in `tsh kube ls`,
   and point `kubectl` at it.
2. **Make its API server trust Teleport** instead of quickstart step 3.
   Follow [docs/kubernetes-trust.md](docs/kubernetes-trust.md) for
   self-managed clusters, EKS, AKS or GKE. You need your proxy address and
   the app URI,
   `mcp+http://sre-mcp-<name>.sre-mcp.svc.cluster.local:8080/mcp`. This is a
   one-time setting.
3. **Choose the namespaces the agent may fix.** In quickstart step 4, create
   your namespaces and replace `-f demo/values.yaml` with
   `--set 'remediateNamespaces={payments,checkout}'`. The install fails if a
   listed namespace does not exist. Skip `demo/namespaces.yaml` unless you
   want the scenarios there too.
4. **Serve only the app.** In quickstart step 4, use your cluster's context
   instead of `kind-kind`, create the token with `--type=app`, and install
   the agent with `--set roles=app`, without `kubeClusterName` and `labels`.
   Your cluster is usually already in Teleport Kubernetes Access, and a
   second Kubernetes Service under the same name would conflict with it.

**Tell the agent about it.**

1. In `agent/values.yaml`, copy the `kind` entry under `mcp_servers` and put
   the cluster's name in all three places.
2. In `agent/check.yaml` and `agent/check-now.yaml`, name the cluster and the
   namespaces to check in the query.
3. Re-run the `helm install` from quickstart step 6 as `helm upgrade`, and
   `kubectl apply -f agent/check.yaml`.

**Run the agent in another cluster** by using that cluster's context in
quickstart steps 5 and 6: the join token pins the signing keys of the
cluster the agent runs in.

## Make it real

- **Approve from Slack or Teams:** Teleport shows pending requests in the Web
  UI; for Slack, Microsoft Teams, PagerDuty and others, add an
  [access request plugin](https://goteleport.com/docs/identity-governance/access-request-plugins/).
- **Change how often it runs:** edit `schedule` in `agent/check.yaml`, a cron
  expression, and apply it again. Each run that finds nothing new is short,
  but it is still a model call.
- **Pause it:** set `enabled: false` in the `spec` of `agent/check.yaml` and
  apply it, or `kubectl -n sre-agent delete scheduledhealthcheck sre-agent`.
- **Stop the agent now:** `tctl lock --user=bot-sre-agent-k8s` blocks the
  bot everywhere, mid-run. `tctl rm lock/<lock name>` lifts it.
- **Change the model:** `modelList` in `agent/values.yaml`. The tunnel in
  `agent/tbot.yaml` names the LLM proxy app.
- **Upgrade:** the versions are pinned in `image/Dockerfile` (HolmesGPT and
  `tsh`), `agent/values.yaml` (the image, the operator and tbot), the
  HolmesGPT chart version in quickstart step 6,
  `cluster/sre-mcp/values.yaml` (kubernetes-mcp-server) and the Application
  Service chart in quickstart step 4. To build the image yourself, fork this
  repository: `.github/workflows/image.yaml` pushes it to your GitHub
  Container Registry.

## How it works

1. **The schedule.** The HolmesGPT operator turns the ScheduledHealthCheck in
   `agent/check.yaml` into a HealthCheck every five minutes and sends it to
   the HolmesGPT server in the same namespace. The server runs the check: the
   model reads the question, loads the skill
   `agent/skills/teleport-autonomous-fix/SKILL.md`, and calls tools.
2. **The identity.** tbot, Teleport's Machine ID agent, runs as a sidecar. It
   joins as the bot `sre-agent-k8s` with the pod's own ServiceAccount token
   (the `kubernetes` join method), so there is no secret to store or rotate.
   It runs two services: a sign-in socket that lets `tsh` in the HolmesGPT
   container sign in as the bot, and a local tunnel to the LLM proxy app for
   the model API.
3. **One path to each cluster.** The Helm chart `cluster/sre-mcp` runs
   kubernetes-mcp-server in the cluster, and Teleport serves it as the MCP
   app `k8s-mcp-<cluster>`. (MCP, the Model Context Protocol, is how agents
   call tools.) HolmesGPT's own Kubernetes tools are off and its
   ServiceAccount has no permissions; its only route to a cluster is
   `tsh mcp connect k8s-mcp-<cluster>`.
4. **Reads are standing.** The role `sre-agent` allows ten read tools: pods,
   events, logs and resources. Teleport hides every other tool.
5. **Writes need an approved request.** The bot holds `sre-agent` directly
   (`direct_unscoped_role_assignment` in `teleport/bot.yaml`), so it can file
   Access Requests like a user. It requests the role `sre-agent-write` on one
   cluster's app, with every change in the reason. A person approves or
   denies it; see [Limits](#limits) for how long the request and the access it
   grants are valid.
6. **More than one run per fix.** HolmesGPT fixes each run's tool list when
   the run starts, so a run that switches credentials with
   `tsh login --request-id` can't use the write tools in that same run — only
   once a later run starts after Teleport's tools re-list
   (`TOOLSET_STATUS_REFRESH_INTERVAL_SECONDS`, 5 seconds) has caught up. In
   practice that's usually three runs from a cold start: file the request,
   switch to it, then apply the change. Every run starts with `tsh logout`
   and `tsh login`, so each starts read-only with a fresh certificate.
7. **Every call runs as the caller.** Teleport adds a token for the caller to
   each request (`Authorization: Bearer {{internal.id_token}}`, valid for at
   most 10 minutes). kubernetes-mcp-server passes it on to the Kubernetes
   API, which trusts Teleport as an OIDC issuer and sees the user
   `teleport-oidc:bot-sre-agent-k8s` in the groups `teleport-oidc:<role>`.
8. **Kubernetes enforces the same limits.** The group
   `teleport-oidc:sre-agent` is bound to the built-in `view` ClusterRole,
   which cannot read Secrets. The group `teleport-oidc:sre-agent-write` may
   update and scale workloads and delete pods, only in the namespaces you
   list, and the token carries it only while a request is approved. The MCP
   server's own ServiceAccount has no permissions, and a call without a token
   gets 401.

| Who | Can read | Can change |
|---|---|---|
| The bot holding `sre-agent` | workloads, events and logs in every connected cluster, not Secrets | nothing |
| The bot with an approved `sre-agent-write` | the same | workloads in the listed namespaces of one cluster, for up to 30 minutes |
| Anything that reaches the MCP server without Teleport | nothing | nothing |

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `unknown field "direct_unscoped_role_assignment"` from `tctl create` | `tctl` is older than 19.0.0. Some tenants' client tools lag the cluster: install `tctl` 19 and run it with `TELEPORT_TOOLS_VERSION=off`. |
| The tbot container restarts; its log shows a join error | the join token's signing keys do not match the cluster the pod runs in, or the audience is not the Teleport cluster name. Re-run quickstart step 5 with the right context, and check `TELEPORT_CLUSTER_NAME`. |
| `❌ Toolset kind` in the HolmesGPT log | `tsh` could not reach `k8s-mcp-kind`: check `tsh mcp ls` as yourself, and the `tsh-login` init container's log. |
| A run's message says it could not call the model, or `output_format` | the LLM proxy app is missing, has another name than in `agent/tbot.yaml`, or does not allow the model `anthropic.claude-sonnet-5`. |
| A run's message says the change will be applied in the next run, again and again | expected once, right after a switch — the next run applies it. If it keeps repeating, check that `TOOLSET_STATUS_REFRESH_INTERVAL_SECONDS` is set in `agent/values.yaml`. |
| A tool call fails with 401 | the API server does not accept the token: check the API server trust, and that the Application Service is v19. |
| A tool call fails with 403 naming `teleport-oidc:bot-sre-agent-k8s` | Kubernetes RBAC refused it: a namespace not in `remediateNamespaces`, or a Secret. |
| `k8s-mcp-<cluster>` missing from `tsh mcp ls` | no Teleport agent serves it: check the `teleport-sre-agent` pod and its `mcp-cluster` label. With kind, the machine running it must be awake. |

## Uninstall

1. Stop and remove the agent, then its bot. The HolmesGPT chart leaves its
   CustomResourceDefinitions behind; delete them too:

   ```bash
   kubectl --context kind-kind delete -f agent/check.yaml
   helm uninstall sre-agent -n sre-agent --kube-context kind-kind --wait
   kubectl --context kind-kind delete -f agent/tbot.yaml
   kubectl --context kind-kind delete crd healthchecks.holmesgpt.dev \
     scheduledhealthchecks.holmesgpt.dev triggeredhealthchecks.holmesgpt.dev
   tctl bots rm sre-agent-k8s
   tctl tokens rm sre-agent-k8s
   ```

2. Remove each cluster's app and what you installed in the cluster.
   For the quickstart cluster, stop the Application Service first so it
   leaves Teleport at once; deleting the cluster removes everything else
   (and makes the commands in step 1 unnecessary):

   ```bash
   helm uninstall teleport-sre-agent -n teleport-sre-agent --kube-context kind-kind
   tctl rm app/k8s-mcp-kind
   kind delete cluster --name kind
   ```

   For your own cluster:

   ```bash
   tctl rm app/k8s-mcp-<cluster>
   helm uninstall teleport-sre-agent -n teleport-sre-agent
   helm uninstall sre-mcp -n sre-mcp
   kubectl delete namespace sre-mcp teleport-sre-agent
   kubectl delete -f demo/scenarios/ -f demo/namespaces.yaml   # if you installed the scenarios
   ```

   Then undo the API server setting from
   [docs/kubernetes-trust.md](docs/kubernetes-trust.md).

3. Take the roles off every user that holds them, sign out and in again,
   then delete the roles. A role that is still on your own certificate
   cannot be deleted cleanly.

   ```bash
   tctl rm role/sre-agent-write
   tctl rm role/sre-agent-approver
   tctl rm role/sre-agent
   ```

## Limits

- An approval grants the three write tools on one cluster's app for up to
  30 minutes, not one specific call, and approved requests for the same
  cluster share one switch. The skill tells HolmesGPT to make only the calls
  in approved reasons, and the audit log shows exactly which calls it made.
  Within those 30 minutes, the agent applies an approved change again if the
  workload breaks the same way again; `tctl requests rm` ends a request
  early.
- A fix takes two to four runs after approval, usually two: up to twenty
  minutes on the default schedule. `agent/check-now.yaml` starts a run at
  once.
- A request waits at most 30 minutes for approval (`max_duration` in
  `teleport/roles.yaml`), and the fix needs a few more runs after it.
  Approve well within that window, or it expires first and the next run
  files it again.
- Runs must not overlap: they share one `tsh` profile. Runs here took up to
  170 seconds, well inside the five-minute schedule. Don't shorten the
  schedule below that without re-measuring.
- The operator starts a timed-out run again (`holmesApiTimeout` in
  `agent/values.yaml`, set to 600 seconds), so keep that above the slowest
  run and the schedule longer than that. Start a run with
  `agent/check-now.yaml` only when the newest HealthCheck shows `Completed`.
- The operator keeps every run as a HealthCheck: about 290 a day on the
  default schedule. HolmesGPT 0.49.0 reads a cleanup setting but never acts
  on it. Delete old runs with
  `kubectl -n sre-agent delete healthchecks -l holmesgpt.dev/scheduled-by=sre-agent`.
- The write group may update and scale Deployments, StatefulSets and
  DaemonSets and delete Pods. It cannot read Secrets, change ConfigMaps or
  RBAC, or create anything. Edit `cluster/sre-mcp/templates/rbac.yaml` to
  allow more.
- HolmesGPT's shell can run only the `tsh` commands listed in
  `agent/values.yaml`. What it can request is limited by Teleport, not by the
  shell: `sre-agent` can request only `sre-agent-write`.

## Tested with

Teleport 19 (Beams tenant) with `tsh` 18.11.10 and `tctl` 19.0.2,
HolmesGPT 0.49.0 and its chart, tbot 19.0.2, kubernetes-mcp-server v0.1.3,
the `teleport-kube-agent` chart 19.0.1, `claude-sonnet-5` through Amazon
Bedrock, Helm 4.3.1, and kind v0.33.0 (Kubernetes v1.37.0).

## Layout

| Path | Contents |
|---|---|
| `teleport/roles.yaml` | Roles `sre-agent`, `sre-agent-write`, `sre-agent-approver` |
| `teleport/bot.yaml` | The bot `sre-agent-k8s` and its `kubernetes` join token |
| `agent/tbot.yaml` | The namespace, the ServiceAccount, and the tbot configuration |
| `agent/values.yaml` | HolmesGPT chart values: the image, the operator, the tbot sidecar, the clusters, the model, the shell allow-list, toolsets off |
| `agent/skills/teleport-autonomous-fix/SKILL.md` | What each run does: check, file requests, apply approved ones |
| `agent/check.yaml` | The schedule and the question |
| `agent/check-now.yaml` | The same question, for one run now |
| `image/Dockerfile` | HolmesGPT with `tsh` added |
| `.github/workflows/image.yaml` | Builds the image for amd64 and arm64 |
| `cluster/sre-mcp/` | Helm chart: kubernetes-mcp-server and the Kubernetes RBAC for both groups |
| `cluster/mcp-app.yaml` | The Teleport MCP app for one cluster, with the token header |
| `cluster/apiserver/authentication-config.yaml` | API server configuration for self-managed clusters |
| `docs/kubernetes-trust.md` | Trusting Teleport's tokens on self-managed clusters, EKS, AKS and GKE |
| `demo/kind.yaml` | The quickstart cluster, with its API server trusting Teleport |
| `demo/namespaces.yaml` | The six demo namespaces |
| `demo/scenarios/` | The six broken workloads, one file each, all labeled `demo: workload` |
| `demo/values.yaml` | Chart values that open the demo namespaces to approved changes |
| `demo/run-demo.sh` | Runs `check-now` again and again, approving as it goes, with no manual waiting |
