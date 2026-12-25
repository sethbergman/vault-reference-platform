#!/usr/bin/env bash
#
# run-tests.sh — Tests for the Terraform → Ansible handoff
#
# Usage:
#   ./tests/ansible/run-tests.sh
#
# Covers the seam where Terraform's outputs become Vault's configuration:
#
#   1. scripts/terraform-to-ansible.sh maps outputs onto group_vars, and
#      fails loudly rather than emitting nulls when an output is missing.
#   2. The rendered vault.hcl actually clusters — the Raft retry_join
#      stanza is present and correct for each cloud.
#
# Both halves are checked against the *same* fixture, so a rename on one
# side of the handoff fails the test rather than producing a config that
# is syntactically fine and never forms a cluster.
#
# Requirements: bash, jq, python3 with jinja2 and pyyaml, and the
#   ansible package (its inventory plugins, and ansible-playbook)
#   No terraform and no cloud credentials — the fixtures are saved
#   `terraform output -json` payloads.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
FIXTURES="${SCRIPT_DIR}/fixtures"
HANDOFF="${REPO_ROOT}/scripts/terraform-to-ansible.sh"
RENDER="${SCRIPT_DIR}/render-config.py"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

green() { printf '\033[32m%s\033[0m\n' "$*"; }
red()   { printf '\033[31m%s\033[0m\n' "$*"; }

