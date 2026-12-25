#!/usr/bin/env bash
#
# terraform-to-ansible.sh — Turn Terraform outputs into Ansible group_vars
#
# Usage:
#   ./terraform-to-ansible.sh --cloud aws|azure [options]
#
# Example:
#   ./terraform-to-ansible.sh --cloud aws
#   ./terraform-to-ansible.sh --cloud azure --output ansible/inventory/group_vars/vault_nodes.yml
#
# The seam between "the infrastructure exists" and "Vault is configured on
# it". Terraform knows the KMS key id, the region, the snapshot bucket;
# the Ansible layer needs them to render vault.hcl. Until now that was a
# manual copy-paste from `terraform output` into a group_vars file, which
# is fine once and wrong by the third time somebody does it.
#
# What it does:
#   1. Reads `terraform output -json` from the chosen module.
#   2. Maps the outputs onto the variables ansible/roles/vault expects.
#   3. Writes a group_vars file, refusing to clobber one that exists
#      unless --force is given.
#
# What it deliberately does NOT do:
#   Write an inventory. Instances are discovered dynamically by tag —
#   see ansible/inventory/aws_ec2.yml and azure_rm.yml — because a static
#   inventory goes stale the moment the scale set replaces a node, and
#   goes stale silently.
#
# Requirements: terraform, jq
#   --state-json lets you feed a saved `terraform output -json` instead,
#   which is what the tests use and what a pipeline with a separate plan
#   and apply stage would use.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CLOUD=""
OUTPUT=""
STATE_JSON=""
FORCE=false

log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

usage() {
    sed -n '2,${ /^#/!q; s/^# \{0,1\}//p; }' "$0"
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --cloud)      CLOUD="$2"; shift 2 ;;
        --output)     OUTPUT="$2"; shift 2 ;;
        --state-json) STATE_JSON="$2"; shift 2 ;;
        --force)      FORCE=true; shift ;;
        -h|--help)    usage ;;
        *) die "Unknown argument: $1" ;;
    esac
done

[[ -n "$CLOUD" ]] || die "--cloud is required (aws or azure)"
[[ "$CLOUD" == "aws" || "$CLOUD" == "azure" ]] || die "--cloud must be aws or azure, got: ${CLOUD}"

# The inventory file name is not the cloud's name and cannot be derived
# from it. Each dynamic inventory plugin reads only a file named for
# itself -- amazon.aws.aws_ec2 wants *aws_ec2.yml, azure.azcollection's
# azure_rm wants *azure_rm.yml -- and rejects any other name before
# looking inside it. The next-step hint at the end of this script used to
# interpolate ${CLOUD} into the path and print inventory/aws.yml, which
# is the dead name bug 6 in docs/roadmap.md is about: the plugin refuses
# it unread, so the run reports success against zero hosts. Map the name
# here rather than building it from the cloud, so the hint can only print
# a name that has a file behind it.
case "$CLOUD" in
    aws)   INVENTORY_FILE="aws_ec2.yml" ;;
    azure) INVENTORY_FILE="azure_rm.yml" ;;
esac

command -v jq >/dev/null 2>&1 || die "jq not found on PATH"

# Beside the inventory, because that is one of the two places Ansible
# reads group_vars from -- the other is beside the playbook. This used to
# be ansible/group_vars/, beside neither. Ad-hoc `ansible` run from
# ansible/ happened to read it; ansible-playbook did not, so on the first
# real apply site.yml saw no vault_seal_type and would have rendered the
# role default, shamir, onto nodes meant to auto-unseal. tests/ansible
# asks ansible-playbook what it sees.
[[ -n "$OUTPUT" ]] || OUTPUT="${REPO_ROOT}/ansible/inventory/group_vars/vault_nodes.yml"

# ---------------------------------------------------------------------------
# Read the outputs
# ---------------------------------------------------------------------------
if [[ -n "$STATE_JSON" ]]; then
    [[ -f "$STATE_JSON" ]] || die "No such file: ${STATE_JSON}"
    OUTPUTS="$(cat "$STATE_JSON")"
else
    command -v terraform >/dev/null 2>&1 || die "terraform not found on PATH"
    MODULE_DIR="${REPO_ROOT}/terraform/${CLOUD}"
    [[ -d "$MODULE_DIR" ]] || die "No such module: ${MODULE_DIR}"

    log "Reading terraform outputs from ${MODULE_DIR}..."
    OUTPUTS="$(terraform -chdir="$MODULE_DIR" output -json 2>/dev/null)" \
        || die "Could not read terraform outputs — has ${CLOUD} been applied?"
