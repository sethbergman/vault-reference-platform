#!/usr/bin/env bash
#
# run-tests.sh — Tests for the cloud pre-flight and teardown scripts
#
# Usage:
#   ./tests/cloud-preflight/run-tests.sh
#
# Runs in about a second. No cloud, no credentials, no money.
#
# What these can and cannot establish:
#
# They check the decisions the two scripts make — whether a missing key
# pair is a failure or a warning, whether the exit code reflects it,
# whether teardown empties the bucket before calling destroy, whether the
# paging loop terminates, whether a refused listing or delete stops the
# teardown before destroy. Those are properties of the scripts, and shims
# can settle them.
#
# They cannot check that AWS agrees. `terraform plan` succeeding here
# means the shim exited 0. That is the entire reason docs/cloud-apply.md
# exists: the parts a shim cannot reach are listed there as things a
# human has to observe once, against a real account.
#
# Two assertions are worth calling out because they encode bugs that were
# actually written:
#
#   - the Azure cost lines price one NAT gateway. They used to multiply
#     by az_count -- a variable only the AWS profile defines -- so on
#     Azure it resolved to nothing, fell back to a literal 3, and quoted
#     three gateways at $96 while labelling them the largest line. That
#     sent the reader's cost-cutting at the one line they cannot cut.
#   - the pre-flight never invokes `terraform apply`. A pre-flight that
#     spends money is worse than no pre-flight, and it is one typo away.
#
# Requirements: bash

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
PREFLIGHT="${REPO_ROOT}/scripts/preflight-cloud.sh"
TEARDOWN="${REPO_ROOT}/scripts/teardown-cloud.sh"
FAKE_BIN="${SCRIPT_DIR}/fake-bin"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0

green() { printf '\033[32m%s\033[0m\n' "$*"; }
red()   { printf '\033[31m%s\033[0m\n' "$*"; }

ok()  { PASS=$((PASS + 1)); green "  PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); red   "  FAIL  $1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; return 0; }

[[ -x "$PREFLIGHT" ]] || { red "Not executable: ${PREFLIGHT}"; exit 1; }
[[ -x "$TEARDOWN"  ]] || { red "Not executable: ${TEARDOWN}"; exit 1; }

RC=0
OUT=""

reset_scenario() {
    # mktemp, not $RANDOM -- see the note in tests/agent. A shared log
    # between two scenarios lets one satisfy the next's assert_log_has.
    FAKE_LOG="$(mktemp "${WORK}/log.XXXXXXXX")"
    FAKE_STATE_DIR="$(mktemp -d "${WORK}/state.XXXXXXXX")"
    mkdir -p "$FAKE_STATE_DIR"
    : > "$FAKE_LOG"
    export FAKE_LOG FAKE_STATE_DIR

    export FAKE_TF_PROVIDERS_RC=0
    export FAKE_TF_PLAN_RC=0
    export FAKE_TF_DESTROY_RC=0
    export FAKE_TF_STATE_RC=0
    export FAKE_TF_STATE_LIST="aws_vpc.vault"
    export FAKE_TF_OUTPUT="vault-snapshots-abc123"
    export FAKE_TF_OUTPUT_RC=0

    export FAKE_AWS_IDENTITY_RC=0
    export FAKE_AWS_ACCOUNT="123456789012"
    export FAKE_AWS_KEYPAIR_RC=0
    export FAKE_AWS_EIP_RC=0
    export FAKE_AWS_EIP_USED=0
    export FAKE_AWS_LIST_RC=0
    export FAKE_AWS_DELETE_RC=0
    export FAKE_AWS_DELETE_DENIED=0
    export FAKE_AWS_LIST_ERROR=""
    export FAKE_AWS_Versions_PAGES=0
    export FAKE_AWS_DeleteMarkers_PAGES=0

    export FAKE_AZ_ACCOUNT_RC=0
    export FAKE_AZ_BASTION_EXT=installed
    export FAKE_AZ_ROLE_RC=0
    export FAKE_AZ_OID_RC=0
    export TF_VAR_ssh_public_key="ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQExample preflight@example.com"
    export FAKE_AZ_TOKEN_RC=0
    export FAKE_AZ_REST_RC=0
    export FAKE_AZ_ZONES_RC=0
    export FAKE_AZ_OID="52448b5d-fee6-4109-a9d3-816b9a98899a"
    # Owner, not Contributor. The default scenario should be a subscription
    # that can run the profile, so that a case which changes one thing is
    # testing that thing rather than inheriting a second failure.
    export FAKE_AZ_ROLES="Owner"

    # A fresh subscription in westus2 on 2026-09-25, which is where these
    # numbers come from: 4 vCPUs regionally, 4 in the family, 3 Standard
    # public IPs, and the one small size it was offered without a
    # restriction.
    export FAKE_AZ_SKU_FAMILY="StandardFalsv7Family"
    export FAKE_AZ_SKU_RESTRICTIONS=""
    export FAKE_AZ_SKU_ZONES="1 3 2"
    export FAKE_AZ_SKU_VCPUS=1
    export FAKE_AZ_SKU_PREMIUM=True
    export FAKE_AZ_CORES_USED=0
    export FAKE_AZ_CORES_LIMIT=4
    export FAKE_AZ_FAMILY_USED=0
    export FAKE_AZ_FAMILY_LIMIT=4
    export FAKE_AZ_IP_USED=0
    export FAKE_AZ_IP_LIMIT=3
    export FAKE_AZ_VM_USAGE_RC=0
    # Nothing deployed: the pre-flight's first run, before any apply.
    export FAKE_AZ_CLUSTER=vault-reference
    export FAKE_AZ_HELD_SIZE=Standard_B2s
    export FAKE_AZ_HELD_CAPACITY=0
    export FAKE_AZ_HELD_IPS=0
    export FAKE_AZ_VMSS_RC=0
    export FAKE_AZ_PIP_RC=0
    export FAKE_AZ_NET_USAGE_RC=0

    # The pre-flight reads these now, so one leaking out of a case -- or
    # out of the shell of whoever runs the suite, who may well be mid-apply
    # -- would decide cases that never set it.
    unset FAKE_AWS_SIMULATE_DENIED FAKE_AWS_SIMULATE_RC FAKE_AWS_ARN
    unset TF_VAR_ssh_key_name TF_VAR_az_count TF_VAR_node_count \
          TF_VAR_vm_size TF_VAR_os_disk_size_gb TF_VAR_location \
          TF_VAR_internal_lb TF_VAR_availability_zones
}

# run_preflight <args...>
run_preflight() {
    RC=0
    OUT="$(PATH="${FAKE_BIN}:${PATH}" "$PREFLIGHT" "$@" 2>&1)" || RC=$?
}

# run_teardown <stdin> <args...>
run_teardown() {
    local input="$1"; shift
    RC=0
    OUT="$(printf '%s\n' "$input" | PATH="${FAKE_BIN}:${PATH}" "$TEARDOWN" "$@" 2>&1)" || RC=$?
}

logged()     { grep -q -- "$1" "$FAKE_LOG" 2>/dev/null; }
log_line_of() { grep -n -- "$1" "$FAKE_LOG" 2>/dev/null | head -1 | cut -d: -f1; }

# A Terraform directory with variables we control, so the pre-flight's
# input checks can be driven both ways. Pointing --dir at it also
# exercises the option.
mk_tfdir() {
    local dir="$1" key="$2"
    mkdir -p "$dir"
    cat > "${dir}/variables.tf" <<EOF
variable "az_count" {
  type    = number
  default = 3
}

variable "node_count" {
  type    = number
  default = 3
}

variable "ssh_key_name" {
  type    = string
  default = "${key}"
}
EOF
}

