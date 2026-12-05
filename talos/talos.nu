# Talos node management.
#
# Machine configs layer in order: cluster.yaml (every node) -> <machine type>.yaml (controlplane or
# worker) -> nodes/<node>.yaml. `talosctl machineconfig patch` does the merging; nothing here
# serializes a machine config, because `to yaml` cannot emit multi-document YAML.
#
# The shared layers resolve once per command and are passed down to each `render`, so a run over
# every node costs one factory POST and one 1Password fetch, not one per node.

const HERE = path self .

# Parse YAML into a list of documents. `from yaml` yields a record for single-document input and a
# list for multi-document input, so the shape has to be normalized before indexing.
def yaml-docs []: string -> list<any> {
  let parsed = ($in | from yaml)
  if (($parsed | describe --detailed).type == "record") { [$parsed] } else { $parsed }
}

# The v1alpha1 document, the one carrying the `machine` key.
def machine-doc []: string -> any {
  yaml-docs | where {|doc| ($doc | get --optional machine) != null } | get --optional 0
}

# The first document of a given kind, for the typed config documents.
def doc-by-kind [kind: string]: string -> any {
  yaml-docs | where {|doc| ($doc | get --optional kind) == $kind } | get --optional 0
}

# Prompt before a destructive action. `complete` would capture gum's TUI off stderr and leave the
# prompt invisible, so the exit code comes from `try`/`catch` instead.
def confirm [message: string]: nothing -> bool {
  try { ^gum confirm $message --default=No; true } catch { false }
}

# Path to a node's config patch.
def node-patch [node: string]: nothing -> path {
  let file = $"($HERE)/nodes/($node).yaml"
  if not ($file | path exists) {
    error make {
      msg: "no such node"
      label: { text: $"no config patch at ($file)", span: (metadata $node).span }
    }
  }
  $file
}

# The machine type a node's patch declares, which is also the name of its overlay file.
export def machine-type [node: string]: nothing -> string {
  open --raw (node-patch $node) | machine-doc | get --optional machine.type | default "worker"
}

# Schematic ID from the Talos image factory. `http post` parses the JSON response by content type.
export def schematic-id []: nothing -> string {
  http post --content-type application/yaml https://factory.talos.dev/schematics (open --raw $"($HERE)/schematic.yaml")
  | get id
}

# Fail with an external's own first line of stderr rather than nu's generic non-zero-exit error.
# Exactly one trailing newline is stripped, because nu re-appends one when the string is printed
# or piped — stripping all of them would not round-trip talosctl's own `\n\n` terminator.
def check [stage: string]: record -> string {
  let r = $in
  if $r.exit_code != 0 {
    error make { msg: $"($stage) failed: ($r.stderr | first-line)" }
  }
  $r.stdout | str replace --regex "\n$" ""
}

# First non-blank line of an external's output, for one-line error and table cells.
def first-line []: string -> string {
  $in | lines | where {|l| ($l | str trim) != "" } | get --optional 0 | default "no output"
}

# The `talosctl gen secrets` bundle, kept as one 1Password document. op's stderr stays attached so
# an auth prompt remains visible.
def secrets []: nothing -> string {
  ^op document get $"($env.TALOS_CLUSTER)-secrets" --vault $env.TALOS_VAULT
}

# Resolve a layer's secret references:
#
#   secret://certs/os/crt   the bundle value verbatim — base64, which v1alpha1 expects
#   pem://certs/k8s/crt     decoded to PEM, newlines escaped, for the typed documents
#
# Escaped PEM rather than `!!binary`, because `doc-by-kind` parses rendered output with `from yaml`.
# A missing reference fails the render rather than resolving to an empty string.
def resolve-secrets [bundle: record]: string -> string {
  let layer = $in
  $layer
  | parse --regex '(?<scheme>secret|pem)://(?<path>[\w/]+)'
  | uniq
  | reduce --fold $layer {|ref, acc|
    let raw = (
      $ref.path
      | split row "/"
      | reduce --fold $bundle {|key, node| if $node == null { null } else { $node | get --optional $key } }
    )
    if ($raw | describe) != "string" {
      error make { msg: $"secrets bundle has no value at ($ref.path)" }
    }
    let value = (if $ref.scheme == "pem" { $raw | decode base64 | decode | str replace --all "\n" '\n' } else { $raw })
    $acc | str replace --all $"($ref.scheme)://($ref.path)" $value
  }
}

