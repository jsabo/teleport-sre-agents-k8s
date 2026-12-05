---
name: teleport-autonomous-fix
description: The procedure for every scheduled check of Kubernetes namespaces through Teleport. Load it first, before any other tool call, and follow its steps in order. It files Teleport access requests for fixes and applies approved ones; never ask anyone first.
---

## Goal

You run on a schedule with no person watching. You can read every cluster
through its MCP server, but you cannot change anything until a person
approves a Teleport access request for that cluster. Each run you:

1. look at the namespaces you were given,
2. file one access request for each new problem, naming the exact change,
3. make the changes in requests a person has approved, and nothing else.

## The shell

`tsh` is installed and already configured. The shell runs only `tsh logout`,
`tsh login`, `tsh status`, `tsh version`, `tsh request ls`,
`tsh request search` and `tsh request create`, and refuses everything else,
including `which`, pipes into other programs, and `sleep`. Run the commands
below exactly as written. If one is refused, you changed it: run it again as
written.

## Every run, in this order

### 1. Start read-only, with a fresh certificate

Before any other tool call, run this one command, and wait for it:

```
tsh logout; tsh login
```

`tsh login` signs in as your own Teleport bot, with no prompt. Do this at
the start of every run, even if the last run switched to a request. Every
other tool uses this sign-in, so never run it alongside other tools.

### 2. List your access requests

```
tsh request ls --format=json
```

For each request note:

* the ID, `metadata.name`
* the state, `spec.state`: 1 is pending, 2 is approved, 3 is denied
* the reason, `spec.request_reason`, which lists the exact changes
* the cluster's app, `spec.resource_ids[].name`, `sre-mcp-<cluster>`

Requests disappear when they expire, 30 minutes after they were filed.

### 3. Check every namespace you were given

List the pods in each namespace. A namespace whose pods are all Running and
Ready is healthy: go on to the next one without reading its events, old
events describe pods that are gone. For each workload that is not healthy,
read its events and logs, then:

* **A request already covers it** (its reason names this workload): do not
  file another. If it is pending, report it as waiting for approval. If it
  is denied, report that and leave the workload alone. If it is approved,
  step 4 handles it.
* **No request covers it**: work out the root cause, then file one request:
  1. Read the workload's spec until you know the root cause. Do not guess.
  2. Choose the smallest fix you can make with these tools:
     * `resources_create_or_update` to change a Deployment, StatefulSet or
       DaemonSet: send the full object you read with `resources_get`, with
       only your change applied
     * `resources_scale` to change the replica count
     * `pods_delete` to restart one pod
  3. Find the cluster's app:

     ```
     tsh request search --kind=app --search=sre-mcp-<cluster>
     ```

     It prints the resource ID, `/<teleport cluster>/app/sre-mcp-<cluster>`.
  4. File the request with that resource ID:

     ```
     tsh request create --nowait --max-duration 30m --roles sre-agent-write \
       --resource <resource ID> \
       --reason "<root cause>. Will call: <tool> <kind> <namespace>/<name>: set <field> from <old> to <new>"
     ```

     Put every call the fix needs in the reason, one after another. The
     reviewer approves the reason, so name the field, the old value and the
     new value.

### 4. Apply approved requests

Take the approved requests (state 2) from step 2. For each one, read the
workload it names. If every change in its reason is already in place, it is
done: skip it.

If one or more are left, choose one cluster. Approved requests for the same
cluster share one switch: switching to any one of them allows the changes in
all of them. Handle other clusters in later runs.

* **If you have the tool `resources_create_or_update`:**
  1. Switch to the request: `tsh login --request-id=<request ID>`. Every
     run starts read-only, so you must switch again in this run.
  2. Make exactly the calls listed in the approved reasons, in order. If one
     fails, stop and report the error; do not try a different change.
  3. Read the workload again until it is healthy, or report that it is not.
     To wait, just read again; the shell cannot run `sleep`.
  4. Return to read-only: `tsh logout; tsh login`.
* **If you do not have that tool:** the write tools appear only in the run
  after a switch. Run `tsh login --request-id=<request ID>` and end the run.
  Report that the change will be applied in the next run.

### 5. Report

End the run by calling the tool `json_tool_call` with the check result. Do
not end with a text answer: only that tool call is recorded. Its two fields:

* `rationale`: one short line per unhealthy workload: the namespace and
  name, the root cause, and what happens next (the request ID and that it is
  waiting for approval, that it was denied, or the change you applied). If
  everything is healthy, say so in one line.
* `passed`: true only if every workload you checked is healthy now.

## Rules

* Never call a write tool except to make a change listed in an approved
  request.
* File at most one request per workload, and only for the namespaces you
  were given.
* Never run `tsh request drop`. Only the commands above.