# The Azure profile's variables are a different set -- no az_count at all,
# which is the whole point of the cost assertions below.
mk_azure_tfdir() {
    local dir="$1" nodes="$2" size="$3"
    mkdir -p "$dir"
    cat > "${dir}/variables.tf" <<EOF
variable "availability_zones" {
  type    = list(string)
  default = ["1", "2", "3"]
}

variable "node_count" {
  type    = number
  default = ${nodes}
}

variable "vm_size" {
  type    = string
  default = "${size}"
}

variable "os_disk_size_gb" {
  type    = number
  default = 64
}
EOF
}

WITH_KEY="${WORK}/tf-with-key"
mk_tfdir "$WITH_KEY" "my-keypair"

printf '\n=== Pre-flight: it never spends anything ===\n'

reset_scenario
run_preflight --cloud aws
if logged "terraform apply"; then
    bad "the pre-flight never runs terraform apply" "it did — see ${FAKE_LOG}"
else
    ok "the pre-flight never runs terraform apply"
fi

if logged "plan"; then
    ok "it does run terraform plan"
else
    bad "it does run terraform plan" "plan is the only cloud call worth making for free"
fi

reset_scenario
run_preflight --cloud aws
# The repo's own aws profile ships ssh_key_name empty, which is a warning
# rather than a failure — so this must still exit 0.
if [[ "$RC" == "0" ]]; then
    ok "warnings alone exit 0"
else
    bad "warnings alone exit 0" "exit ${RC}; warnings are things to have read, not blockers"
fi

printf '\n=== Pre-flight: the tunnel Ansible needs ===\n'

# The nodes have no public address and no inbound 22, so the playbook
# reaches them by tunnelling SSH through SSM. The AWS CLI does not
# implement that itself -- it execs session-manager-plugin -- and without
# it every connection fails naming the plugin rather than the thing you
# were doing.
#
# Both directions are exercised, and neither depends on what happens to
# be installed on the machine running the tests: the present case puts a
# stub on PATH, and the absent case strips out any real one first.
SM_SHIM="${WORK}/sm-present"
mkdir -p "$SM_SHIM"
printf '#!/usr/bin/env bash\nexit 0\n' > "${SM_SHIM}/session-manager-plugin"
chmod +x "${SM_SHIM}/session-manager-plugin"

# PATH with every directory holding a real session-manager-plugin removed.
PATH_NO_SM="$PATH"
while real_sm="$(PATH="$PATH_NO_SM" command -v session-manager-plugin 2>/dev/null)"; do
    [[ -n "$real_sm" ]] || break
    sm_dir="$(dirname "$real_sm")"
    PATH_NO_SM="$(tr ':' '\n' <<< "$PATH_NO_SM" | grep -vxF "$sm_dir" | paste -sd: -)"
done

reset_scenario
RC=0
OUT="$(PATH="${FAKE_BIN}:${SM_SHIM}:${PATH_NO_SM}" "$PREFLIGHT" --cloud aws 2>&1)" || RC=$?
if grep -qE '  ok +session-manager-plugin' <<< "$OUT"; then
    ok "session-manager-plugin on PATH is reported present"
else
    bad "session-manager-plugin on PATH is reported present" "not found in the tooling section"
fi

reset_scenario
RC=0
OUT="$(PATH="${FAKE_BIN}:${PATH_NO_SM}" "$PREFLIGHT" --cloud aws 2>&1)" || RC=$?
if grep -q "session-manager-plugin is not on PATH" <<< "$OUT"; then
    ok "and its absence is called out"
else
    bad "and its absence is called out" "the apply succeeds and the playbook cannot connect"
fi

if grep -q "cannot reach the nodes" <<< "$OUT"; then
    ok "and it says what stops working"
else
    bad "and it says what stops working" "a warning without a consequence gets skipped"
fi

# A warning, not a failure: running the playbook from inside the VPC is a
# legitimate arrangement that needs no tunnel at all.
if [[ "$RC" == "0" ]]; then
    ok "a missing plugin is a warning, not a failure"
else
    bad "a missing plugin is a warning, not a failure" "exit ${RC}"
fi

# Azure reaches its nodes differently and has no such dependency, so the
# check must not fire there.
reset_scenario
RC=0
OUT="$(PATH="${FAKE_BIN}:${PATH_NO_SM}" "$PREFLIGHT" --cloud azure 2>&1)" || RC=$?
if ! grep -q "session-manager-plugin" <<< "$OUT"; then
    ok "Azure is not asked for an AWS-only plugin"
else
    bad "Azure is not asked for an AWS-only plugin" "the check is not gated on --cloud"
fi

printf '\n=== Pre-flight: the inputs that fail late ===\n'

reset_scenario
run_preflight --cloud aws
if grep -q "ssh_key_name is empty" <<< "$OUT"; then
    ok "an empty ssh_key_name is called out"
else
    bad "an empty ssh_key_name is called out" "the apply succeeds and nobody can log in"
fi

if grep -q "not be able to log in" <<< "$OUT"; then
    ok "and it says why that matters"
else
    bad "and it says why that matters" "a warning without a consequence gets skipped"
fi

reset_scenario
export FAKE_AWS_KEYPAIR_RC=0
run_preflight --cloud aws --dir "$WITH_KEY"
if grep -q "key pair exists" <<< "$OUT" && [[ "$RC" == "0" ]]; then
    ok "a key pair that exists passes"
else
    bad "a key pair that exists passes" "exit ${RC}"
fi

reset_scenario
export FAKE_AWS_KEYPAIR_RC=254
run_preflight --cloud aws --dir "$WITH_KEY"
if grep -q "does not exist in this account" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a key pair that does not exist is a failure, not a warning"
else
    bad "a key pair that does not exist is a failure, not a warning" \
        "exit ${RC} — this one fails after the NAT gateways are billing"
fi

printf '\n=== Pre-flight: the values terraform will see ===\n'

# The profile ships ssh_key_name empty, and the documented apply supplied
# the key on the command line. The pre-flight read only the default, so
# on every correct run it warned about an empty name and never looked the
# key pair up -- the one check it exists to make before NAT gateways bill.
# Found by running it against the first real account. It now reads what
# terraform in the same shell would: TF_VAR_<name>, then the default.
reset_scenario
export TF_VAR_ssh_key_name="env-keypair"
run_preflight --cloud aws
if grep -q "ssh_key_name is set (env-keypair)" <<< "$OUT" \
   && logged "describe-key-pairs --key-names env-keypair" \
   && ! grep -q "ssh_key_name is empty" <<< "$OUT"; then
    ok "a key name in TF_VAR_ssh_key_name is the one checked"
else
    bad "a key name in TF_VAR_ssh_key_name is the one checked" \
        "the profile default is empty; only the environment carries the key"
fi

# Over a non-empty default too, and a missing key still fails under the
# name the apply will use rather than the one in variables.tf.
reset_scenario
export TF_VAR_ssh_key_name="env-missing"
export FAKE_AWS_KEYPAIR_RC=254
run_preflight --cloud aws --dir "$WITH_KEY"
if grep -q "key pair 'env-missing' does not exist" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "the environment overrides the default, and a missing key still fails"
else
    bad "the environment overrides the default, and a missing key still fails" "exit ${RC}"
fi

# Set to empty is not unset: terraform takes TF_VAR_x= as the empty
# string (checked against 1.15.9), so the pre-flight must as well, or a
# cleared variable is reported as the key it no longer is.
reset_scenario
export TF_VAR_ssh_key_name=""
run_preflight --cloud aws --dir "$WITH_KEY"
if grep -q "ssh_key_name is empty" <<< "$OUT" && ! logged "describe-key-pairs"; then
    ok "an empty TF_VAR_ssh_key_name is empty, whatever the default"
else
    bad "an empty TF_VAR_ssh_key_name is empty, whatever the default" \
        "terraform would launch with no key; the pre-flight must not report my-keypair"
fi