fi

echo "$OUTPUTS" | jq -e . >/dev/null 2>&1 || die "Terraform output is not valid JSON"

# `terraform output -json` nests each value under .value. Fail loudly on a
# missing key rather than emitting a group_vars file with "null" in it,
# which would render a broken vault.hcl and fail much later, on the node.
#
# Every get() must run BEFORE the output file is opened. Inside a heredoc
# the die() below exits only the command substitution's subshell: the
# enclosing `cat` still succeeds, so the script would write the empty
# value it was trying to prevent and exit 0. Assigning to a variable in
# the main shell makes set -e see the failure.
get() {
    local key="$1"
    local value
    value="$(echo "$OUTPUTS" | jq -r --arg k "$key" '.[$k].value // empty')"
    [[ -n "$value" ]] || die "Terraform output '${key}' is missing or empty — was ${CLOUD} applied with the current configuration?"
    printf '%s' "$value"
}

# ---------------------------------------------------------------------------
# Refuse to clobber
# ---------------------------------------------------------------------------
if [[ -f "$OUTPUT" && "$FORCE" == false ]]; then
    die "${OUTPUT} already exists — pass --force to overwrite it"
fi

# ---------------------------------------------------------------------------
# Render
# ---------------------------------------------------------------------------
GENERATED_AT="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

# Resolved up front, before the output file exists — see the note on
# get(). A missing output has to abort with nothing written, not leave a
# half-populated file behind for the next run to trip over.
CLUSTER_TAG="$(get vault_cluster_tag)"
CLUSTER_NAME="${CLUSTER_TAG#*=}"
VAULT_ADDR_OUT="$(get vault_addr)"

case "$CLOUD" in
    aws)
        AWS_REGION="$(get aws_region)"
        KMS_REGION="$(get vault_autounseal_kms_region)"
        KMS_KEY_ID="$(get vault_autounseal_kms_key_id)"
        SNAPSHOT_BUCKET="$(get vault_snapshot_bucket)"
        ;;
    azure)
        SUBSCRIPTION_ID="$(get subscription_id)"
        TENANT_ID="$(get vault_autounseal_tenant_id)"
        KEY_VAULT_NAME="$(get vault_autounseal_key_vault_name)"
        KEY_NAME="$(get vault_autounseal_key_name)"
        SCALE_SET_NAME="$(get vault_scale_set_name)"
        RESOURCE_GROUP="$(get resource_group_name)"
        SNAPSHOT_ACCOUNT="$(get vault_snapshot_storage_account)"
        SNAPSHOT_CONTAINER="$(get vault_snapshot_container)"

        # The load balancer's address, for the renewal timer's IP SANs.
        # vault_addr is https://<frontend ip>:8200 on this profile, and a
        # client through the load balancer verifies that address, so the
        # renewed leaf has to carry it the way the boot-time one does.
        # Refused rather than guessed if it is not an address: a name
        # here would be issued as an IP SAN and refused by Vault.
        LB_ADDRESS="${VAULT_ADDR_OUT#*://}"
        LB_ADDRESS="${LB_ADDRESS%%[:/]*}"
        [[ "$LB_ADDRESS" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] \
            || die "vault_addr '${VAULT_ADDR_OUT}' does not name the load balancer by IPv4 address, which terraform/azure always does -- is this the Azure profile's output?"
        ;;
esac

mkdir -p "$(dirname "$OUTPUT")"

case "$CLOUD" in
    aws)
        cat > "$OUTPUT" <<EOF
---
# Generated by scripts/terraform-to-ansible.sh from terraform/aws
# outputs at ${GENERATED_AT}. Re-run it rather than editing this file;
# hand edits drift from the infrastructure they describe and nothing
# catches that.

vault_cloud: aws
vault_aws_region: ${AWS_REGION}

vault_seal_type: awskms
vault_awskms_region: ${KMS_REGION}
vault_awskms_key_id: ${KMS_KEY_ID}

# Raft peers are discovered through the EC2 API by this tag rather than
# listed statically, so replacing a node needs no inventory change. The
# same tag drives ansible/inventory/aws_ec2.yml.
vault_cluster_tag: ${CLUSTER_TAG}
vault_cluster_name: ${CLUSTER_NAME}

vault_snapshot_bucket: ${SNAPSHOT_BUCKET}
vault_api_addr: ${VAULT_ADDR_OUT}
EOF
        ;;
    azure)
        cat > "$OUTPUT" <<EOF