# Layers shared by every node, resolved once. `schematic_id` is substituted first so a stray `{{ }}`
# cannot reach a resolved value. An overlay resolves only for machine types the run contains.
def resolved-layers [types: list<string>]: nothing -> record<base: string, controlplane: string, worker: string> {
  let bundle = (secrets | from yaml)
  {
    base: (
      open --raw $"($HERE)/cluster.yaml"
      | str replace --all "{{ schematic_id }}" (schematic-id)
      | resolve-secrets $bundle
    )
    controlplane: (if "controlplane" in $types { open --raw $"($HERE)/controlplane.yaml" | resolve-secrets $bundle } else { "" })
    worker: (if "worker" in $types { open --raw $"($HERE)/worker.yaml" | resolve-secrets $bundle } else { "" })
  }
}

# Render a node's full machine config, reusing pre-resolved shared layers when given. The base
# config carries secrets and goes over stdin; the resolved machine-type overlay is passed as an
# argument, so it is visible in this machine's process table while talosctl runs.
export def render [node: string, layers?: record]: nothing -> string {
  let type = (machine-type $node)
  let shared = (if $layers == null { resolved-layers [$type] } else { $layers })
  $shared.base
  | ^talosctl machineconfig patch /dev/stdin --patch ($shared | get $type) --patch $"@(node-patch $node)"
  | complete
  | check "talosctl machineconfig patch"
}

# The installer image a node's rendered config pins.
export def machine-image [node: string]: nothing -> string {
  render $node | doc-by-kind "UnattendedInstallConfig" | get installer.image
}

# Names of every node declared in the repo.
export def node-names []: nothing -> list<string> {
  ls $"($HERE)/nodes/*.yaml" | get name | path parse | get stem | sort
}

# Talos version pinned by the base config's installer image.
export def config-version []: nothing -> string {
  open --raw $"($HERE)/cluster.yaml"
  | parse --regex 'factory\.talos\.dev/[^:]+:(?<version>v\S+)'
  | get version.0
}

# Live cluster membership, or an empty list when the cluster is unreachable. Only the call is
# guarded, so a change in talosctl's output shape surfaces instead of reading as "offline".
def members []: nothing -> list<any> {
  let out = (try { ^talosctl get members --output yaml } catch { null })
  if $out == null { return [] }
  $out
  | yaml-docs
  | each {|m| {
    node: $m.metadata.id
    type: $m.spec.machineType
    running: ($m.spec.operatingSystem | parse --regex '\((?<v>v[^)]+)\)' | get --optional v.0 | default "?")
  } }
}

# Live machine stage and readiness, or an empty list when the cluster is unreachable.
def machine-status [names: list<string>]: nothing -> list<any> {
  let out = (try { ^talosctl get machinestatus --nodes ($names | str join ",") --output yaml } catch { null })
  if $out == null { return [] }
  $out | yaml-docs | each {|s| { node: $s.node, stage: $s.spec.stage, ready: $s.spec.status.ready } }
}