reset_scenario
export TF_VAR_az_count=2
run_preflight --cloud aws
if grep -q "2 NAT gateway(s)" <<< "$OUT" && grep -q "this apply needs 2 more" <<< "$OUT"; then
    ok "TF_VAR_az_count prices and quota-checks without --az-count"
else
    bad "TF_VAR_az_count prices and quota-checks without --az-count" \
        "the profile default is 3; the apply will build 2"
fi

# --az-count on its own used to be the documented way to check a two-zone
# apply, while the plan beside it -- and the apply after -- still built
# three. Saying so is the fix; refusing would break asking "what would
# two cost?"
reset_scenario
run_preflight --cloud aws --az-count 2
if grep -q "checks a cluster terraform will not build" <<< "$OUT" \
   && grep -q "export TF_VAR_az_count=2" <<< "$OUT"; then
    ok "--az-count that terraform will not use is called out"
else
    bad "--az-count that terraform will not use is called out" \
        "costs for 2 zones beside a plan for 3"
fi

reset_scenario
export TF_VAR_az_count=2
run_preflight --cloud aws --az-count 2
if grep -q "2 NAT gateway(s)" <<< "$OUT" \
   && ! grep -q "checks a cluster terraform will not build" <<< "$OUT"; then
    ok "and agreeing with it is not"
else
    bad "and agreeing with it is not" "a warning on every correct run is one nobody reads"
fi

reset_scenario
run_preflight --cloud aws
# Anchored to the labelled line, not just the digits: the ARN contains
# the account id too, so a bare search for it passed even with the
# account line removed. The point is a line someone will actually read.
if grep -q "account: 123456789012" <<< "$OUT"; then
    ok "it prints the account you are about to spend in, on its own line"
else
    bad "it prints the account you are about to spend in, on its own line" \
        "the wrong-account apply is the expensive kind of mistake"
fi

printf '\n=== Pre-flight: quota ===\n'

reset_scenario
export FAKE_AWS_EIP_USED=4
run_preflight --cloud aws --az-count 3
if grep -q "exceed the default limit" <<< "$OUT"; then
    ok "4 EIPs in use plus 3 more exceeds the default limit of 5"
else
    bad "4 EIPs in use plus 3 more exceeds the default limit of 5"
fi

# Three in use plus the floor of two is exactly the default limit, so it
# passes. az_count=1 would be a cheaper way to show the check reads the
# variable, but the profile rejects 1 -- and a fixture modelling a
# configuration that cannot exist teaches the reader the wrong floor.
reset_scenario
export FAKE_AWS_EIP_USED=3
run_preflight --cloud aws --az-count 2
if grep -q "headroom looks sufficient" <<< "$OUT"; then
    ok "3 in use plus 2 more does not"
else
    bad "3 in use plus 2 more does not" "the check must use az_count, not a constant"
fi

reset_scenario
export FAKE_AWS_EIP_RC=1
run_preflight --cloud aws
if grep -q "could not read Elastic IP usage" <<< "$OUT" && [[ "$RC" == "0" ]]; then
    ok "an unreadable EIP quota is a warning, not a failure"
else
    bad "an unreadable EIP quota is a warning, not a failure" "exit ${RC}"
fi

printf '\n=== Pre-flight: cost is arithmetic ===\n'

reset_scenario
run_preflight --cloud aws --az-count 2
# 2 NAT gateways at ~33 = 66. If this were concatenation it would read 23.
# shellcheck disable=SC2016  # the dollar is literal — it is the cost line
if grep -qF '$66/month' <<< "$OUT"; then
    ok "AWS NAT cost scales with az_count (2 -> \$66)"
else
    bad "AWS NAT cost scales with az_count (2 -> \$66)" \
        "$(grep -i 'NAT gateway' <<< "$OUT" || true)"
fi

# The Azure profile creates one azurerm_nat_gateway for the whole VNet,
# with no count. This used to multiply a NAT line by az_count -- an AWS
# variable Azure does not define -- so it resolved to nothing, fell back to
# a literal 3, and quoted three gateways at $96. The old wrong value is
# pinned as a negative beside the positive, so a rewording that loses the
# fix fails loudly rather than passing on a phrase nothing prints.
reset_scenario
run_preflight --cloud azure
# Count and price pinned on the same line. Naming only the count let a
# mutation that repriced the gateway walk through -- the label still
# said one, and $96 still did not appear.
# shellcheck disable=SC2016  # literal dollars; $96 is the old bug's output
if grep -qE '1 NAT gateway +~[$]33/month' <<< "$OUT" && ! grep -qF '$96/month' <<< "$OUT"; then
    ok "Azure prices the one NAT gateway the profile actually creates"
else
    bad "Azure prices the one NAT gateway the profile actually creates" \
        "$(grep -i 'NAT gateway' <<< "$OUT" || true)"
fi

# The marker tells the reader where to cut cost. On Azure the NAT is
# regional and fixed, so pointing it there sends them after the one line
# they cannot change. Asserted on the whole line, not on the marker alone.
# Not anchored with ^: info() colours its output, so every line starts
# with an escape sequence rather than whitespace. Matching the VM count
# through to the marker is what makes this about the line rather than
# about the marker existing somewhere.
# This asserted the VMs were the largest line until 2026-09-25, when
# bastion.tf added a Standard Bastion at about $140/month -- more than
# three B2s VMs and four times the NAT gateway. The marker moved because
# the profile changed, not because the assertion was wrong; what it is
# for is unchanged, which is that the reader's eye lands on the line worth
# cutting rather than on the one they cannot cut.
if grep -qE 'Azure Bastion.*largest line' <<< "$OUT"; then
    ok "and marks the Bastion as the largest line, not the NAT or the VMs"
else
    bad "and marks the Bastion as the largest line, not the NAT or the VMs" \
        "$(grep -i 'largest line' <<< "$OUT" || true)"
fi

printf '
=== Pre-flight: the extension the tunnel lives in ===
'
# ansible/inventory/azure_rm.yml reaches every node through
# `az network bastion tunnel`, which lives in the bastion extension rather
# than in core az -- azure-cli 2.90.0 ships with no extensions at all.
# Missing, every connection fails after the apply has built and started
# billing for everything, and az's own answer is to install it mid-command,
# which cannot work inside a ProxyCommand: no tty to confirm on, and
# parallel connections racing to install the same thing.
reset_scenario
export FAKE_AZ_BASTION_EXT=absent
run_preflight --cloud azure
if [[ "$RC" != "0" ]]; then
    ok "a missing bastion extension fails the pre-flight"
else
    bad "a missing bastion extension fails the pre-flight" "exit was 0"
fi
if grep -q 'az extension add --name bastion' <<< "$OUT"; then
    ok "and gives the command that fixes it"
else
    bad "and gives the command that fixes it" "$(grep -i bastion <<< "$OUT" | head -2)"
fi
if grep -q 'azure_rm.yml' <<< "$OUT"; then
    ok "and names what needs it"
else
    bad "and names what needs it" "no mention of the inventory that depends on the tunnel"
fi

reset_scenario
run_preflight --cloud azure
if grep -q 'the az bastion extension is installed' <<< "$OUT"; then
    ok "an installed extension is reported rather than passed over in silence"
else
    bad "an installed extension is reported rather than passed over in silence" \
        "$(grep -i extension <<< "$OUT" | head -2)"
fi

# --az-count drives the AWS EIP check, so the flag stays -- but it must say
# it does nothing here rather than silently pricing something.
reset_scenario
run_preflight --cloud azure --az-count 2
if grep -q 'az-count has no effect' <<< "$OUT" && [[ "$RC" == "0" ]]; then
    ok "--az-count on Azure warns rather than silently mispricing"
else
    bad "--az-count on Azure warns rather than silently mispricing" "exit ${RC}"
fi