ok()   { PASS=$((PASS + 1)); green "  PASS  $1"; }
bad()  { FAIL=$((FAIL + 1)); red   "  FAIL  $1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; return 0; }

# assert_contains <label> <haystack> <needle>
assert_contains() {
    if [[ "$2" == *"$3"* ]]; then ok "$1"; else bad "$1" "expected to find: $3"; fi
}

# assert_not_contains <label> <haystack> <needle>
assert_not_contains() {
    if [[ "$2" != *"$3"* ]]; then ok "$1"; else bad "$1" "expected NOT to find: $3"; fi
}

# assert_eq <label> <actual> <expected>
# For values worth pinning whole. An empty actual is the common failure
# here -- an undefined Jinja name composes to nothing -- and it reports as
# a mismatch rather than as a substring that happened not to be there.
assert_eq() {
    if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected '$3', got '${2:-<empty>}'"; fi
}

# generate <label> <cloud> <fixture> <output> [extra args...]
# Runs the handoff script expecting success. Reports a failure rather
# than letting set -e abort the whole suite, so a break here still prints
# which assertion died and why instead of ending the run mid-sentence.
generate() {
    local label="$1" cloud="$2" fixture="$3" out="$4"; shift 4
    local err rc=0
    err="$("$HANDOFF" --cloud "$cloud" --state-json "$fixture" --output "$out" "$@" 2>&1)" || rc=$?
    if [[ $rc -ne 0 ]]; then
        bad "$label" "handoff script exited ${rc}: ${err}"
        return 0
    fi
    if [[ ! -s "$out" ]]; then
        bad "$label" "handoff script succeeded but wrote nothing to ${out}"
        return 0
    fi
    ok "$label"
}

# assert_fails <label> <expected message fragment> <command...>
# Asserts the command exits non-zero *and* says why. A script that fails
# with the wrong error is still a script that fails for the wrong reason.
assert_fails() {
    local label="$1" want="$2"; shift 2
    local out rc=0
    out="$("$@" 2>&1)" || rc=$?
    if [[ $rc -eq 0 ]]; then
        bad "$label" "expected a non-zero exit, got success"
    elif [[ "$out" != *"$want"* ]]; then
        bad "$label" "exited $rc but did not mention: ${want}"
    else
        ok "$label"
    fi
}

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
# Without these the assertions below degrade into passing vacuously,
# which is worse than not running them at all.
for dep in jq python3; do
    command -v "$dep" >/dev/null 2>&1 || { red "ERROR: ${dep} not found on PATH"; exit 1; }
done
python3 -c 'import jinja2, yaml' 2>/dev/null \
    || { red "ERROR: python3 needs the jinja2 and pyyaml modules"; exit 1; }
# The community ansible package, not ansible-core alone: the inventory
# checks need the amazon.aws and azure.azcollection plugins to exist.
for dep in ansible-inventory ansible-playbook; do
    command -v "$dep" >/dev/null 2>&1 || { red "ERROR: ${dep} not found (pip install ansible)"; exit 1; }
done
[[ -x "$HANDOFF" ]] || { red "ERROR: ${HANDOFF} is not executable"; exit 1; }

# ---------------------------------------------------------------------------
printf '\n=== Handoff script: argument handling ===\n'
# ---------------------------------------------------------------------------
assert_fails "rejects a missing --cloud" "--cloud is required" \
    "$HANDOFF" --state-json "${FIXTURES}/aws-outputs.json"

assert_fails "rejects an unknown --cloud" "must be aws or azure" \
    "$HANDOFF" --cloud gcp --state-json "${FIXTURES}/aws-outputs.json"

assert_fails "rejects an unknown argument" "Unknown argument" \
    "$HANDOFF" --cloud aws --wat

assert_fails "rejects a missing state file" "No such file" \
    "$HANDOFF" --cloud aws --state-json "${WORK}/nope.json"

echo '{ not json' > "${WORK}/bad.json"
assert_fails "rejects malformed JSON" "not valid JSON" \
    "$HANDOFF" --cloud aws --state-json "${WORK}/bad.json"

# ---------------------------------------------------------------------------
printf '\n=== Handoff script: missing outputs fail loudly ===\n'
# ---------------------------------------------------------------------------
# The failure mode this guards against: an output gets renamed, the
# script writes `vault_awskms_key_id: null`, the playbook succeeds, and
# Vault comes up unable to unseal. The error has to land here.
jq 'del(.vault_autounseal_kms_key_id)' "${FIXTURES}/aws-outputs.json" > "${WORK}/aws-missing.json"
assert_fails "missing AWS output aborts, naming the output" "vault_autounseal_kms_key_id" \
    "$HANDOFF" --cloud aws --state-json "${WORK}/aws-missing.json" --output "${WORK}/missing.yml"

jq 'del(.subscription_id)' "${FIXTURES}/azure-outputs.json" > "${WORK}/azure-missing.json"
assert_fails "missing Azure output aborts, naming the output" "subscription_id" \
    "$HANDOFF" --cloud azure --state-json "${WORK}/azure-missing.json" --output "${WORK}/missing.yml"

# An output present but empty is the same problem wearing a disguise.
jq '.vault_snapshot_bucket.value = ""' "${FIXTURES}/aws-outputs.json" > "${WORK}/aws-empty.json"
assert_fails "empty output aborts too" "vault_snapshot_bucket" \
    "$HANDOFF" --cloud aws --state-json "${WORK}/aws-empty.json" --output "${WORK}/empty.yml"

if [[ -f "${WORK}/missing.yml" || -f "${WORK}/empty.yml" ]]; then
    bad "aborts before writing a partial file" "a group_vars file was left behind"
else
    ok "aborts before writing a partial file"
fi

# ---------------------------------------------------------------------------
printf '\n=== Handoff script: refuses to clobber ===\n'
# ---------------------------------------------------------------------------
AWS_VARS="${WORK}/aws.yml"
generate "writes a group_vars file" aws "${FIXTURES}/aws-outputs.json" "$AWS_VARS"

assert_fails "refuses to overwrite without --force" "already exists" \
    "$HANDOFF" --cloud aws --state-json "${FIXTURES}/aws-outputs.json" --output "$AWS_VARS"

generate "overwrites with --force" aws "${FIXTURES}/aws-outputs.json" "$AWS_VARS" --force

# ---------------------------------------------------------------------------
printf '\n=== Handoff script: generated AWS group_vars ===\n'
# ---------------------------------------------------------------------------
if python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$AWS_VARS"; then
    ok "AWS group_vars is valid YAML"
else
    bad "AWS group_vars is valid YAML"
fi

AWS_OUT="$(cat "$AWS_VARS")"
assert_contains "carries vault_cloud: aws"      "$AWS_OUT" "vault_cloud: aws"
assert_contains "carries the region"            "$AWS_OUT" "vault_aws_region: us-east-1"
assert_contains "carries the seal type"         "$AWS_OUT" "vault_seal_type: awskms"
assert_contains "carries the KMS key id"        "$AWS_OUT" "11111111-2222-3333-4444-555555555555"
assert_contains "carries the cluster tag"       "$AWS_OUT" "vault_cluster_tag: VaultCluster=vault-test"
assert_contains "derives the cluster name"      "$AWS_OUT" "vault_cluster_name: vault-test"
assert_contains "carries the snapshot bucket"   "$AWS_OUT" "vault_snapshot_bucket: vault-test-snapshots-abc123"
assert_not_contains "never emits null"          "$AWS_OUT" "null"

# ---------------------------------------------------------------------------
printf '\n=== Handoff script: generated Azure group_vars ===\n'
# ---------------------------------------------------------------------------
AZURE_VARS="${WORK}/azure.yml"
generate "writes a group_vars file" azure "${FIXTURES}/azure-outputs.json" "$AZURE_VARS"

if python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$AZURE_VARS"; then
    ok "Azure group_vars is valid YAML"
else
    bad "Azure group_vars is valid YAML"
fi

AZURE_OUT="$(cat "$AZURE_VARS")"
assert_contains "carries vault_cloud: azure"    "$AZURE_OUT" "vault_cloud: azure"
assert_contains "carries the subscription id"   "$AZURE_OUT" "vault_azure_subscription_id: 00000000-1111-2222-3333-444444444444"
assert_contains "carries the seal type"         "$AZURE_OUT" "vault_seal_type: azurekeyvault"
assert_contains "carries the key vault name"    "$AZURE_OUT" "vault_azurekeyvault_vault_name: vaulttest-au-a1b2"
assert_contains "carries the scale set name"    "$AZURE_OUT" "vault_scale_set_name: vault-test-vault"
assert_contains "carries the resource group"    "$AZURE_OUT" "vault_resource_group: vault-test-rg"
assert_not_contains "never emits null"          "$AZURE_OUT" "null"

# ---------------------------------------------------------------------------
printf '\n=== Rendered vault.hcl: AWS ===\n'
# ---------------------------------------------------------------------------
# Rendered from the group_vars the script just produced, so a rename on
# either side of the handoff shows up here.
AWS_HCL="$(python3 "$RENDER" "$AWS_VARS" 2>&1 || echo "RENDER FAILED")"

assert_contains "has a retry_join stanza"       "$AWS_HCL" "retry_join {"
assert_contains "uses the aws provider"         "$AWS_HCL" "provider=aws"
assert_contains "filters on the cluster tag"    "$AWS_HCL" "tag_key=VaultCluster tag_value=vault-test"
assert_contains "passes the region"             "$AWS_HCL" "region=us-east-1"
assert_contains "joins over https"              "$AWS_HCL" 'auto_join_scheme      = "https"'
assert_contains "verifies peers against the CA" "$AWS_HCL" 'leader_ca_cert_file   = "/etc/vault.d/tls/ca.crt"'
assert_contains "configures the KMS seal"       "$AWS_HCL" 'seal "awskms"'
assert_contains "requires client certs"         "$AWS_HCL" "tls_client_ca_file"
assert_not_contains "no unrendered Jinja left"  "$AWS_HCL" "{{"
assert_not_contains "no azure config leaked"    "$AWS_HCL" "provider=azure"

# ---------------------------------------------------------------------------
printf '\n=== Rendered vault.hcl: Azure ===\n'
# ---------------------------------------------------------------------------
AZURE_HCL="$(python3 "$RENDER" "$AZURE_VARS" 2>&1 || echo "RENDER FAILED")"

assert_contains "has a retry_join stanza"       "$AZURE_HCL" "retry_join {"
assert_contains "uses the azure provider"       "$AZURE_HCL" "provider=azure"
assert_contains "passes the subscription id"    "$AZURE_HCL" "subscription_id=00000000-1111-2222-3333-444444444444"
assert_contains "passes the resource group"     "$AZURE_HCL" "resource_group=vault-test-rg"
assert_contains "passes the scale set"          "$AZURE_HCL" "vm_scale_set=vault-test-vault"
assert_contains "configures the Key Vault seal" "$AZURE_HCL" 'seal "azurekeyvault"'
assert_not_contains "no unrendered Jinja left"  "$AZURE_HCL" "{{"
assert_not_contains "no aws config leaked"      "$AZURE_HCL" "provider=aws"

# go-discover's azure provider takes (tag_name + tag_value) OR
# (resource_group + vm_scale_set) and rejects any mix of the two with
# "unclear configuration: use (tag name and value) or (resouce_group and
# vm_scale_set)". A config carrying both parses fine, starts fine, and
# never forms a cluster — so this is pinned rather than left to review.
assert_not_contains "no tag_name in azure auto_join"  "$AZURE_HCL" "tag_name="
assert_not_contains "no tag_value in azure auto_join" "$AZURE_HCL" "tag_value="

# ---------------------------------------------------------------------------
printf '\n=== The renewal timer keeps the load balancer in the certificate ===\n'
# ---------------------------------------------------------------------------
# Azure's load balancer is reached by address -- the fixture's vault_addr
# is https://10.20.0.100:8200 -- so a client through it verifies an IP SAN.
# The leaf a node signs at boot carries it, and migrate-to-vault-pki.sh
# carries whatever is served when it swaps; the renewal timer used to
# issue "<node ip>,127.0.0.1" and nothing else, so the first renewal after
# a migration dropped the address. No error anywhere: every node healthy,
# only clients arriving through the load balancer refused.
#
# Pinned whole, from the unit rendered with the vars the handoff just
# wrote, so a rename on either side of the seam fails here.
AZ_LB_SANS="$(python3 -c 'import sys, yaml; print(",".join(yaml.safe_load(open(sys.argv[1])).get("vault_pki_extra_ip_sans") or []))' "$AZURE_VARS" 2>&1)"
assert_eq "azure: the handoff hands the load balancer's address to vault_pki" \
    "$AZ_LB_SANS" "10.20.0.100"

renew_ip_sans() {
    python3 "$RENDER" --template vault_pki/vault-cert-renew.service.j2 "$1" 2>&1 \
        | sed -n 's/^ *--ip-sans \([^ ]*\) .*$/\1/p'
}
assert_eq "azure: the renewal unit's IP SANs are node, loopback and load balancer" \
    "$(renew_ip_sans "$AZURE_VARS")" "10.0.1.10,127.0.0.1,10.20.0.100"
# AWS's load balancer is a name AWS generates, not an address, so nothing
# is added -- and the empty default must not leave a trailing comma, which
# issue-node-cert.sh would pass to Vault as an empty IP SAN.
assert_eq "aws: the renewal unit's IP SANs are node and loopback" \
    "$(renew_ip_sans "$AWS_VARS")" "10.0.1.10,127.0.0.1"

# A vault_addr naming a host rather than an address would be issued as an
# IP SAN and refused by Vault at renewal time, nightly. Refused here.
jq '.vault_addr.value = "https://vault.example.com:8200"' \
    "${FIXTURES}/azure-outputs.json" > "${WORK}/azure-named-lb.json"
assert_fails "azure: a load balancer named rather than addressed is refused" \
    "does not name the load balancer by IPv4 address" \
    "$HANDOFF" --cloud azure --state-json "${WORK}/azure-named-lb.json" \
    --output "${WORK}/azure-named-lb.yml"
if [[ ! -e "${WORK}/azure-named-lb.yml" ]]; then
    ok "azure: and nothing is written"
else
    bad "azure: and nothing is written" "a refused run left ${WORK}/azure-named-lb.yml behind"
fi

# ---------------------------------------------------------------------------
printf '\n=== The same guard, on what cloud-init writes ===\n'
# ---------------------------------------------------------------------------
# The Ansible path and the cloud-init path configure the same thing two
# ways, so the constraint has to hold in both. It did not: the Azure
# cloud-init template shipped tag_name and resource_group together.
AZURE_INIT="${REPO_ROOT}/terraform/azure/templates/cloud-init.sh.tftpl"
AZURE_JOIN="$(grep -o 'auto_join *= *"provider=azure[^"]*"' "$AZURE_INIT" || true)"
if [[ -z "$AZURE_JOIN" ]]; then
    bad "azure cloud-init has an azure auto_join" "no auto_join line found in ${AZURE_INIT}"
else
    ok "azure cloud-init has an azure auto_join"
    assert_contains     "cloud-init passes vm_scale_set"  "$AZURE_JOIN" "vm_scale_set="
    assert_not_contains "cloud-init mixes in no tag_name" "$AZURE_JOIN" "tag_name="
fi

AWS_INIT="${REPO_ROOT}/terraform/aws/templates/user-data.sh.tftpl"
AWS_JOIN="$(grep -o 'auto_join *= *"provider=aws[^"]*"' "$AWS_INIT" || true)"
if [[ -z "$AWS_JOIN" ]]; then
    bad "aws cloud-init has an aws auto_join" "no auto_join line found in ${AWS_INIT}"
else
    ok "aws cloud-init has an aws auto_join"
    assert_contains "cloud-init filters on the cluster tag" "$AWS_JOIN" "tag_key=VaultCluster"
fi

# ---------------------------------------------------------------------------
printf '\n=== Rendered vault.hcl: no cloud configured ===\n'
# ---------------------------------------------------------------------------
# The local and single-node profiles have no cloud API to discover peers
# through, so retry_join must be omitted rather than rendered empty. An
# empty auto_join is not inert — Vault fails to start on it.
cat > "${WORK}/local.yml" <<'YAML'
---
vault_cluster_name: vault-local
YAML
LOCAL_HCL="$(python3 "$RENDER" "${WORK}/local.yml" 2>&1 || echo "RENDER FAILED")"

assert_not_contains "omits retry_join entirely"  "$LOCAL_HCL" "retry_join"
assert_not_contains "omits the auto_join line"   "$LOCAL_HCL" "auto_join"
assert_not_contains "omits any seal stanza"      "$LOCAL_HCL" "seal \""
assert_contains     "still configures storage"   "$LOCAL_HCL" 'storage "raft"'
assert_contains     "still configures a listener" "$LOCAL_HCL" 'listener "tcp"'

# ---------------------------------------------------------------------------
printf '\n=== Rendered vault.hcl: the web UI ===\n'
# ---------------------------------------------------------------------------
# The UI is served by the API listener, so enabling it widens what is
# reachable on a port that is already open. It was previously absent from
# the template altogether, which left it off by omission rather than by
# decision -- indistinguishable in behaviour, and invisible to anyone
# reading the config to find out.
assert_contains "defaults to off"        "$AWS_HCL"   "ui = false"
assert_contains "off on azure too"       "$AZURE_HCL" "ui = false"
assert_contains "off with no cloud"      "$LOCAL_HCL" "ui = false"

UI_ON="$(python3 "$RENDER" "${WORK}/local.yml" vault_ui_enabled=true 2>&1 || echo "RENDER FAILED")"
assert_contains "turns on when asked"    "$UI_ON" "ui = true"

# The value is rendered, not branched on. A conditional would read the
# string "false" as truthy and turn an explicit opt-out into ui = true --
# the quiet direction to fail in, since the config would then say the
# opposite of what was asked for.
UI_OFF="$(python3 "$RENDER" "${WORK}/local.yml" vault_ui_enabled=false 2>&1 || echo "RENDER FAILED")"
assert_contains "a string false is still off" "$UI_OFF" "ui = false"
assert_not_contains "and not on"              "$UI_OFF" "ui = true"

# ---------------------------------------------------------------------------
printf '\n=== Template fails closed on a missing variable ===\n'
# ---------------------------------------------------------------------------
# Jinja2's default is to render an undefined variable as the empty
# string. Under that default a dropped kms_key_id yields `kms_key_id =
# ""` — a config that parses and cannot unseal. render-config.py uses
# StrictUndefined; this proves it, so the tests above are load-bearing.
cat > "${WORK}/incomplete.yml" <<'YAML'
---
vault_cluster_name: vault-broken
vault_seal_type: awskms
YAML
assert_fails "undefined variable raises rather than rendering empty" "vault_awskms_region" \
    python3 "$RENDER" "${WORK}/incomplete.yml"

# ---------------------------------------------------------------------------
printf '\n=== Dynamic inventories ===\n'
# ---------------------------------------------------------------------------
# Not a substitute for running them against a live API, which needs
# credentials. This checks the part that can be checked offline: they
# parse, and they filter on the same tag Terraform sets.
for pair in "aws aws_ec2" "azure azure_rm"; do
    cloud="${pair% *}"
    inv="${REPO_ROOT}/ansible/inventory/${pair#* }.yml"
    if python3 -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$inv"; then
        ok "${cloud} inventory is valid YAML"
    else
        bad "${cloud} inventory is valid YAML"
    fi
    assert_contains "${cloud} inventory filters on VaultCluster" "$(cat "$inv")" "VaultCluster"
done

# The AWS inventory's compose block is what makes a node reachable, and
# every value in it is a Jinja expression rather than a string. A literal
# written bare -- ansible_user: ec2-user -- is an undefined variable,
# which composes to nothing instead of erroring: the setting silently
# does not exist and Ansible connects as the local user. Valid YAML
# either way, so the check above cannot see it.
#
# Render them the way aws_ec2 would and assert the values.
COMPOSE="$(python3 "${SCRIPT_DIR}/eval-compose.py" \
    "${REPO_ROOT}/ansible/inventory/aws_ec2.yml" 2>&1)" || COMPOSE="EVAL FAILED: ${COMPOSE}"

compose_value() { awk -F'\t' -v k="$1" '$1 == k { print $2 }' <<< "$COMPOSE"; }

if [[ "$COMPOSE" != EVAL* ]]; then
    ok "aws inventory: every compose expression evaluates"
else
    bad "aws inventory: every compose expression evaluates" "$COMPOSE"
fi

# SSM names an instance, and ProxyCommand's %h is whatever ansible_host
# holds. The private IP is not routable from where the playbook runs, so
# using it here would look correct and connect to nothing.
assert_eq "aws inventory: ansible_host is the SSM target, not the private IP" \
    "$(compose_value ansible_host)" "i-0123456789abcdef0"

# AL2023's default user. Empty here is the undefined-variable failure.
assert_eq "aws inventory: ansible_user is AL2023's default user" \
    "$(compose_value ansible_user)" "ec2-user"

SSH_ARGS="$(compose_value ansible_ssh_common_args)"

assert_contains "aws inventory: SSH is tunnelled through Session Manager" \
    "$SSH_ARGS" 'ProxyCommand="aws ssm start-session'

assert_contains "aws inventory: the tunnel targets the host Ansible connects to" \
    "$SSH_ARGS" '--target %h'

# AWS-StartSSHSession is the document that carries SSH. Plain
# start-session opens an interactive shell instead, which ProxyCommand
# cannot speak to and which fails as a hang rather than an error.
assert_contains "aws inventory: it asks for the SSH document, not a shell" \
    "$SSH_ARGS" '--document-name AWS-StartSSHSession'

# accept-new refuses a changed key for a host already known; `no` accepts
# it, and UserKnownHostsFile=/dev/null makes either meaningless. The
# positive assertion is paired so a reworded value cannot pass both.
assert_contains "aws inventory: host keys are checked on first use" \
    "$SSH_ARGS" "StrictHostKeyChecking=accept-new"

if [[ "$SSH_ARGS" != *"StrictHostKeyChecking=no"* \
   && "$SSH_ARGS" != *"UserKnownHostsFile"* ]]; then
    ok "aws inventory: and nothing throws that check away again"
else
    bad "aws inventory: and nothing throws that check away again" \
        "a changed host key would be accepted: ${SSH_ARGS}"
fi

# Azure's nodes are equally private, but its inventory has no compose
# connection settings -- so if one profile grows a tunnel the other must
# say why it has not. This assertion is here to be noticed.
if grep -q "ProxyCommand" "${REPO_ROOT}/ansible/inventory/azure_rm.yml"; then
    ok "azure inventory: also tunnels (update this assertion)"
else
    ok "azure inventory: does not tunnel, and its apply is still unproven"
fi

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
printf '\n=== ansible-playbook reads what the handoff writes ===\n'
# ---------------------------------------------------------------------------
# Ansible loads group_vars from beside the inventory or beside the
# playbook, and nowhere else. The handoff wrote to ansible/group_vars/,
# beside neither. Ad-hoc `ansible` and `ansible-inventory` run from
# ansible/ happened to read it; ansible-playbook did not. On the first real
# apply every node's vault_seal_type was undefined to site.yml, and the
# role default is shamir -- a config that cannot auto-unseal, written by a
# run that would have reported success.
#
# Every assertion above reads the generated file directly, so none of them
# could see it. This runs the script with its own default output in a copy
# of the tree, and asks ansible-playbook what a host receives.
TREE="${WORK}/tree"
mkdir -p "${TREE}/scripts" "${TREE}/ansible/playbooks"
cp "$HANDOFF" "${TREE}/scripts/"
cp -r "${REPO_ROOT}/ansible/inventory" "${TREE}/ansible/"
# A developer's own generated file must not answer for the script's.
find "${TREE}/ansible" -name vault_nodes.yml -delete

if "${TREE}/scripts/terraform-to-ansible.sh" --cloud aws \
       --state-json "${FIXTURES}/aws-outputs.json" >/dev/null 2>&1; then
    ok "the handoff writes to its default location"
else
    bad "the handoff writes to its default location"
fi

cat > "${TREE}/ansible/playbooks/probe.yml" <<'YML'
- name: Probe
  hosts: vault_nodes
  gather_facts: false
  tasks:
    - name: Report a generated variable without connecting
      ansible.builtin.debug:
        msg: "seal={{ vault_seal_type | default('UNDEFINED') }}"
YML

PROBE="$( (cd "${TREE}/ansible" && ansible-playbook -i inventory/local playbooks/probe.yml) 2>&1 )" || true
assert_contains "ansible-playbook sees the generated vault_seal_type" "$PROBE" "seal=awskms"

# ---------------------------------------------------------------------------
printf '\n=== The package the role asks for is the one cloud-init installed ===\n'
# ---------------------------------------------------------------------------
# The role asked for "vault={{ vault_version }}" everywhere. That is apt's
# syntax, and not a complete apt version either -- HashiCorp publishes
# 1.17.2-1 -- so dnf on a real AL2023 node answered "No package
# vault=1.17.2 available" with vault-1.17.2-1 already installed, and
# site.yml stopped at that task on every node. The role had never run on a
# VM: the local profile is containers.
#
# cloud-init installs the same version the working way on each cloud, so
# the role is rendered for each package manager and held to that spelling.
PKG="$(python3 - "$REPO_ROOT" <<'PY'
import sys, yaml, jinja2
root = sys.argv[1]
tasks = yaml.safe_load(open(f"{root}/ansible/roles/vault/tasks/main.yml"))
task = next(t for t in tasks if t.get("name") == "Install Vault package")
expr = task["ansible.builtin.package"]["name"]
version = yaml.safe_load(open(f"{root}/ansible/roles/vault/defaults/main.yml"))["vault_version"]
env = jinja2.Environment(undefined=jinja2.StrictUndefined)
for mgr in ("dnf", "apt"):
    rendered = env.from_string(expr).render(vault_version=version, ansible_facts={"pkg_mgr": mgr})
    print(mgr, rendered.strip(), version)
PY
)" || PKG="RENDER FAILED"

# The quoted package argument of the install line in each cloud template,
# with the shell's version variable put back to the role's version.
cloud_init_spelling() {
    local tpl="$1" cmd="$2" version="$3"
    grep -oE "${cmd} install -y \"vault[^\"]*\"" "$tpl" | head -1 \
        | sed -E 's/.*"(vault[^"]*)"/\1/; s/[$]+\{VAULT_VERSION\}/'"${version}"'/'
}

PKG_VERSION="$(awk 'NR==1 {print $3}' <<< "$PKG")"
assert_eq "on dnf (AWS) the role asks for what user-data installed" \
    "$(awk '$1 == "dnf" {print $2}' <<< "$PKG")" \
    "$(cloud_init_spelling "$AWS_INIT" dnf "$PKG_VERSION")"
assert_eq "on apt (Azure) the role asks for what cloud-init installed" \
    "$(awk '$1 == "apt" {print $2}' <<< "$PKG")" \
    "$(cloud_init_spelling "$AZURE_INIT" apt-get "$PKG_VERSION")"

# ---------------------------------------------------------------------------
printf '\n=== The role finds the certificates where they are issued ===\n'
# ---------------------------------------------------------------------------
# The role's TLS sources were relative -- "files/tls/ca.crt" -- which
# Ansible looks for in the role's files/ and the playbook's files/.
# generate-cloud-certs.sh writes ansible/files/tls, in neither, and the
# first real apply stopped on every node with "Could not find or access".
#
# In the same copy of the tree: material where the certificate script's
# default puts it, the role's defaults loaded as they are, and a file lookup
# from a playbook. A lookup searches the same places as a copy's src.
CERT_OUT_REL="$(sed -nE 's/^OUT_DIR="[$][{]REPO_ROOT[}]\/(.*)"$/\1/p' "${REPO_ROOT}/scripts/generate-cloud-certs.sh")"
if [[ -n "$CERT_OUT_REL" ]]; then
    ok "the certificate script's default output is ${CERT_OUT_REL}"
else
    bad "the certificate script's default output is readable" "no OUT_DIR default found"
fi
mkdir -p "${TREE}/${CERT_OUT_REL}" "${TREE}/ansible/roles/vault"
cp -r "${REPO_ROOT}/ansible/roles/vault/defaults" "${TREE}/ansible/roles/vault/"
printf 'probe-ca' > "${TREE}/${CERT_OUT_REL}/ca.crt"
printf 'probe-leaf' > "${TREE}/${CERT_OUT_REL}/localhost.crt"
printf 'probe-key' > "${TREE}/${CERT_OUT_REL}/localhost.key"

cat > "${TREE}/ansible/playbooks/tls-probe.yml" <<'YML'
- name: Probe
  hosts: vault_nodes
  gather_facts: false
  vars_files:
    - ../roles/vault/defaults/main.yml
  tasks:
    - name: Read the TLS sources the role would copy
      ansible.builtin.debug:
        msg: >-
          ca={{ lookup('ansible.builtin.file', vault_tls_ca_src) }}
          leaf={{ lookup('ansible.builtin.file', vault_tls_cert_src) }}
          key={{ lookup('ansible.builtin.file', vault_tls_key_src) }}
YML

TLS_PROBE="$( (cd "${TREE}/ansible" && ansible-playbook -i inventory/local playbooks/tls-probe.yml) 2>&1 )" || true
assert_contains "the role's CA, leaf and key sources all resolve" \
    "$TLS_PROBE" "ca=probe-ca leaf=probe-leaf key=probe-key"

# ---------------------------------------------------------------------------
printf '\n=== The playbook writes what cloud-init wrote ===\n'
# ---------------------------------------------------------------------------
# A node's vault.hcl is written twice: by cloud-init at boot, then by this
# role. On the first real apply the playbook's diff removed two things
# cloud-init had set and this template never had -- the leader's TLS
# servername, and telemetry. Neither broke the run. One changes what a join
# verifies once certificates stop carrying IPs; the other empties the
# metrics endpoint monitoring scrapes.
#
# Pinned to the rendered value for each cloud, and to the cloud templates'
# own lines, so the two writers cannot drift apart again.
for pair in "aws AWS_HCL AWS_INIT" "azure AZURE_HCL AZURE_INIT"; do
    read -r cloud hcl_var init_var <<< "$pair"
    hcl="${!hcl_var}"; init="${!init_var}"
    assert_contains "${cloud}: the playbook verifies the leader as <cluster>.vault.internal" \
        "$hcl" 'leader_tls_servername = "vault-test.vault.internal"'
    if grep -qE 'leader_tls_servername += "[$]+\{CLUSTER_NAME\}\.vault\.internal"' "$init"; then
        ok "${cloud}: and cloud-init verifies it by the same name"
    else
        bad "${cloud}: and cloud-init verifies it by the same name" "no such line in ${init}"
    fi
    for line in 'prometheus_retention_time = "24h"' 'disable_hostname          = true' \
                'unauthenticated_metrics_access = false'; do
        if [[ "$hcl" == *"$line"* ]] && grep -qF "$line" "$init"; then
            ok "${cloud}: both writers set ${line%% *}"
        else
            bad "${cloud}: both writers set ${line%% *}" "missing from the rendered template or from ${init}"
        fi
    done
done

# ---------------------------------------------------------------------------
printf '\n=== The inventory plugins accept these files ===\n'
# ---------------------------------------------------------------------------
# Each dynamic inventory is read by a plugin that rejects, unread, any
# file not named for it. The two were aws.yml and azure.yml: Ansible
# warned the source "could not be verified", parsed nothing, and the
# documented playbook command configured no hosts. Everything above this
# section passed throughout -- valid YAML, the right tag, compose values
# that render -- in a file no plugin would open.
#
# Asked of ansible-inventory, not of a suffix list kept here. Offline, an
# accepted file goes on to the plugin, which then fails for want of an SDK
# or credentials; a rejected one says "could not be verified". The same
# content under the old name is the control: it must be rejected, or the
# check has stopped being able to tell the difference -- a missing
# collection, say, fails both files the same way.
#
# Compared with all whitespace removed. Ansible wraps warnings at 80
# columns whatever COLUMNS says when stdout is not a terminal, and breaks
# inside a path at a hyphen, so no pattern survives the output as printed.
offline_inventory() {
    ( cd "$WORK" && env -u AWS_PROFILE -u AWS_REGION -u AWS_ACCESS_KEY_ID \
        -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
        AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null \
        AWS_EC2_METADATA_DISABLED=true AZURE_CONFIG_DIR="${WORK}/no-az" \
        ansible-inventory -i "$1" --list 2>&1 ) | tr -d ' \t\n'
}

for pair in "aws_ec2 amazon.aws.aws_ec2 aws" "azure_rm azure.azcollection.azure_rm azure"; do
    read -r name plugin old <<< "$pair"
    inv="${REPO_ROOT}/ansible/inventory/${name}.yml"
    rejected="couldnotbeverifiedbyinventoryplugin'${plugin}'"

    control="${WORK}/renamed/${old}.yml"
    mkdir -p "${WORK}/renamed"
    cp "$inv" "$control"
    if [[ "$(offline_inventory "$control")" == *"$rejected"* ]]; then
        ok "${plugin}: the control, ${old}.yml, is rejected"
    else
        bad "${plugin}: the control, ${old}.yml, is rejected" \
            "ansible-inventory never said it could not verify ${old}.yml -- is the collection installed? The check below means nothing without it"
    fi

    # The plugin line is pinned too: a file naming a plugin that does not
    # exist is never "not verified" either -- it is never tried at all.
    OUT_INV="$(offline_inventory "$inv")"
    if [[ "$(sed -n 's/^plugin: *//p' "$inv")" == "$plugin" \
       && "$OUT_INV" != *"couldnotbeverified"* && "$OUT_INV" == *"$inv"* ]]; then
        ok "${plugin}: accepts inventory/${name}.yml"
    else
        bad "${plugin}: accepts inventory/${name}.yml" \
            "ansible-inventory could not verify it, or never read it: ${OUT_INV:0:300}"
    fi
done

# ---------------------------------------------------------------------------
printf '\n=== Results ===\n'
# ---------------------------------------------------------------------------
printf 'passed: %d\nfailed: %d\n' "$PASS" "$FAIL"
if [[ $FAIL -gt 0 ]]; then
    red "FAILED"
    exit 1
fi
green "All ${PASS} assertions passed."