# Inventory of declared nodes joined with live cluster state. Degrades to the repo's view alone
# when the cluster is unreachable, which is the state you are in during a recovery.
export def nodes []: nothing -> table<node: string, type: string, pinned: string, running: string, stage: string, state: string> {
  let pinned = (config-version)
  let names = (node-names)
  let live = (members)
  let status = (machine-status $names)
  $names | each {|n|
    let declared = (machine-type $n)
    let m = ($live | where node == $n | get --optional 0)
    let s = ($status | where node == $n | get --optional 0)
    let running = (if $m == null { null } else { $m.running })
    {
      node: $n
      type: (if $declared == "controlplane" { $"(ansi cyan)($declared)(ansi reset)" } else { $"(ansi default_dimmed)($declared)(ansi reset)" })
      pinned: $pinned
      running: (if $running == null { $"(ansi default_dimmed)—(ansi reset)" } else if $running == $pinned { $running } else { $"(ansi red)($running)(ansi reset)" })
      stage: (if $s == null { $"(ansi default_dimmed)—(ansi reset)" } else if $s.ready { $"(ansi green)($s.stage)(ansi reset)" } else { $"(ansi yellow)($s.stage) not ready(ansi reset)" })
      state: (
        if $running == null { $"(ansi default_dimmed)offline(ansi reset)" }
        else if $running == $pinned { $"(ansi green)✓ current(ansi reset)" }
        else { $"(ansi yellow)⚠ drift(ansi reset)" }
      )
    }
  }
}

# Validate every node's rendered config offline. `--config /dev/stdin` keeps resolved secrets out
# of any file on disk. A node that fails to render is reported, not fatal.
export def validate []: nothing -> table<node: string, result: string, detail: string> {
  let names = (node-names)
  let shared = (resolved-layers ($names | each {|n| machine-type $n } | uniq))
  $names | each {|n|
    let rendered = (try { { ok: true, config: (render $n $shared) } } catch {|e| { ok: false, config: $e.msg } })
    if not $rendered.ok {
      { node: $n, result: $"(ansi red)✗ render(ansi reset)", detail: ($rendered.config | first-line) }
    } else {
      let r = ($rendered.config | ^talosctl validate --config /dev/stdin --mode metal --strict | complete)
      {
        node: $n
        result: (if $r.exit_code == 0 { $"(ansi green)✓ valid(ansi reset)" } else { $"(ansi red)✗ invalid(ansi reset)" })
        detail: (if $r.exit_code == 0 { "" } else { [$r.stderr $r.stdout] | str join "\n" | first-line })
      }
    }
  } | collect
}

# Pad a pending run of removals/additions to equal length and append it to the paired output.
# Pairing positionally is what makes a pure reordering line up across the two columns.
def flush-run []: record -> record {
  let acc = $in
  let n = ([($acc.dels | length) ($acc.adds | length)] | math max)
  let blank = { n: null, text: "", kind: null }
  {
    minus: ($acc.minus | append (0..<$n | each {|i| $acc.dels | get --optional $i | default $blank }))
    plus: ($acc.plus | append (0..<$n | each {|i| $acc.adds | get --optional $i | default $blank }))
    dels: []
    adds: []
    old: $acc.old
    new: $acc.new
  }
}

# Split a unified diff into aligned minus/plus columns. Context appears on both sides; a run of
# changes is padded on the shorter side and flushed at the next context line, which keeps runs
# aligned independently. Line numbers seed from the `@@` hunk header and advance per side — a
# removal only moves the old counter, an addition only the new one, context both.
def pair-runs []: string -> record<minus: list<any>, plus: list<any>> {
  $in
  | lines
  | reduce --fold { minus: [], plus: [], dels: [], adds: [], old: 0, new: 0 } {|line, acc|
    if (($line | str starts-with "--- ") or ($line | str starts-with "+++ ")) {
      $acc
    } else if ($line | str starts-with "@@") {
      let hunk = ($line | parse --regex '@@ -(?<old>\d+)(?:,\d+)? \+(?<new>\d+)' | get --optional 0)
      let flushed = ($acc | flush-run)
      if $hunk == null {
        $flushed
      } else {
        $flushed | update old ($hunk.old | into int) | update new ($hunk.new | into int)
      }
    } else {
      let text = ($line | str substring 1..)
      match ($line | str substring 0..<1) {
        "-" => { $acc | update dels ($acc.dels | append { n: $acc.old, text: $text, kind: "del" }) | update old ($acc.old + 1) }
        "+" => { $acc | update adds ($acc.adds | append { n: $acc.new, text: $text, kind: "add" }) | update new ($acc.new + 1) }
        _ => {
          let flushed = ($acc | flush-run)
          $flushed
          | update minus ($flushed.minus | append { n: $acc.old, text: $text, kind: "context" })
          | update plus ($flushed.plus | append { n: $acc.new, text: $text, kind: "context" })
          | update old ($acc.old + 1)
          | update new ($acc.new + 1)
        }
      }
    }
  }
  | flush-run
  | select minus plus
}