# Arithmetic still guarded, on the line where it now matters. Five nodes at
# ~$30 is $150 -- a value no assertion above names, so a compute line that
# stopped scaling with node_count could not pass by coincidence.
reset_scenario
AZ_DIR="${WORK}/tf-azure-5"
mk_azure_tfdir "$AZ_DIR" 5 "Standard_B2s"
run_preflight --cloud azure --dir "$AZ_DIR"
# shellcheck disable=SC2016  # literal dollar in an expected cost line
if grep -qF '$150/month' <<< "$OUT"; then
    ok "the Azure compute line scales with node_count (5 -> \$150)"
else
    bad "the Azure compute line scales with node_count (5 -> \$150)" \
        "$(grep -i 'VM(s)' <<< "$OUT" || true)"
fi

# The per-VM figure is a guess about Standard_B2s. Anything else and the
# estimate is a placeholder, which it should admit rather than assert.
reset_scenario
AZ_BIG="${WORK}/tf-azure-big"
mk_azure_tfdir "$AZ_BIG" 3 "Standard_D8s_v5"
run_preflight --cloud azure --dir "$AZ_BIG"
if grep -q 'assumes the default Standard_B2s' <<< "$OUT"; then
    ok "a non-default vm_size is called a placeholder, not an estimate"
else
    bad "a non-default vm_size is called a placeholder, not an estimate"
fi

# The saving, with the value pinned rather than just the phrase. Three
# zones down to two is one gateway, ~$33 -- naming only "removes" would
# pass on any number, including the wrong one this used to print.
reset_scenario
run_preflight --cloud aws --az-count 3
# shellcheck disable=SC2016  # literal dollar in an expected cost line
if grep -qF 'az-count 2 removes $33/month' <<< "$OUT"; then
    ok "it names the saving from dropping to the floor"
else
    bad "it names the saving from dropping to the floor" \
        "$(grep -i 'az-count' <<< "$OUT" || true)"
fi

# The floor is 2, not 1: terraform/aws/variables.tf validates az_count
# between 2 and 4, so an apply at 1 is rejected before it creates
# anything. This script recommended it for several releases.
if ! grep -q 'az-count 1' <<< "$OUT"; then
    ok "and never suggests an az_count the profile rejects"
else
    bad "and never suggests an az_count the profile rejects" \
        "az_count=1 fails validation; the apply never starts"
fi

reset_scenario
run_preflight --cloud aws --az-count 2
if ! grep -q 'removes' <<< "$OUT"; then
    ok "and does not suggest it when already at the floor"
else
    bad "and does not suggest it when already at the floor"
fi

printf '\n=== Pre-flight: what teardown will not remove ===\n'

reset_scenario
run_preflight --cloud aws
if grep -q "blocks terraform destroy" <<< "$OUT" && grep -q "7-day deletion window" <<< "$OUT"; then
    ok "AWS: names the bucket and the KMS deletion window"
else
    bad "AWS: names the bucket and the KMS deletion window"
fi

reset_scenario
run_preflight --cloud azure
if grep -q "cannot be purged for 90 days" <<< "$OUT"; then
    ok "Azure: names the Key Vault retention before you apply, not after"
else
    bad "Azure: names the Key Vault retention before you apply, not after"
fi

printf '\n=== Pre-flight: quota is what is still needed ===\n'

# Run against a cluster that is already up -- to re-check it, or to finish
# a partial apply -- the total it needs is already sitting in the "used"
# column. Comparing the total to what is free counts the cluster as its
# own competition. On 2026-09-28 that reported three failures against a
# healthy three-node cluster and no true ones, which is how a check stops
# being read.
reset_scenario
export FAKE_AZ_HELD_CAPACITY=3
export FAKE_AZ_CORES_USED=3
export FAKE_AZ_FAMILY_USED=3
export FAKE_AZ_HELD_IPS=2
export FAKE_AZ_IP_USED=2
run_preflight --cloud azure
if [[ "$RC" == "0" ]] && ! grep -q "vCPUs in eastus: 3/4 used, 1 free — 3 needed" <<< "$OUT"; then
    ok "a cluster that is already up is not its own competition"
else
    bad "a cluster that is already up is not its own competition" \
        "exit ${RC}; $(grep -E 'vCPU|public IP' <<< "$OUT" || true)"
fi

# Said out loud, or the numbers look like they do not add up.
reset_scenario
export FAKE_AZ_HELD_CAPACITY=3
export FAKE_AZ_CORES_USED=3
export FAKE_AZ_FAMILY_USED=3
run_preflight --cloud azure
if grep -q "already held by cluster vault-reference" <<< "$OUT"; then
    ok "and says how much of the need is already met"
else
    bad "and says how much of the need is already met" \
        "$(grep -i 'vcpu' <<< "$OUT" || true)"
fi

# The discount must not apply to somebody else's cluster. Getting this
# wrong makes the check pass when it should fail, which is the direction
# that costs money.
reset_scenario
export FAKE_AZ_CLUSTER=someone-elses
export FAKE_AZ_HELD_CAPACITY=3
export FAKE_AZ_CORES_USED=3
export FAKE_AZ_FAMILY_USED=3
run_preflight --cloud azure
if grep -q "3 needed" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "another cluster's instances are competition, not credit"
else
    bad "another cluster's instances are competition, not credit" \
        "exit ${RC}; $(grep -i 'vcpu' <<< "$OUT" || true)"
fi

# Nor to the same cluster at a different size: each VM family has a quota
# of its own, so the instances being replaced do not relieve the family
# replacing them.
reset_scenario
export FAKE_AZ_HELD_SIZE=Standard_D2s_v5
export FAKE_AZ_HELD_CAPACITY=3
export FAKE_AZ_CORES_USED=3
export FAKE_AZ_FAMILY_USED=3
run_preflight --cloud azure
if grep -q "3 needed" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "the same cluster at another size is not credit either"
else
    bad "the same cluster at another size is not credit either" \
        "exit ${RC}; $(grep -i 'vcpu' <<< "$OUT" || true)"
fi

# The same filter, on the other resource. Addresses are counted by a
# separate query, and a separate mistake: crediting every cluster's
# Standard addresses would hide a subscription that has none left.
reset_scenario
export FAKE_AZ_CLUSTER=someone-elses
export FAKE_AZ_HELD_IPS=2
export FAKE_AZ_IP_USED=2
run_preflight --cloud azure
if grep -q "2 needed" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "another cluster's addresses are competition, not credit"
else
    bad "another cluster's addresses are competition, not credit" \
        "exit ${RC}; $(grep -i 'public IP' <<< "$OUT" || true)"
fi

# Growing a cluster still has to be checked: two held, three wanted, so
# one more is needed and there has to be room for it.
reset_scenario
export FAKE_AZ_HELD_CAPACITY=2
export FAKE_AZ_CORES_USED=2
export FAKE_AZ_CORES_LIMIT=2
export FAKE_AZ_FAMILY_USED=2
export FAKE_AZ_FAMILY_LIMIT=2
run_preflight --cloud azure
if grep -q "1 needed" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "growing a cluster by one node still needs room for one node"
else
    bad "growing a cluster by one node still needs room for one node" \
        "exit ${RC}; $(grep -i 'vcpu' <<< "$OUT" || true)"
fi

printf '\n=== Pre-flight: the one key type Azure takes ===\n'

# ed25519 is the sensible default everywhere else, and is the key the AWS
# profile uses, so carrying it over is the obvious move. Azure refuses it:
# "the provided ssh-ed25519 SSH key is not supported. Only RSA SSH keys
# are supported by Azure". terraform plan catches it, but not until the
# backend exists, which is after the state bootstrap is billing.
reset_scenario
export TF_VAR_ssh_public_key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample seth@host"
run_preflight --cloud azure
if grep -q "Azure only accepts ssh-rsa" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "an ed25519 key fails before the bootstrap, not at the scale set"
else
    bad "an ed25519 key fails before the bootstrap, not at the scale set" \
        "exit ${RC}; $(grep -i 'ssh' <<< "$OUT" || true)"
