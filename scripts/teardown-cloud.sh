#!/usr/bin/env bash
#
# teardown-cloud.sh — Destroy a cloud profile, including the parts
#                     `terraform destroy` cannot
#
# Usage:
#   ./teardown-cloud.sh --cloud aws|azure [options]
#
# Options:
#   --cloud <aws|azure>  Required.
#   --dir <path>         Terraform directory (default: terraform/<cloud>)
#   --yes                Do not prompt. Intended for scripted teardown.
#   --plan-only          Show what would be destroyed and stop.
#
# WHY THIS EXISTS
#
# `terraform destroy` on these profiles fails, and it fails *after*
# destroying some things — which leaves a half-torn-down deployment
# quietly costing money while looking like it was cleaned up.
#
# AWS: the snapshot bucket has versioning enabled and no force_destroy.
# Once Vault has written a single snapshot, destroy fails with
# BucketNotEmpty. Versioning means deleting the objects is not enough
# either; the delete markers and noncurrent versions have to go too.
# If the bucket cannot be listed or emptied, this stops before destroy
# rather than starting one it knows will stop halfway. Emptying needs
# s3:ListBucketVersions, s3:DeleteObject and s3:DeleteObjectVersion,
# which examples/policies/aws-terraform-apply.json does not carry on
# purpose: they can delete every snapshot. Attach
# examples/policies/aws-terraform-teardown.json beside it to whoever
# runs this (docs/least-privilege.md).
#
# Azure: nothing blocks destroy, but the Key Vault does not actually go
# away. purge_protection_enabled is on and cannot be turned off, so the
# vault is soft-deleted for soft_delete_retention_days — 90 by default —
# and cannot be purged before then by anyone, including you. That is
# deliberate (see terraform/azure/main.tf) and it is worth knowing before
# you run this rather than after.
#
# WHAT SURVIVES ON PURPOSE
#
# This script does not try to defeat those protections. It empties what
# is safe to empty, runs destroy, and then reports what is still there
# and why — because a teardown that silently leaves things behind is how
# a test deployment becomes a line item.
#
# The Terraform state bucket is the one survivor that is not a
# consolation prize. It belongs to the account rather than to the
# cluster, it holds the state of every other cluster in that account, and
# it carries prevent_destroy so this script cannot remove it even by
# accident. See docs/terraform-state.md.
#
# EVERY TERRAFORM CALL PASSES -input=false
#
# terraform/azure declares ssh_public_key with no default, so a destroy
# without it prompts. The calls below pipe terraform through `tail`, which
# buffers until the command exits, so the prompt never reaches the screen:
# the run waits forever, holding the state lock, and the operator sees a
# step header followed by nothing and concludes it finished. Resources
# keep billing behind a teardown that looked complete.
#
# With -input=false a missing variable fails immediately and names itself.
# Export the profile's variables before running this, the same ones the
# apply used.
#
# Requirements: terraform, and the CLI for the chosen cloud (aws or az).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CLOUD=""
TF_DIR=""
ASSUME_YES=false
PLAN_ONLY=false

log()  { printf '[%s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >&2; }
die()  { log "ERROR: $*"; exit 1; }
step() { printf '\n[%s] === %s ===\n' "$(date -u '+%H:%M:%S')" "$*" >&2; }

usage() {
    sed -n '2,${ /^#/!q; s/^# \{0,1\}//p; }' "$0"
    exit 1
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --cloud)     CLOUD="$2"; shift 2 ;;
        --dir)       TF_DIR="$2"; shift 2 ;;
        --yes)       ASSUME_YES=true; shift ;;
        --plan-only) PLAN_ONLY=true; shift ;;
        -h|--help)   usage ;;
        *) die "Unknown argument: $1" ;;
    esac
done

[[ -n "$CLOUD" ]] || die "--cloud is required (aws or azure)"
case "$CLOUD" in
    aws|azure) ;;
    *) die "--cloud must be aws or azure, got: ${CLOUD}" ;;
esac

[[ -n "$TF_DIR" ]] || TF_DIR="${REPO_ROOT}/terraform/${CLOUD}"
[[ -d "$TF_DIR" ]] || die "No Terraform directory at ${TF_DIR}"

command -v terraform >/dev/null 2>&1 || die "terraform not found on PATH"

tf() { terraform -chdir="$TF_DIR" "$@"; }

# ---------------------------------------------------------------------------
# Is there anything to destroy?
# ---------------------------------------------------------------------------
if ! tf state list >/dev/null 2>&1; then
    log "No Terraform state in ${TF_DIR} — nothing to tear down."
    log "If you applied from somewhere else, point --dir at it."
    exit 0
fi

RESOURCE_COUNT="$(tf state list 2>/dev/null | wc -l | tr -d '[:space:]')"
if [[ "${RESOURCE_COUNT:-0}" == "0" ]]; then
    log "State exists but holds no resources — nothing to tear down."
    exit 0