---
# Generated by scripts/terraform-to-ansible.sh from terraform/azure
# outputs at ${GENERATED_AT}. Re-run it rather than editing this file;
# hand edits drift from the infrastructure they describe and nothing
# catches that.

vault_cloud: azure
vault_azure_subscription_id: ${SUBSCRIPTION_ID}

vault_seal_type: azurekeyvault
vault_azurekeyvault_tenant_id: ${TENANT_ID}
vault_azurekeyvault_vault_name: ${KEY_VAULT_NAME}
vault_azurekeyvault_key_name: ${KEY_NAME}

# Raft peers are discovered by enumerating the scale set, not by tag:
# go-discover's azure provider rejects a mix of the two selectors, and
# its tag mode matches network-interface tags rather than the VM tags
# Terraform sets. See ansible/roles/vault/templates/vault.hcl.j2.
vault_scale_set_name: ${SCALE_SET_NAME}
vault_resource_group: ${RESOURCE_GROUP}

# Still emitted because ansible/inventory/azure_rm.yml filters on it.
vault_cluster_tag: ${CLUSTER_TAG}
vault_cluster_name: ${CLUSTER_NAME}

vault_snapshot_storage_account: ${SNAPSHOT_ACCOUNT}
vault_snapshot_container: ${SNAPSHOT_CONTAINER}
vault_api_addr: ${VAULT_ADDR_OUT}

# The load balancer's address, which every leaf must carry as an IP SAN
# for clients that arrive through it. Read by ansible/roles/vault_pki's
# renewal timer; without it the first renewal drops the address.
vault_pki_extra_ip_sans:
  - ${LB_ADDRESS}
EOF
        ;;
esac

# The Bastion host, for scripts/bastion-proxy.sh. Written here rather than
# typed into the inventory because the name is Terraform's to know: the
# inventory would go stale the moment a cluster is rebuilt under a
# different name, and it would go stale silently -- every host would fail
# to connect, which reads as a broken tunnel rather than a wrong name.
if [[ "$CLOUD" == "azure" ]]; then
    BASTION_NAME="$(jq -r '.bastion_name.value // ""' <<< "$OUTPUTS")"
    BASTION_RG="$(jq -r '.bastion_resource_group.value // ""' <<< "$OUTPUTS")"
    if [[ -n "$BASTION_NAME" ]]; then
        {
            echo ""
            echo "# Azure Bastion, read by scripts/bastion-proxy.sh through the"
            echo "# ProxyCommand below. See terraform/azure/bastion.tf."
            echo "vault_bastion_name: \"${BASTION_NAME}\""
            echo "vault_bastion_resource_group: \"${BASTION_RG}\""
            echo ""
            echo "# The nodes have no public address and 22 is open only from the"
            echo "# Bastion subnet, so every connection goes through the tunnel."
            echo "#"
            echo "# This lives here rather than in inventory/azure_rm.yml because a"
            echo "# plugin configuration's top-level keys are the plugin's own"
            echo "# options, and anything that is not one is ignored without a"
            echo "# word. Set there it reached no host: every connection skipped"
            echo "# the ProxyCommand and ssh tried to resolve an Azure resource id"
            echo "# as a hostname. Here it applies to the vault_nodes group the"
            echo "# inventory builds, beside the two names it interpolates."
            echo "#"
            echo "# The script path is absolute because {{ playbook_dir }} is not"
            echo "# the directory the playbook is run from: ansible-playbook"
            echo "# playbooks/site.yml resolves it to ansible/playbooks, while an"
            echo "# ad-hoc ansible command resolves it to ansible. A relative path"
            echo "# therefore works for a ping and fails for the playbook, and the"
            echo "# failure reads as a network fault rather than a missing file."
            echo "ansible_ssh_common_args: >-"
            echo "  -o StrictHostKeyChecking=accept-new"
            echo "  -o ProxyCommand=\"${REPO_ROOT}/scripts/bastion-proxy.sh"
            echo "  --target-resource-id %h --resource-port %p"
            echo "  --bastion-name {{ vault_bastion_name }}"
            echo "  --resource-group {{ vault_bastion_resource_group }}\""
        } >> "$OUTPUT"
    else
        log "No bastion in the outputs (bastion_enabled = false)."
        log "  The inventory cannot reach these nodes unless you have another route into the VNet."
    fi
fi

log "Wrote ${OUTPUT}"
log ""
log "Then run the playbook against the discovered nodes:"
log "  cd ansible && ansible-playbook -i inventory/${INVENTORY_FILE} playbooks/site.yml"