fi

# Named, so the reader does not have to work out which key was read.
reset_scenario
export TF_VAR_ssh_public_key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample seth@host"
run_preflight --cloud azure
if grep -q "ssh-ed25519" <<< "$OUT"; then
    ok "and says which type it found"
else
    bad "and says which type it found"
fi

reset_scenario
export TF_VAR_ssh_public_key="ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAACAQExample seth@host"
run_preflight --cloud azure
if grep -q "which is the only kind Azure takes" <<< "$OUT" && [[ "$RC" == "0" ]]; then
    ok "an RSA key passes"
else
    bad "an RSA key passes" "exit ${RC}"
fi

# The profile declares ssh_public_key with no default, so an empty one is
# a plan-time refusal rather than a cluster nobody can log into -- but it
# is still cheaper to say so here.
reset_scenario
export TF_VAR_ssh_public_key=""
run_preflight --cloud azure
if grep -q "ssh_public_key is empty" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "an empty key is named rather than read as some other type"
else
    bad "an empty key is named rather than read as some other type" "exit ${RC}"
fi

# AWS takes ed25519 perfectly well, and its own check is about the key
# pair existing in the account. This must not leak across.
reset_scenario
export TF_VAR_ssh_public_key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExample seth@host"
run_preflight --cloud aws
if ! grep -q "ssh-rsa" <<< "$OUT"; then
    ok "and none of this is imposed on the AWS profile"
else
    bad "and none of this is imposed on the AWS profile"
fi

printf '\n=== Pre-flight: Azure credentials are checked against Azure ===\n'

# `az account show` reads a local cache, so it answers whether or not the
# token works. On 2026-09-28 a tenant started refusing the device-code flow
# the login had used; account show kept reporting the subscription, this
# section said ok, and the quota section turned every refused call into
# "this subscription is not offered Standard_F1als_v7" -- which sent half
# an hour at the wrong variable. The AWS branch never had the bug: it calls
# sts get-caller-identity, which is a real request.
reset_scenario
export FAKE_AZ_TOKEN_RC=1
run_preflight --cloud azure
if grep -q "Azure refused a token" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a dead token is a failure, not a cached success"
else
    bad "a dead token is a failure, not a cached success" \
        "exit ${RC}; $(grep -i 'authenticated' <<< "$OUT" || true)"
fi

# The code is the whole diagnosis -- AADSTS530035 (the flow is blocked) and
# AADSTS50076 (MFA required) need completely different responses, and az
# buries both under three lines of suggested commands.
reset_scenario
export FAKE_AZ_TOKEN_RC=1
run_preflight --cloud azure
if grep -q "AADSTS530035" <<< "$OUT"; then
    ok "and the AADSTS code reaches the reader"
else
    bad "and the AADSTS code reaches the reader" \
        "$(grep -i 'refused' <<< "$OUT" || true)"
fi

# The regression, stated directly. Nothing below the credentials section
# may report a finding about the subscription when nothing could be asked.
reset_scenario
export FAKE_AZ_TOKEN_RC=1
run_preflight --cloud azure
if ! grep -q "is not offered" <<< "$OUT" \
    && ! grep -q "no availability zone" <<< "$OUT" \
    && ! grep -q "is restricted in" <<< "$OUT"; then
    ok "and no verdict is reached about a subscription nothing could be asked of"
else
    bad "and no verdict is reached about a subscription nothing could be asked of" \
        "$(grep -E 'not offered|availability zone|restricted' <<< "$OUT" || true)"
fi

# Distinguishable from the token being fine and the subscription genuinely
# not offering the size, which must still fail.
reset_scenario
export FAKE_AZ_REST_RC=1
run_preflight --cloud azure
if grep -q "could not read which VM sizes" <<< "$OUT" \
    && ! grep -q "is not offered" <<< "$OUT"; then
    ok "a refused SKU read is unchecked, not a size the subscription lacks"
else
    bad "a refused SKU read is unchecked, not a size the subscription lacks" \
        "$(grep -E 'not offered|could not read' <<< "$OUT" || true)"
fi

reset_scenario
export FAKE_AZ_ZONES_RC=1
run_preflight --cloud azure
if grep -q "could not read which zones" <<< "$OUT" \
    && ! grep -q "no availability zone" <<< "$OUT"; then
    ok "a refused zone read is unchecked, not a size with no zones"
else
    bad "a refused zone read is unchecked, not a size with no zones" \
        "$(grep -E 'availability zone|could not read' <<< "$OUT" || true)"
fi

# A working token still has to say which account the money comes out of.
reset_scenario
run_preflight --cloud azure
if grep -q "the token still works" <<< "$OUT" && grep -q "subscription:" <<< "$OUT"; then
    ok "a working token reports the subscription it is about to spend in"
else
    bad "a working token reports the subscription it is about to spend in"
fi

printf '\n=== Pre-flight: Azure permissions ===\n'

# --assignee takes the name the directory holds, and a guest identity's
# sign-in name is not it: someone@outlook.com is stored as
# someone_outlook.com#EXT#@tenant.onmicrosoft.com, so the lookup fails
# outright. The old check swallowed that error and warned "could not
# confirm" on an account holding Owner twice -- and warned identically on
# a Contributor, so it could not tell the two apart. The shim answered the
# old spelling happily, which is why this suite passed throughout.
reset_scenario
run_preflight --cloud azure
if logged "--assignee-object-id" && ! grep -qE 'role assignment list --assignee ' "$FAKE_LOG"; then
    ok "roles are looked up by object id, never by the sign-in name"
else
    bad "roles are looked up by object id, never by the sign-in name" \
        "$(grep 'role assignment' "$FAKE_LOG" || true)"
fi

reset_scenario
export FAKE_AZ_ROLES="Contributor"
run_preflight --cloud azure
if grep -q "has neither Owner nor User Access Administrator" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "Contributor alone fails, and the exit code says so"
else
    bad "Contributor alone fails, and the exit code says so" \
        "exit ${RC}; the role assignment fails late and confusingly"
fi

reset_scenario
export FAKE_AZ_ROLES="Owner"
run_preflight --cloud azure
if grep -q "can create role assignments" <<< "$OUT"; then
    ok "Owner passes"
else
    bad "Owner passes"
fi

# The custom role in examples/policies/azure-terraform-apply.json is the
# narrower identity this check exists to let through. Its name is read
# from that file, so this pins the name as written rather than re-reading
# it: a rename on one side only should fail here.
reset_scenario
export FAKE_AZ_ROLES="Vault Reference Terraform Apply"
run_preflight --cloud azure
if grep -q "holds Vault Reference Terraform Apply" <<< "$OUT" \
    && ! grep -q "has neither Owner" <<< "$OUT"; then
    ok "the custom apply role passes, and says the condition was not read"
else
    bad "the custom apply role passes, and says the condition was not read" \
        "$(grep -i 'role' <<< "$OUT" || true)"
fi

# A substring match let any role with Owner in its name through. Storage
# Blob Data Owner is the likeliest one to be held, and it is a data-plane
# role that cannot create a role assignment at all.
reset_scenario
export FAKE_AZ_ROLES=$'Contributor\nStorage Blob Data Owner'
run_preflight --cloud azure
if grep -q "has neither Owner nor User Access Administrator" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a role merely named like Owner does not pass as Owner"
else
    bad "a role merely named like Owner does not pass as Owner" "exit ${RC}"
fi

# The three outcomes have to stay apart. Both of these are "not checked",
# which is a warning; only a successful read returning neither role is a
# failure. Collapsing them is what made the old check useless.
reset_scenario
export FAKE_AZ_OID_RC=1
run_preflight --cloud azure
if grep -q "could not resolve the signed-in identity's object id" <<< "$OUT" \
    && ! grep -q "has neither Owner" <<< "$OUT"; then
    ok "an identity that cannot be resolved is unchecked, not condemned"