fi

log "State holds ${RESOURCE_COUNT} resource(s) in ${TF_DIR}."

if [[ "$PLAN_ONLY" == true ]]; then
    step "What would be destroyed"
    tf plan -destroy -no-color -input=false 2>&1 | tail -40 >&2
    log ""
    log "Plan only — nothing was destroyed."
    exit 0
fi

# ---------------------------------------------------------------------------
# Confirm
# ---------------------------------------------------------------------------
if [[ "$ASSUME_YES" == false ]]; then
    log ""
    log "About to destroy ${RESOURCE_COUNT} resource(s) in ${CLOUD}."
    log "This is not reversible, and snapshots in the destroyed storage go with it."
    printf 'Type the cloud name to continue: ' >&2
    read -r CONFIRM
    [[ "$CONFIRM" == "$CLOUD" ]] || die "Not confirmed — nothing was destroyed."
fi

# ---------------------------------------------------------------------------
# Clear what blocks destroy
# ---------------------------------------------------------------------------
if [[ "$CLOUD" == "aws" ]]; then
    step "Emptying the snapshot bucket"
    # Versioning is on, so `aws s3 rm --recursive` is not enough: it
    # writes delete markers and leaves noncurrent versions behind, and
    # destroy still fails with BucketNotEmpty. Both have to go.
    if ! command -v aws >/dev/null 2>&1; then
        log "WARNING: aws CLI not found; skipping bucket cleanup."
        log "         terraform destroy will fail on BucketNotEmpty if the"
        log "         bucket holds any snapshot."
    else
        BUCKET="$(tf output -raw vault_snapshot_bucket 2>/dev/null || true)"
        if [[ -z "$BUCKET" ]]; then
            log "No vault_snapshot_bucket output; nothing to empty."
        else
            log "Bucket: ${BUCKET}"
            WORK="$(mktemp -d)"
            trap 'rm -rf "$WORK"' EXIT

            # Both lists matter. `aws s3 rm --recursive` only writes
            # delete markers, which are themselves objects, so the bucket
            # is still not empty and destroy still fails.
            #
            # delete-objects takes at most 1000 keys per call. A test
            # deployment will not reach that, but a long-lived one will,
            # so the loop pages until the listing comes back empty rather
            # than assuming one pass is enough.
            #
            # A refused listing stops the teardown before destroy, and so
            # does a refused delete. Both used to break out of the loop --
            # the listing silently -- and go on to destroy, which removes
            # most of the profile and then stops on BucketNotEmpty: a
            # half-torn-down deployment behind a run that had looked like
            # it emptied the bucket. An identity holding only
            # examples/policies/aws-terraform-apply.json is refused both,
            # because nothing an apply or a destroy does lists or deletes
            # object versions; examples/policies/aws-terraform-teardown.json
            # is what grants them. Stopping here destroys nothing; the
            # operator fixes the permission and runs this again.
            #
            # delete-objects can also fail without failing: S3 answers 200
            # and lists each key it refused under Errors. The output is
            # read for that rather than trusting the exit status, because
            # otherwise the same page comes back on the next listing and
            # the loop never ends.
            for what in Versions DeleteMarkers; do
                while :; do
                    if ! aws s3api list-object-versions --bucket "$BUCKET" --max-items 1000 \
                        --output json \
                        --query "{Objects: ${what}[].{Key:Key,VersionId:VersionId}}" \
                        > "${WORK}/batch.json" 2> "${WORK}/list.err"; then
                        # A bucket already gone is the one refusal that
                        # means empty: a re-run after a destroy that got
                        # as far as removing it.
                        if grep -q 'NoSuchBucket' "${WORK}/list.err"; then
                            log "  bucket no longer exists; nothing to empty."
                            break 2
                        fi
                        sed 's/^/  aws: /' "${WORK}/list.err" >&2
                        die "Could not list ${what} in ${BUCKET}, so it cannot be emptied. terraform destroy has not run; it would remove most of the profile and then stop on BucketNotEmpty. Emptying a versioned bucket needs s3:ListBucketVersions, s3:DeleteObject and s3:DeleteObjectVersion on it, which the apply policy does not grant. Attach examples/policies/aws-terraform-teardown.json as well and run this again (docs/least-privilege.md)."
                    fi

                    # An empty listing renders as {"Objects": null}.
                    if grep -q '"Objects": null' "${WORK}/batch.json" 2>/dev/null; then
                        break
                    fi
                    if ! grep -q '"Key"' "${WORK}/batch.json" 2>/dev/null; then
                        break
                    fi

                    N="$(grep -c '"Key"' "${WORK}/batch.json" || true)"
                    log "  deleting ${N} ${what}..."
                    if ! aws s3api delete-objects --bucket "$BUCKET" \
                        --delete "file://${WORK}/batch.json" --output json \
                        > "${WORK}/deleted.json" 2>&1 \
                        || grep -q '"Errors"' "${WORK}/deleted.json"; then
                        sed 's/^/  aws: /' "${WORK}/deleted.json" >&2
                        die "delete-objects refused ${what} in ${BUCKET}. terraform destroy has not run; it would stop on BucketNotEmpty partway. Deleting a version needs s3:DeleteObjectVersion, and a delete marker is a version."
                    fi
                done
            done
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Destroy
# ---------------------------------------------------------------------------
if [[ "$CLOUD" == "azure" ]]; then
    step "Removing the scale set before destroy sequences the rest"
    # Azure refuses to remove a load balancing rule while a scale set
    # still references that rule's probe:
    #
    #   CannotRemoveRuleUsedByProbeUsedByVMSS
    #
    # And it refuses to create the scale set unless the rule already
    # exists, because a probe no rule sends traffic through cannot be
    # adopted as a health probe:
    #
    #   CannotUseInactiveHealthProbe
    #
    # Those are opposite orders, and depends_on in the configuration can
    # only express one of them plus its reverse. The create order wins
    # there, so the destroy order is arranged here instead.
    #
    # The first real teardown stopped on this, after the Bastion, the NAT
    # gateway, the addresses and the scale set were already gone and
    # before the load balancer and the VNet. So it left the cheap
    # resources running behind a run that had reported failure, which is
    # the shape of teardown failure most likely to be read as success.
    if tf state list 2>/dev/null | grep -qx "azurerm_linux_virtual_machine_scale_set.vault"; then
        if tf destroy -auto-approve -no-color -input=false \
            -target=azurerm_linux_virtual_machine_scale_set.vault 2>&1 | tail -8 >&2; then
            log "Scale set removed."
        else
            log "WARNING: could not remove the scale set on its own."
            log "         destroy below will probably stop on"
            log "         CannotRemoveRuleUsedByProbeUsedByVMSS."
        fi
    else
        log "No scale set in state; nothing to remove first."
    fi