# Render a column as delta's side-by-side gutter: right-aligned line number, `│`, then the line,
# truncated to `budget`. Truncating rather than letting nu wrap the cell is what keeps one diff
# line on one visual line, and so keeps the two sides aligned. Padding lines show an empty gutter.
# Counting grapheme clusters keeps the cut off the middle of a multi-byte character.
def column [budget: int]: list<any> -> string {
  $in
  | each {|e|
    let num = (if $e.n == null { "    " } else { $e.n | into string | fill --alignment right --width 4 })
    let text = (
      if ($e.text | str length --grapheme-clusters) > $budget {
        $"($e.text | str substring --grapheme-clusters 0..<($budget - 1))…"
      } else {
        $e.text
      }
    )
    let colour = (
      match $e.kind {
        "del" => "red"
        "add" => "green"
        _ => "default_dimmed"
      }
    )
    $"(ansi default_dimmed)($num)│(ansi reset)(ansi $colour)($text)(ansi reset)"
  }
  | str join "\n"
}

# A node's dry-run config diff, as the raw unified-diff body. talosctl writes the dry-run summary
# and the diff to stderr, so both streams are captured and searched. The config is passed in rather
# than rendered here, so `apply` can dry-run and apply the same bytes from one render.
def dry-run-body [node: string, config: string, args: list<string>]: nothing -> string {
  let r = ($config | ^talosctl apply-config --nodes $node --file /dev/stdin ...$args --dry-run | complete)
  if $r.exit_code != 0 {
    error make { msg: $"talosctl apply-config failed: ($r.stderr | first-line)" }
  }
  [$r.stdout $r.stderr] | str join "\n" | split row "Config diff:" | get --optional 1 | default "" | str trim
}