else
    bad "an identity that cannot be resolved is unchecked, not condemned"
fi

reset_scenario
export FAKE_AZ_ROLE_RC=1
run_preflight --cloud azure
if grep -q "could not read the signed-in identity's role assignments" <<< "$OUT" \
    && ! grep -q "has neither Owner" <<< "$OUT"; then
    ok "role assignments that cannot be read are unchecked, not condemned"
else
    bad "role assignments that cannot be read are unchecked, not condemned"
fi

printf '\n=== Pre-flight: Azure quota and SKU availability ===\n'

# This whole section reported nothing before: the block under the "Quota
# that bites" heading was guarded `if [[ "$CLOUD" == "aws" ]]`, so a
# subscription that could not run the profile at any size passed the
# pre-flight and failed the apply twenty minutes in, with the VNet, NAT
# gateway, load balancer and Bastion already billing. Every case below is
# a state a real subscription was in on 2026-09-25.

reset_scenario
run_preflight --cloud azure
if grep -q "is offered to this subscription" <<< "$OUT" && [[ "$RC" == "0" ]]; then
    ok "a size the subscription can have passes"
else
    bad "a size the subscription can have passes" "exit ${RC}"
fi

# az vm list-skus filters client-side: it downloads every SKU in every
# region and took 6m15s against a real subscription, even with --size
# naming one. A pre-flight nobody waits for is a pre-flight nobody runs.
reset_scenario
run_preflight --cloud azure
if logged "Microsoft.Compute/skus" && ! logged "vm list-skus"; then
    ok "SKUs are read through the filtered API, not by downloading all of them"
else
    bad "SKUs are read through the filtered API, not by downloading all of them" \
        "$(grep -c . "$FAKE_LOG") az calls logged"
fi

reset_scenario
export FAKE_AZ_SKU_RESTRICTIONS=$'Location:NotAvailableForSubscription\tZone:NotAvailableForSubscription'
run_preflight --cloud azure
if grep -q "is restricted in" <<< "$OUT" \
    && grep -q "NotAvailableForSubscription" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a restricted size fails before anything is created"
else
    bad "a restricted size fails before anything is created" "exit ${RC}"
fi

# Both restriction types are worth printing: Location rules out every zone
# in the region, Zone leaves the others. Naming only the reason code would
# not tell them apart, and both say NotAvailableForSubscription.
reset_scenario
export FAKE_AZ_SKU_RESTRICTIONS=$'Location:NotAvailableForSubscription\tZone:NotAvailableForSubscription'
run_preflight --cloud azure
if grep -q "Location:NotAvailableForSubscription" <<< "$OUT" \
    && grep -q "Zone:NotAvailableForSubscription" <<< "$OUT"; then
    ok "and says which kind of restriction it is"
else
    bad "and says which kind of restriction it is" \
        "$(grep 'restricted' <<< "$OUT" || true)"
fi

reset_scenario
export FAKE_AZ_SKU_FAMILY=""
run_preflight --cloud azure
if grep -q "is not offered" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a size the subscription has never been offered fails"
else
    bad "a size the subscription has never been offered fails" "exit ${RC}"
fi

# The exact arithmetic that blocked 2026-09-25: three nodes at 2 vCPUs
# against a fresh subscription's regional limit of 4.
reset_scenario
export TF_VAR_vm_size=Standard_B2s
export FAKE_AZ_SKU_VCPUS=2
export FAKE_AZ_CORES_LIMIT=4
run_preflight --cloud azure
if grep -q "needs 6 vCPUs" <<< "$OUT" \
    && grep -q "total regional vCPUs" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "three nodes needing 6 vCPUs against a regional limit of 4 fails"
else
    bad "three nodes needing 6 vCPUs against a regional limit of 4 fails" \
        "exit ${RC}; $(grep -i vcpu <<< "$OUT" || true)"
fi

# The reason the family limit is checked separately. Regional headroom of
# 99 says there is plenty of room, and the apply still cannot have any.
reset_scenario
export FAKE_AZ_CORES_LIMIT=99
export FAKE_AZ_FAMILY_LIMIT=0
run_preflight --cloud azure
if grep -q "StandardFalsv7Family vCPUs" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a family capped at 0 fails even with regional headroom to spare"
else
    bad "a family capped at 0 fails even with regional headroom to spare" \
        "exit ${RC}; $(grep -i family <<< "$OUT" || true)"
fi

# The family row comes back in a different case from the SKU's own
# `family` field -- standardBSFamily beside StandardFalsv7Family -- so the
# match has to ignore case or it silently checks nothing and warns.
reset_scenario
export FAKE_AZ_FAMILY_LIMIT=0
run_preflight --cloud azure
if ! grep -q "could not read StandardFalsv7Family" <<< "$OUT"; then
    ok "the family quota row is matched regardless of case"
else
    bad "the family quota row is matched regardless of case" \
        "it fell through to the could-not-read branch and warned instead of failing"
fi

reset_scenario
export FAKE_AZ_IP_LIMIT=1
run_preflight --cloud azure
if grep -q "Standard public IPs" <<< "$OUT" && grep -q "2 needed" <<< "$OUT" \
    && [[ "$RC" != "0" ]]; then
    ok "one free Standard public IP fails: the NAT gateway and the Bastion need two"
else
    bad "one free Standard public IP fails: the NAT gateway and the Bastion need two" \
        "exit ${RC}; $(grep -i 'public ip' <<< "$OUT" || true)"
fi

# internal_lb defaults true, so azurerm_public_ip.lb has count 0 and the
# apply needs two addresses. Flipping it adds a third, and a limit of 2
# that passed a moment ago must now fail -- which is the only way to show
# the number is computed rather than written down.
reset_scenario
export FAKE_AZ_IP_LIMIT=2
run_preflight --cloud azure
RC_INTERNAL="$RC"
reset_scenario
export FAKE_AZ_IP_LIMIT=2
export TF_VAR_internal_lb=false
run_preflight --cloud azure
if [[ "$RC_INTERNAL" == "0" && "$RC" != "0" ]] && grep -q "3 needed" <<< "$OUT"; then
    ok "an internet-facing load balancer needs a third address, and that is counted"
else
    bad "an internet-facing load balancer needs a third address, and that is counted" \
        "internal exit ${RC_INTERNAL}, public exit ${RC}"
fi

reset_scenario
export FAKE_AZ_SKU_ZONES=""
run_preflight --cloud azure
if grep -q "no availability zone" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a size with no zones in the region fails: zone_balance cannot be satisfied"
else
    bad "a size with no zones in the region fails" "exit ${RC}"
fi

reset_scenario
export FAKE_AZ_SKU_ZONES="1"
run_preflight --cloud azure
if grep -q "only 1 zone" <<< "$OUT" && [[ "$RC" == "0" ]]; then
    ok "fewer zones than the profile pins is a warning, not a failure"
else
    bad "fewer zones than the profile pins is a warning, not a failure" "exit ${RC}"
fi

reset_scenario
export FAKE_AZ_SKU_PREMIUM=False
run_preflight --cloud azure
if grep -q "does not support premium storage" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a size without premium storage fails: os_disk is Premium_LRS"
else
    bad "a size without premium storage fails: os_disk is Premium_LRS" "exit ${RC}"
fi

# A quota call that fails is not a quota that is short. Reporting the
# second for the first sends the reader to raise a limit that is fine.
reset_scenario
export FAKE_AZ_VM_USAGE_RC=1
run_preflight --cloud azure
if grep -q "could not read total regional vCPUs" <<< "$OUT" && [[ "$RC" == "0" ]]; then
    ok "quota that cannot be read is a warning, not a shortfall"
else
    bad "quota that cannot be read is a warning, not a shortfall" "exit ${RC}"
fi