fi

step "terraform destroy"
if tf destroy -auto-approve -no-color -input=false 2>&1 | tail -30 >&2; then
    log "Destroy completed."
else
    die "Destroy failed. Nothing further was attempted — re-run once the cause is fixed, and check the console for partially destroyed resources."
fi

# ---------------------------------------------------------------------------
# What is still there
# ---------------------------------------------------------------------------
step "What survives, and why"

if [[ "$CLOUD" == "aws" ]]; then
    log "KMS keys: scheduled for deletion, not deleted. There are two,"
    log "and only one of them matters."
    log ""
    log "  <cluster>-vault-autounseal   30 day window"
    log "    The seal key. Vault sealed every snapshot's keyring with it,"
    log "    and the snapshot bucket is encrypted with it. If this key is"
    log "    allowed to delete, every snapshot ever taken with it becomes"
    log "    permanently unreadable -- including snapshots from clusters"
    log "    you tore down months ago. Cancel the deletion if any backup"
    log "    is still meant to be restorable."
    log ""
    log "  <cluster>-vault-data          7 day window"
    log "    Node root volumes only. Those volumes are gone already. There"
    log "    is nothing to recover and nothing to cancel."
    log ""
    log "  Cancel with:"
    log "    aws kms cancel-key-deletion --key-id <key-id>"
else
    log "Key Vault: soft-deleted, and it cannot be purged."
    log "  purge_protection_enabled is on and cannot be turned off, so the"
    log "  vault is retained for soft_delete_retention_days (90 by"
    log "  default) and nobody — including you — can purge it earlier."
    log ""
    log "  That is deliberate: losing the auto-unseal key makes every Raft"
    log "  snapshot permanently undecryptable. It also means each apply of"
    log "  this profile leaves a soft-deleted vault behind for 90 days."
    log "  They count against the subscription's Key Vault quota."
    log ""
    log "  The name carries a random suffix, so re-applying still works."
fi

log ""
if [[ "$CLOUD" == "aws" ]]; then
    log "The Terraform state bucket: untouched, and that is correct."
else
    log "The Terraform state account: untouched, and that is correct."
fi
log "  It belongs to the account rather than to this cluster, it holds"
log "  the state of every other cluster in the account, and it carries"
log "  prevent_destroy — so a 'terraform destroy' in the bootstrap"
log "  directory fails rather than quietly taking all of it with it."
log ""
log "  It costs cents a month empty, and the next apply here reuses it."
log "  Removing it means editing terraform/${CLOUD}/bootstrap first,"
log "  which is the deliberate act it ought to be. See"
log "  docs/terraform-state.md."

log ""
log "Check the console before you walk away. A destroy that reported"
log "success can still leave resources it never had in state — anything"
log "created by hand, or by a partial apply that was interrupted."