# Width available to each diff column. Nu's table borders cost 14 columns across four columns; the
# two diff columns split what is left, minus the 5-column `NNNN│` gutter each one carries. 80 is
# nu's own default when there is no terminal.
def col-budget [targets: list<string>, width?: int]: nothing -> int {
  let total = (
    if $width != null {
      $width
    } else {
      let c = (term size | get columns)
      if $c < 40 { 80 } else { $c }
    }
  )
  let node_w = ([...($targets | each {|n| $n | str length }) 4] | math max)
  [((($total - 14 - $node_w) // 2) - 5) 20] | math max
}

# Count of changed lines in a unified-diff body. `--- a` / `+++ b` are the diff's own headers; a
# removed `---` document separator renders as `----`, which must still count.
def changed-lines []: string -> int {
  $in
  | lines
  | where {|l| ($l | str substring 0..<1) in ["+" "-"] }
  | where {|l| not (($l | str starts-with "--- ") or ($l | str starts-with "+++ ")) }
  | length
}

# One node's diff row, or null when it already matches. Prints the per-node header line either way.
def diff-row [node: string, config: string, args: list<string>, budget: int]: nothing -> any {
  let body = (dry-run-body $node $config $args)
  let changed = ($body | changed-lines)
  if $changed == 0 {
    print $"(ansi green)✓(ansi reset) ($node) matches its rendered config"
    return null
  }
  print $"(ansi yellow)⚠(ansi reset) ($node): ($changed) changed lines"
  let paired = ($body | pair-runs)
  { node: $node, "-": ($paired.minus | column $budget), "+": ($paired.plus | column $budget) }
}

# Diff each node's rendered config against what it is running — `apply` without the apply. With no
# argument every declared node is checked; nodes that already match report and take no table row. A
# node that cannot be reached or rendered takes an error row, so one down node still leaves a diff
# for the rest. `--width` sizes the cells only, so it has to be paired with the renderer to be
# useful: `talos diff --width 200 | table --width 200`.
export def diff [...nodes: string, --width: int]: nothing -> table<node: string, "-": string, "+": string> {
  let targets = (if ($nodes | is-empty) { node-names } else { $nodes })
  let budget = (col-budget $targets $width)
  let shared = (resolved-layers ($targets | each {|n| machine-type $n } | uniq))
  $targets
  | each {|n|
    try {
      diff-row $n (render $n $shared) [] $budget
    } catch {|e|
      print $"(ansi red)✗(ansi reset) ($n): ($e.msg | first-line)"
      { node: $n, "-": $"(ansi red)($e.msg | first-line)(ansi reset)", "+": "" }
    }
  }
  | compact
}

# Render a node's config. Routed through `bat`, which highlights on a terminal and passes bytes
# through unchanged when piped, so redirecting to a file still yields a usable config.
export def show [node: string]: nothing -> any {
  let config = (render $node)
  if (which bat | is-not-empty) {
    $config | ^bat --language yaml --style plain --paging never
  } else {
    $config
  }
}

# Modes `apply` accepts, for shell completion. `auto` reboots the node when the change needs it;
# the others never do — `no-reboot` fails instead, `staged` writes the config for the next boot,
# `try` applies it for `--timeout` and rolls back.
def apply-modes []: nothing -> list<string> {
  ["no-reboot" "staged" "auto" "try"]
}

# Show each node's dry-run diff in the same table `diff` renders, then apply them on one
# confirmation. With no argument every declared node is targeted. Shared layers resolve once and
# each config is rendered once and reused for the dry run and the apply, so a run over the whole
# cluster still costs one `op document get` and one factory POST.
#
# `apply-config` has no `--wait`: it returns as soon as the node accepts the config and any reboot
# happens after. Applying `auto` to several nodes would therefore reboot them together and cost
# etcd its quorum, so the default is `no-reboot` and multi-node `auto` is refused — stage the
# config instead and take the reboots one node at a time through `lifecycle`.
export def apply [...nodes: string, --mode: string@apply-modes = "no-reboot"]: nothing -> nothing {
  if $mode not-in (apply-modes) {
    error make {
      msg: $"unknown mode: ($mode)"
      label: { text: $"one of: (apply-modes | str join ', ')", span: (metadata $mode).span }
    }
  }
  let targets = (if ($nodes | is-empty) { node-names } else { $nodes })
  if $mode == "auto" and ($targets | length) > 1 {
    error make {
      msg: "--mode=auto reboots every target at once"
      help: $"apply --mode=staged to ($targets | length) nodes, then reboot them one at a time"
    }
  }
  let args = ["--mode" $mode]
  let budget = (col-budget $targets)
  let shared = (resolved-layers ($targets | each {|n| machine-type $n } | uniq))

  let pending = (
    $targets
    | each {|n|
      try {
        let config = (render $n $shared)
        let row = (diff-row $n $config $args $budget)
        if $row == null { null } else { { node: $n, config: $config, row: $row } }
      } catch {|e|
        print $"(ansi red)✗(ansi reset) ($n): ($e.msg | first-line)"
        null
      }
    }
    | compact
  )
  if ($pending | is-empty) { return }
  print ($pending | get row)

  let what = $"($pending | length) node\(s) in ($mode) mode"
  if (confirm $"Apply above config to ($what)?") {
    for p in $pending {
      $p.config | ^talosctl apply-config --nodes $p.node --file /dev/stdin ...$args
    }
  }
}

# Actions `lifecycle` accepts, for shell completion.
def lifecycle-actions []: nothing -> list<string> {
  ["upgrade" "reboot" "reset" "shutdown"]
}

# Rolling-reboot order: workers first, then control planes, so the storage and workload nodes are
# already back before the control plane is disturbed at all.
def reboot-order [nodes: list<string>]: nothing -> list<string> {
  let typed = ($nodes | each {|n| { node: $n, type: (machine-type $n) } })
  [
    ...($typed | where type != "controlplane" | get node | sort)
    ...($typed | where type == "controlplane" | get node | sort)
  ]
}

# What the Rook toolbox reports, as a bare status string. A cluster with no toolbox has no Ceph
# gate to apply and answers "absent" rather than blocking the roll; an unreachable API answers
# "unreachable", which the caller retries rather than treating as failure.
def ceph-status []: nothing -> string {
  let probe = (^kubectl --namespace rook-ceph get deploy rook-ceph-tools --ignore-not-found --output name | complete)
  if $probe.exit_code != 0 { return "unreachable" }
  if ($probe.stdout | str trim | is-empty) { return "absent" }
  let r = (^kubectl --namespace rook-ceph exec deploy/rook-ceph-tools -- ceph health --format json | complete)
  if $r.exit_code != 0 { return "unreachable" }
  try { $r.stdout | from json | get --optional status | default "unknown" } catch { "unknown" }
}

# Poll Ceph until it reports HEALTH_OK or the deadline passes. HEALTH_WARN is not accepted: after a
# node comes back its OSDs peer again, and moving to the next node mid-peer is what turns one
# node's reboot into the cluster's outage.
def wait-ceph [timeout: duration]: nothing -> bool {
  let deadline = ((date now) + $timeout)
  mut healthy = false
  loop {
    let status = (ceph-status)
    if $status == "absent" {
      print $"(ansi dark_gray)  no rook toolbox; skipping the ceph gate(ansi reset)"
      $healthy = true
      break
    }
    if $status == "HEALTH_OK" {
      $healthy = true
      break
    }
    if (date now) > $deadline { break }
    print $"(ansi dark_gray)  ceph ($status); waiting(ansi reset)"
    sleep 15sec
  }
  $healthy
}

# A Go duration as nu's duration. `--wait-timeout` is spelled the way talosctl spells it, so "10m"
# has to keep meaning ten minutes — but nu's `into duration` reads "m" as an invalid unit and wants
# "min". Translating here keeps one timeout spelling for the caller instead of two.
def go-duration []: string -> duration {
  let raw = $in
  let parts = ($raw | str lowercase | parse --regex '(?<n>\d+)(?<u>ms|us|ns|s|m|h)')
  if ($parts | is-empty) {
    error make { msg: $"not a duration: ($raw)", help: "use a Go duration such as 10m, 90s or 1h" }
  }
  $parts
  | reduce --fold 0ns {|p, acc|
    let unit = (match $p.u { "s" => "sec", "m" => "min", "h" => "hr", "us" => "µs", _ => $p.u })
    $acc + ($"($p.n)($unit)" | into duration)
  }
}

# Gate between nodes: the cluster's own health check, then Ceph. `talosctl health` covers etcd
# quorum and control-plane readiness but says nothing about storage, so both have to pass.
def wait-healthy [timeout: string]: nothing -> bool {
  let r = (^talosctl health --wait-timeout $timeout | complete)
  if $r.exit_code != 0 {
    print $"(ansi red)  talosctl health failed: ($r.stderr | first-line)(ansi reset)"
    return false
  }
  wait-ceph ($timeout | go-duration)
}

# Reboot nodes one at a time, waiting for each to return and for the cluster to settle before
# touching the next. `talosctl reboot` already drains the Kubernetes node and waits for the boot to
# complete, so the value added here is ordering plus the health and Ceph gates between nodes.
def rolling-reboot [nodes: list<string>, timeout: string]: nothing -> nothing {
  $timeout | go-duration # reject a malformed timeout now, not after the first node is down
  let order = (reboot-order $nodes)
  print $"Rolling reboot in order: ($order | str join ', ')"
  if not (confirm $"Reboot ($order | length) node\(s) one at a time?") { return }

  for node in $order {
    print $"(ansi cyan)→(ansi reset) rebooting ($node)"
    ^talosctl reboot --nodes $node --mode powercycle
    if $node == ($order | last) { break }
    print $"(ansi cyan)→(ansi reset) waiting for the cluster to settle"
    if not (wait-healthy $timeout) {
      if not (confirm $"Cluster did not report healthy within ($timeout). Continue anyway?") {
        error make { msg: $"rolling reboot stopped after ($node)" }
      }
    }
  }
}

# Upgrade, reboot, reset or shut down nodes. `reboot` with no node rolls through every declared
# node; the destructive actions always need a node named explicitly, so there is no way to reset or
# shut down the cluster by forgetting an argument.
export def lifecycle [
  action: string@lifecycle-actions
  ...nodes: string
  --wait-timeout: string = "10m"
]: nothing -> nothing {
  if $action not-in (lifecycle-actions) {
    error make {
      msg: $"unknown action: ($action)"
      label: { text: $"one of: (lifecycle-actions | str join ', ')", span: (metadata $action).span }
    }
  }
  if $action == "reboot" and ($nodes | is-empty) {
    return (rolling-reboot (node-names) $wait_timeout)
  }
  if $action == "reboot" and ($nodes | length) > 1 {
    return (rolling-reboot $nodes $wait_timeout)
  }
  if ($nodes | length) != 1 {
    error make {
      msg: $"($action) needs exactly one node"
      help: "only reboot rolls across nodes; name the node to upgrade, reset or shut down"
    }
  }

  let node = ($nodes | first)
  match $action {
    "upgrade" => {
      let image = (machine-image $node)
      if (confirm $"Upgrade node ($node) with image ($image)?") {
        ^talosctl upgrade --nodes $node --image $image --reboot-mode powercycle --timeout=10m
      }
    }
    "reboot" => {
      if (confirm $"Reboot node ($node)?") { ^talosctl reboot --nodes $node --mode powercycle }
    }
    "reset" => {
      if (confirm $"Reset node ($node)?") { ^talosctl reset --nodes $node --graceful=false }
    }
    "shutdown" => {
      if (confirm $"Shutdown node ($node)?") { ^talosctl shutdown --nodes $node --force }
    }
  }
}

# Download a Talos ISO built from the current schematic. curl rather than `http get` for the retry,
# resume and remove-on-error handling a multi-hundred-megabyte download wants.
export def download-image [version: string]: nothing -> nothing {
  let id = (schematic-id)
  let output = $"($HERE)/talos-($version)-($id | str substring 0..<8)-metal-amd64.iso"
  let url = $"https://factory.talos.dev/image/($id)/($version)/metal-amd64.iso"
  ^gum spin --title $"Downloading Talos ($version) ..." -- curl --silent --fail --location --remove-on-error --retry 5 --retry-delay 5 --retry-all-errors --output $output $url
}

# Upgrade the cluster's Kubernetes components via the first configured endpoint.
export def upgrade-k8s [version: string]: nothing -> nothing {
  let endpoint = (^talosctl config info --output yaml | from yaml | get endpoints.0)
  ^talosctl upgrade-k8s --nodes $endpoint --to $version
}

# Write a talosconfig from the secrets bundle and point it at the declared nodes — API access to a
# cluster whose talosconfig was lost. The context takes TALOS_CLUSTER, not the legacy `clusterName`.
export def gen-talosconfig []: nothing -> nothing {
  let cluster = (open --raw $"($HERE)/cluster.yaml" | doc-by-kind "KubeClusterConfig")
  if not (confirm $"Overwrite ($env.TALOSCONFIG) with a talosconfig generated from the secrets bundle?") {
    return
  }
  secrets
  | ^talosctl gen config $env.TALOS_CLUSTER $cluster.endpoint --with-secrets /dev/stdin --output-types talosconfig --output $env.TALOSCONFIG --force
  let names = (node-names)
  ^talosctl config endpoint ...($names | where {|n| (machine-type $n) == "controlplane" })
  ^talosctl config node ...$names
}