# None of this belongs to the AWS profile, which has its own ceiling in
# Elastic IPs. A stray az call there would mean the guard is wrong.
reset_scenario
run_preflight --cloud aws
if ! logged "Microsoft.Compute/skus" && ! logged "list-usage"; then
    ok "the AWS profile asks Azure nothing"
else
    bad "the AWS profile asks Azure nothing" "$(grep '^az' "$FAKE_LOG" || true)"
fi

printf '\n=== Pre-flight: can this identity apply the profile? ===\n'

# Six real applies, every one as an administrator, so this question had never
# been asked of anything. It is asked of IAM rather than of the apply, which
# finds the answer one permission at a time over forty minutes.
reset_scenario
run_preflight --cloud aws
if grep -q "allowed all" <<< "$OUT"; then
    ok "an identity allowed everything is reported as such"
else
    bad "an identity allowed everything is reported as such" "$OUT"
fi

# The count has to come from the policy file rather than from a constant, or
# the section goes stale the first time the policy gains an action.
POLICY_ACTIONS="$(python3 - "${REPO_ROOT}/examples/policies/aws-terraform-apply.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
print(len({a for s in doc["Statement"] for a in s["Action"]}))
PY
)"
if grep -q "allowed all ${POLICY_ACTIONS} actions" <<< "$OUT"; then
    ok "and the number it checked is the number in the policy file (${POLICY_ACTIONS})"
else
    bad "and the number it checked is the number in the policy file (${POLICY_ACTIONS})" \
        "the pre-flight reads the policy with grep rather than jq; a reformat would empty that list"
fi

# A missing permission is a FAIL, not a warning: the apply will stop on it.
reset_scenario
export FAKE_AWS_SIMULATE_DENIED="ec2:CreateVpc kms:CreateKey"
run_preflight --cloud aws
if grep -q "is missing 2 of the" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a missing permission fails the pre-flight"
else
    bad "a missing permission fails the pre-flight" "exit ${RC}"
fi
if grep -q "ec2:CreateVpc" <<< "$OUT" && grep -q "kms:CreateKey" <<< "$OUT"; then
    ok "and it names which ones, rather than only counting them"
else
    bad "and it names which ones, rather than only counting them" "$OUT"
fi
if grep -q "aws-terraform-apply.json" <<< "$OUT"; then
    ok "and names the file to attach"
else
    bad "and names the file to attach" "a count with no remedy is a riddle"
fi

# Being unable to ask is not being unable to apply. A narrow identity is the
# likeliest one to lack iam:SimulatePrincipalPolicy, which is the irony worth
# reporting rather than failing on.
reset_scenario
export FAKE_AWS_SIMULATE_RC=254
run_preflight --cloud aws
if grep -q "would not simulate" <<< "$OUT"; then
    ok "an identity that cannot run the simulation is a warning, not a failure"
else
    bad "an identity that cannot run the simulation is a warning, not a failure" "$OUT"
fi
if grep -q "iam:SimulatePrincipalPolicy" <<< "$OUT"; then
    ok "and it names the permission that would let it answer"
else
    bad "and it names the permission that would let it answer" "$OUT"
fi

# An assumed role answers get-caller-identity with a session ARN, and
# simulate-principal-policy refuses that outright -- "Invalid Entity Arn",
# which reads as a broken pre-flight rather than an ARN needing translation.
reset_scenario
export FAKE_AWS_ARN="arn:aws:sts::123456789012:assumed-role/VaultDeployer/botocore-session-17"
run_preflight --cloud aws
if grep -q "arn:aws:iam::123456789012:role/VaultDeployer" <<< "$OUT"; then
    ok "a session ARN is translated to the role ARN before simulating"
else
    bad "a session ARN is translated to the role ARN before simulating" "$OUT"
fi
if ! grep -q "assumed-role/VaultDeployer/botocore-session" <<< "$OUT" \
   || grep -q "the role, not the session" <<< "$OUT"; then
    ok "and it says it did so, since the two ARNs differ by more than spelling"
else
    bad "and it says it did so, since the two ARNs differ by more than spelling" "$OUT"
fi

# Azure has no equivalent single call, so it must not pretend to make one.
reset_scenario
run_preflight --cloud azure
if ! grep -q "actions the profile" <<< "$OUT"; then
    ok "the Azure profile is not asked an AWS question"
else
    bad "the Azure profile is not asked an AWS question" "$OUT"
fi

printf '\n=== Pre-flight: plan ===\n'

# Pinned to a directory this suite makes. It used to run against the real
# terraform/aws, which has no .terraform in a fresh checkout and does have
# one on any machine where somebody has run init -- so the case answered a
# question about the checkout rather than about the script.
reset_scenario
export FAKE_TF_PROVIDERS_RC=1
run_preflight --cloud aws --dir "$WITH_KEY"
if grep -q "not initialised" <<< "$OUT" && ! logged "plan"; then
    ok "an uninitialised directory is reported, and plan is not attempted"
else
    bad "an uninitialised directory is reported, and plan is not attempted" \
        "planning without init produces a confusing error instead of a clear one"
fi

# The documented order runs the pre-flight before bootstrap, and init
# needs what bootstrap creates, so the first run can never plan. Unless
# the output says to come back, nobody does -- and a run with no FAIL in
# it reads as the whole check.
if grep -q "whether it plans was not checked" <<< "$OUT" \
   && grep -q "run this pre-flight again" <<< "$OUT"; then
    ok "and it says the plan is still unchecked, and to run again after init"
else
    bad "and it says the plan is still unchecked, and to run again after init" \
        "the first real run skipped the plan and said only 'run init'"
fi

# Initialised and still refusing is a different finding, and the two ask
# for opposite things. `terraform providers` resolves the backend, so an
# expired token fails it -- and this was reported as "not initialised",
# naming the one thing that was fine. Running init does not fix a token.
reset_scenario
export FAKE_TF_PROVIDERS_RC=1
export FAKE_TF_PROVIDERS_ERR="Error: error configuring S3 Backend: no valid credential sources for S3 Backend found."
mkdir -p "${WITH_KEY}/.terraform"
run_preflight --cloud aws --dir "$WITH_KEY"
if grep -q "is initialised" <<< "$OUT" && ! grep -q "not initialised" <<< "$OUT"; then
    ok "an initialised directory that still refuses is not blamed on init"
else
    bad "an initialised directory that still refuses is not blamed on init" \
        "the message sent a whole session to run init, which was not the problem"
fi
if grep -q "no valid credential sources" <<< "$OUT"; then
    ok "and it quotes what terraform actually said"
else
    bad "and it quotes what terraform actually said" \
        "the exit status alone cannot say which failure this is"
fi
if grep -q "expired credentials arrive here too" <<< "$OUT"; then
    ok "naming the cause that has actually caused it"
else
    bad "naming the cause that has actually caused it" "$OUT"
fi
rmdir "${WITH_KEY}/.terraform"

reset_scenario
export FAKE_TF_PLAN_RC=1
run_preflight --cloud aws
if grep -q "terraform plan failed" <<< "$OUT" && [[ "$RC" != "0" ]]; then
    ok "a failing plan is a failure and exits non-zero"
else
    bad "a failing plan is a failure and exits non-zero" "exit ${RC}"
fi

reset_scenario
RC=0
OUT="$(PATH="${FAKE_BIN}:${PATH}" "$PREFLIGHT" --cloud gcp 2>&1)" || RC=$?
if [[ "$RC" != "0" ]]; then
    ok "an unsupported cloud is rejected"
else
    bad "an unsupported cloud is rejected"
fi

printf '\n=== Teardown: it does not destroy by accident ===\n'

reset_scenario
export FAKE_TF_STATE_LIST=""
run_teardown "" --cloud aws
if [[ "$RC" == "0" ]] && ! logged "destroy"; then
    ok "empty state exits 0 without calling destroy"
else
    bad "empty state exits 0 without calling destroy" "exit ${RC}"
fi

reset_scenario
export FAKE_TF_STATE_RC=1
run_teardown "" --cloud aws
if [[ "$RC" == "0" ]] && ! logged "destroy"; then
    ok "no state at all exits 0 without calling destroy"
else
    bad "no state at all exits 0 without calling destroy" "exit ${RC}"
fi

reset_scenario
run_teardown "" --cloud aws --plan-only
if ! logged "destroy -auto-approve" && ! logged "delete-objects"; then
    ok "--plan-only destroys nothing and empties nothing"
else
    bad "--plan-only destroys nothing and empties nothing"
fi

reset_scenario
run_teardown "yes" --cloud aws
if [[ "$RC" != "0" ]] && ! logged "destroy -auto-approve"; then
    ok "typing something other than the cloud name aborts"
else
    bad "typing something other than the cloud name aborts" \
        "exit ${RC} — confirmation must be the cloud name, not any input"
fi

reset_scenario
run_teardown "aws" --cloud aws
if logged "destroy -auto-approve"; then
    ok "typing the cloud name proceeds"
else
    bad "typing the cloud name proceeds"
fi

printf '\n=== Teardown: the bucket is emptied before destroy ===\n'

reset_scenario
export FAKE_AWS_Versions_PAGES=1
export FAKE_AWS_DeleteMarkers_PAGES=1
run_teardown "" --cloud aws --yes

if logged "delete-objects"; then
    ok "objects are deleted"
else
    bad "objects are deleted" "destroy fails with BucketNotEmpty without this"
fi

DEL_LINE="$(log_line_of "delete-objects")"
DESTROY_LINE="$(log_line_of "destroy -auto-approve")"
if [[ -n "$DEL_LINE" && -n "$DESTROY_LINE" && "$DEL_LINE" -lt "$DESTROY_LINE" ]]; then
    ok "and they are deleted BEFORE destroy is called"
else
    bad "and they are deleted BEFORE destroy is called" \
        "delete at line ${DEL_LINE:-none}, destroy at line ${DESTROY_LINE:-none}"
fi

if grep -q 'DeleteMarkers' "$FAKE_LOG"; then
    ok "delete markers are collected too, not just object versions"
else
    bad "delete markers are collected too, not just object versions" \
        "s3 rm leaves delete markers behind and the bucket is still not empty"
fi

if grep -q 'delete "file://' "$FAKE_LOG" || grep -q 'file://' "$FAKE_LOG"; then
    ok "the batch is passed as a file, not an inline argument"
else
    bad "the batch is passed as a file, not an inline argument" \
        "an inline --delete built in a pipeline does not work"
fi

printf '\n=== Teardown: the paging loop terminates ===\n'

reset_scenario
export FAKE_AWS_Versions_PAGES=2
export FAKE_AWS_DeleteMarkers_PAGES=0
run_teardown "" --cloud aws --yes
DELETES="$(grep -c 'delete-objects' "$FAKE_LOG" || true)"
if [[ "$DELETES" == "2" ]]; then
    ok "two pages of versions produce two delete calls"
else
    bad "two pages of versions produce two delete calls" \
        "got ${DELETES} — a loop that stops after one page leaves the bucket full"
fi

reset_scenario
export FAKE_AWS_Versions_PAGES=0
export FAKE_AWS_DeleteMarkers_PAGES=0
run_teardown "" --cloud aws --yes
if [[ "$RC" == "0" ]] && ! logged "delete-objects"; then
    ok "an already-empty bucket deletes nothing and still destroys"
else
    bad "an already-empty bucket deletes nothing and still destroys" "exit ${RC}"
fi

reset_scenario
export FAKE_AWS_Versions_PAGES=1
export FAKE_AWS_DELETE_RC=1
run_teardown "" --cloud aws --yes
if [[ "$RC" != "0" ]] && ! logged "destroy"; then
    ok "a failing delete stops the teardown before destroy"
else
    bad "a failing delete stops the teardown before destroy" \
        "exit ${RC} — destroy would remove most of the profile, then stop on BucketNotEmpty"
fi

printf '\n=== Teardown: an identity that cannot empty the bucket ===\n'

# The apply policy carries none of s3:ListBucketVersions, s3:DeleteObject
# or s3:DeleteObjectVersion, so an identity holding only it meets these
# two refusals. Each must stop the run before destroy and say which
# permission is missing; neither may be read as an empty bucket.

reset_scenario
export FAKE_AWS_Versions_PAGES=1
export FAKE_AWS_LIST_ERROR=AccessDenied
run_teardown "" --cloud aws --yes
if [[ "$RC" != "0" ]] && ! logged "destroy"; then
    ok "a refused listing stops the teardown before destroy"
else
    bad "a refused listing stops the teardown before destroy" \
        "exit ${RC} — a refused listing was read as an empty bucket"
fi
if grep -q 's3:ListBucketVersions, s3:DeleteObject and s3:DeleteObjectVersion' <<< "$OUT"; then
    ok "and names the three actions emptying the bucket needs"
else
    bad "and names the three actions emptying the bucket needs" "${OUT}"
fi
if grep -q 'aws: An error occurred (AccessDenied) when calling the ListObjectVersions' <<< "$OUT"; then
    ok "and passes on the refusal AWS gave"
else
    bad "and passes on the refusal AWS gave"
fi

reset_scenario
export FAKE_AWS_LIST_ERROR=NoSuchBucket
run_teardown "" --cloud aws --yes
if [[ "$RC" == "0" ]] && logged "destroy -auto-approve"; then
    ok "a bucket that is already gone is empty, and destroy runs"
else
    bad "a bucket that is already gone is empty, and destroy runs" \
        "exit ${RC} — a re-run after a partial destroy must be able to finish"
fi

reset_scenario
export FAKE_AWS_Versions_PAGES=1
export FAKE_AWS_DELETE_DENIED=1
run_teardown "" --cloud aws --yes
if [[ "$RC" != "0" ]] && ! logged "destroy"; then
    ok "a delete refused key by key, with exit 0, stops before destroy"
else
    bad "a delete refused key by key, with exit 0, stops before destroy" \
        "exit ${RC}"
fi
DELETES="$(grep -c 'delete-objects' "$FAKE_LOG" || true)"
if [[ "$DELETES" == "1" ]]; then
    ok "and stops at the first refused batch rather than asking again"
else
    bad "and stops at the first refused batch rather than asking again" \
        "${DELETES} delete calls — the same page comes back after a refused delete"
fi
if grep -q 's3:DeleteObjectVersion' <<< "$OUT"; then
    ok "and names s3:DeleteObjectVersion"
else
    bad "and names s3:DeleteObjectVersion" "${OUT}"
fi

printf '\n=== Teardown: failures and what survives ===\n'

reset_scenario
export FAKE_TF_DESTROY_RC=1
run_teardown "" --cloud aws --yes
if [[ "$RC" != "0" ]]; then
    ok "a failed destroy exits non-zero"
else
    bad "a failed destroy exits non-zero" \
        "a teardown that reports success while resources bill is the worst outcome"
fi

reset_scenario
run_teardown "" --cloud aws --yes
if grep -q "PendingDeletion\|scheduled for deletion" <<< "$OUT"; then
    ok "AWS: the surviving KMS key is reported"
else
    bad "AWS: the surviving KMS key is reported"
fi

reset_scenario
run_teardown "" --cloud azure --yes
if grep -q "soft-deleted" <<< "$OUT" && grep -q "90" <<< "$OUT"; then
    ok "Azure: the soft-deleted Key Vault and its retention are reported"
else
    bad "Azure: the soft-deleted Key Vault and its retention are reported"
fi

if ! logged "s3api"; then
    ok "Azure: no S3 calls are attempted"
else
    bad "Azure: no S3 calls are attempted"
fi

printf '\n'
printf 'passed: %d   failed: %d\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]] || exit 1
green "All cloud pre-flight tests passed."
