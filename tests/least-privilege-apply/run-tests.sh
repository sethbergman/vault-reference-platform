#!/usr/bin/env bash
#
# run-tests.sh — Apply the AWS profile as an identity that is not an administrator
#
# Usage:
#   ./tests/least-privilege-apply/run-tests.sh
#
# Takes a few minutes. Costs nothing and creates nothing outside a local
# process.
#
# WHY THIS EXISTS
#
# Every real apply of this repository's cloud profiles -- six of them, across
# two clouds -- was driven by an administrator. So the profiles are known to
# work for somebody who can do anything, which is the one identity nobody
# should be using. "What does this actually need?" had no answer.
#
# examples/policies/aws-terraform-apply.json is that answer, and this suite is
# what keeps it true. It applies and destroys terraform/aws as an IAM user
# holding only that policy, against an emulated AWS API that enforces IAM.
#
# HOW THE POLICY WAS WRITTEN, WHICH MATTERS FOR TRUSTING IT
#
# Not by reading AWS documentation and not by guessing. moto's request
# recorder captured every request one apply and one destroy actually made --
# 565 of them -- and each one names its service in the SigV4 credential scope
# and its action in the request body or the X-Amz-Target header. 115 actions,
# read off what the provider did rather than off what the configuration says.
#
# Two of them are the argument for deriving rather than guessing:
# `sts:GetCallerIdentity` is called even with `skip_requesting_account_id`
# set, and the provider probes `ec2:GetInstanceUefiData` and
# `elasticloadbalancing:DescribeCapacityReservation` -- nobody writing a
# policy by hand would include those, and the apply fails without them.
#
# WHAT A GREEN RUN MEANS, AND WHAT IT DOES NOT
#
# It means: the profile applies and destroys with those actions and no others,
# for eight of the nine services it uses. Every denial in this emulator is a
# real policy evaluation against a real access key.
#
# It does NOT mean:
#
#   - that S3 is covered. moto names S3 actions from botocore OPERATION names
#     rather than IAM action names -- a bucket HEAD is checked as
#     `s3:HeadBucket`, which IAM does not have -- so this run hands it `s3:*`
#     and proves nothing about the S3 statement. That statement is derived
#     from the 25 recorded bucket requests and is the part of the file a real
#     apply still has to settle.
#   - that the policy is MINIMAL. It is sufficient by construction; an action
#     the provider requests is not necessarily one AWS requires.
#   - that it is resource-scoped. Every statement is `Resource: "*"`. This
#     narrows what the identity can do, not what it can do it to.
#   - that AWS agrees. moto's evaluator is an approximation: no SCPs, no
#     permission boundaries, no resource policies.
#
# docs/least-privilege.md states all of that in the same words.
#
# WHY THERE IS A THIRD RUN BETWEEN THE APPLY AND THE DESTROY
#
# An apply and a destroy are not everything an operator does with this
# identity. The documented upgrade on AWS is to bump `vault_version` and
# apply again (docs/rolling-upgrades.md), and that is an UPDATE: a new launch
# template version, then an instance refresh. A policy read off a create and
# a destroy cannot contain either, and until 2026-11-27 this one did not --
# the bump was refused at `ec2:CreateLaunchTemplateVersion`, which is what
# the fifth AWS session would have found on its ninth checklist item.
#
# The bump here is targeted at the launch template, for two reasons that are
# both about the emulator rather than the profile:
#
#   - moto does not implement StartInstanceRefresh. The provider retries a
#     500 until its timeout, so an untargeted bump hangs rather than failing.
#   - moto reports a referenced security group as `<account>/<sg-id>` and
#     drops rule descriptions, so a second plan offers to "fix" six rules
#     AWS would leave alone. The 2026-09-24 bump against a real account
#     reported one change, not seven.
#
# So the template half of the upgrade is evaluated here, and the refresh
# half is not. The three autoscaling actions for it -- StartInstanceRefresh
# always, CancelInstanceRefresh and DescribeInstanceRefreshes when a refresh
# is already running -- were read off terraform-provider-aws 5.100.0's
# startInstanceRefresh, not off a recording. The suite pins that they are in
# the file, which is all it can do; nothing has evaluated them.
#
# WHY THE NEGATIVE CASES ARE HERE
#
# A positive result alone cannot distinguish "the policy is sufficient" from
# "authorization is not switched on". Each negative run removes one action and
# requires the apply to fail. They are chosen as three different shapes:
# a create nothing works without, a read nobody would think to grant, and a
# read of something the profile itself created.
#
# WHY THE TEARDOWN HAS A CASE OF ITS OWN
#
# The destroy above runs against an empty bucket, because nothing in an
# emulated apply writes a snapshot. A real one is never empty: the timer
# writes a snapshot within the hour, versioning keeps every one, and
# `terraform destroy` stops on BucketNotEmpty. scripts/teardown-cloud.sh
# empties the bucket first, and that needs three S3 actions the apply
# policy deliberately does not carry -- s3:ListBucketVersions,
# s3:DeleteObject, s3:DeleteObjectVersion -- because they let whoever holds
# them delete every snapshot, and building the cluster does not need to.
# They live in examples/policies/aws-terraform-teardown.json, attached only
# to whoever tears down.
#
# So the teardown case writes objects first -- two versions of one key and a
# delete marker on another, the two things a versioned bucket holds -- and
# then runs the real teardown script three times against one apply:
#
#   as the apply identity      it must stop at the listing, destroying
#                              nothing
#   as one lacking DeleteObject  it must stop at the delete, destroying
#                              nothing. Not the action the first stop names
#                              first, which is the point of choosing it
#   as apply + teardown        it must empty the bucket, by the exact
#                              counts written, and destroy everything
#
# Two of the three actions are evaluated here and one is not. moto checks a
# version listing as s3:ListBucketVersions and a batch delete as
# s3:DeleteObject, both as IAM names them, but never checks
# s3:DeleteObjectVersion on a batch delete, which AWS does for every key
# carrying a VersionId -- that is, for every key this script deletes. The
# suite pins that the action is in the file, which is all it can do.
#
# Requirements: terraform, python3 with moto[server] and boto3, curl, jq, aws

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
TF_DIR="${REPO_ROOT}/terraform/aws"
POLICY="${REPO_ROOT}/examples/policies/aws-terraform-apply.json"
TEARDOWN_POLICY="${REPO_ROOT}/examples/policies/aws-terraform-teardown.json"
TEARDOWN="${REPO_ROOT}/scripts/teardown-cloud.sh"

OVERRIDE_SRC="${SCRIPT_DIR}/provider_override.tf"
OVERRIDE_DST="${TF_DIR}/zz_leastpriv_override.tf"
BACKEND_SRC="${SCRIPT_DIR}/backend_override.tf"
BACKEND_DST="${TF_DIR}/zz_leastpriv_backend_override.tf"

ENDPOINT="http://localhost:5000"
WORK="$(mktemp -d)"
MOTO_PID=""
CLAIMED=false

PASS=0
FAIL=0

green() { printf '\033[32m%s\033[0m\n' "$*"; }
red()   { printf '\033[31m%s\033[0m\n' "$*"; }
info()  { printf '\033[36m%s\033[0m\n' "$*"; }

ok()  { PASS=$((PASS + 1)); green "  PASS  $1"; }
bad() { FAIL=$((FAIL + 1)); red   "  FAIL  $1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; return 0; }

usage() {
    sed -n '2,${ /^#/!q; s/^# \{0,1\}//p; }' "$0"
    exit 1
}

[[ "${1:-}" == "-h" || "${1:-}" == "--help" ]] && usage

stop_moto() {
    if [[ -n "$MOTO_PID" ]]; then
        kill "$MOTO_PID" 2>/dev/null
        wait "$MOTO_PID" 2>/dev/null
        MOTO_PID=""
    fi
}

cleanup() {
    stop_moto
    # Only remove what this run put there. A suite that cleans a workspace it
    # never claimed is a suite that deletes somebody's half-finished apply.
    if [[ "$CLAIMED" == true ]]; then
        rm -f "$OVERRIDE_DST" "$BACKEND_DST" \
              "${TF_DIR}/terraform.tfstate" \
              "${TF_DIR}/terraform.tfstate.backup" \
              "${TF_DIR}/.terraform.tfstate.lock.info"
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------
for dep in terraform python3 curl jq aws; do
    command -v "$dep" >/dev/null 2>&1 || { red "ERROR: ${dep} not found on PATH"; exit 1; }
done
python3 -c "import moto, boto3" 2>/dev/null \
    || { red "ERROR: moto and boto3 are needed (pip install 'moto[server]' boto3)"; exit 1; }
[[ -f "$POLICY" ]] || { red "ERROR: no policy at ${POLICY}"; exit 1; }
[[ -f "$TEARDOWN_POLICY" ]] || { red "ERROR: no policy at ${TEARDOWN_POLICY}"; exit 1; }

if [[ -f "$OVERRIDE_DST" || -f "$BACKEND_DST" ]]; then
    red "ERROR: ${TF_DIR} already has this suite's override files."
    red "       Another run is in progress, or one died. Remove them and retry."
    exit 1
fi

if curl -fsS --max-time 2 "$ENDPOINT" >/dev/null 2>&1; then
    red "ERROR: something is already answering on ${ENDPOINT}."
    red "       A moto left behind by an earlier run would answer every call"
    red "       and make this suite report on state it did not create. Kill it:"
    red "         pkill -f 'moto[.]server'"
    exit 1
fi

CLAIMED=true
cp "$OVERRIDE_SRC" "$OVERRIDE_DST"
cp "$BACKEND_SRC" "$BACKEND_DST"

start_moto() {
    stop_moto
    MOTO_IAM_LOAD_MANAGED_POLICIES=true \
        python3 -m moto.server -p 5000 >"${WORK}/moto.log" 2>&1 &
    MOTO_PID=$!
    for _ in $(seq 1 40); do
        curl -fsS --max-time 1 "$ENDPOINT" >/dev/null 2>&1 && return 0
        sleep 0.5
    done
    bad "the emulator answers on ${ENDPOINT}" "$(tail -5 "${WORK}/moto.log")"
    return 1
}

# The state belongs to an emulator that dies with the process, so each case
# starts from nothing. `.terraform` is left alone: it holds the provider
# plugins, and removing it re-downloads them for every case.
reset_state() {
    rm -f "${TF_DIR}/terraform.tfstate" \
          "${TF_DIR}/terraform.tfstate.backup" \
          "${TF_DIR}/.terraform.tfstate.lock.info"
}

# apply_as <label> [--without ACTION] — returns terraform's exit status.
apply_as() {
    local label="$1"; shift
    reset_state
    start_moto || return 99

    local creds
    if ! creds="$(python3 "${SCRIPT_DIR}/setup_identity.py" "$ENDPOINT" "$POLICY" "$@" 2>"${WORK}/${label}-setup.log")"; then
        bad "the narrow identity could be created (${label})" "$(tail -5 "${WORK}/${label}-setup.log")"
        return 99
    fi
    CREDS="$creds"
    read -r KEY_ID SECRET <<< "$creds"

    AWS_ACCESS_KEY_ID="$KEY_ID" AWS_SECRET_ACCESS_KEY="$SECRET" \
    AWS_DEFAULT_REGION=us-east-1 TF_IN_AUTOMATION=1 \
        terraform -chdir="$TF_DIR" apply -auto-approve -input=false -no-color \
        >"${WORK}/${label}-apply.log" 2>&1
}

# A version the profile does not default to, so the bump changes the
# rendered user data. Any value would do; the emulator installs nothing.
BUMP_VERSION="1.17.3"

# bump_as <label> — the documented upgrade, as the identity apply_as just
# created, against the state apply_as just wrote. Targeted at the launch
# template: see WHY THERE IS A THIRD RUN above.
bump_as() {
    local label="$1"
    AWS_ACCESS_KEY_ID="$KEY_ID" AWS_SECRET_ACCESS_KEY="$SECRET" \
    AWS_DEFAULT_REGION=us-east-1 TF_IN_AUTOMATION=1 \
    TF_VAR_vault_version="$BUMP_VERSION" \
        terraform -chdir="$TF_DIR" apply -auto-approve -input=false -no-color \
        -target=aws_launch_template.vault \
        >"${WORK}/${label}-bump.log" 2>&1
}

# The launch template's latest_version, read from state. The refresh fires on
# this number moving (terraform/aws/compute.tf), so it is the value that says
# whether a bump did anything.
template_version() {
    terraform -chdir="$TF_DIR" show -json 2>/dev/null | jq -r '
        [.values.root_module.resources[]
         | select(.address == "aws_launch_template.vault")
         | .values.latest_version][0] // "none"'
}

# ---------------------------------------------------------------------------
info ""
info "=== The profile applies as an identity holding only the policy ==="
# ---------------------------------------------------------------------------
if ! start_moto; then exit 1; fi

if AWS_ACCESS_KEY_ID=setup AWS_SECRET_ACCESS_KEY=setup \
   AWS_DEFAULT_REGION=us-east-1 TF_IN_AUTOMATION=1 \
   terraform -chdir="$TF_DIR" init -input=false -no-color \
   >"${WORK}/init.log" 2>&1; then
    ok "terraform init"
else
    bad "terraform init" "$(tail -15 "${WORK}/init.log")"
    exit 1
fi
stop_moto

apply_as positive
APPLY_RC=$?
if [[ "$APPLY_RC" == "0" ]]; then
    ok "the AWS profile applies with no permission it was not granted"
else
    bad "the AWS profile applies with no permission it was not granted" \
        "$(grep -iE 'not authorized|AccessDenied|Error:' "${WORK}/positive-apply.log" | head -8)"
fi

# The upgrade, between the two. The version has to move as well as the apply
# succeeding: a bump that changes nothing also succeeds, with every
# permission or none, and is what the "$Latest" defect looked like from the
# outside on 2026-09-24.
if [[ "$APPLY_RC" == "0" ]]; then
    BEFORE="$(template_version)"
    if bump_as positive; then
        AFTER="$(template_version)"
        if [[ "$BEFORE" =~ ^[0-9]+$ && "$AFTER" == "$((BEFORE + 1))" ]]; then
            ok "a vault_version bump writes a new launch template version (${BEFORE} -> ${AFTER})"
        else
            bad "a vault_version bump writes a new launch template version" \
                "latest_version went from ${BEFORE} to ${AFTER}; the bump applied and changed nothing"
        fi
    else
        bad "a vault_version bump writes a new launch template version" \
            "$(grep -iE 'not authorized|AccessDenied|Error:' "${WORK}/positive-bump.log" | head -8)"
    fi
else
    bad "a vault_version bump writes a new launch template version" "the apply did not finish"
fi

# The destroy runs as the same identity, on the same running emulator, so the
# policy has to cover teardown too -- which is half of what an operator does
# and the half a policy written from the apply alone always misses.
if [[ "$APPLY_RC" == "0" ]]; then
    if AWS_ACCESS_KEY_ID="$KEY_ID" AWS_SECRET_ACCESS_KEY="$SECRET" \
       AWS_DEFAULT_REGION=us-east-1 TF_IN_AUTOMATION=1 \
       terraform -chdir="$TF_DIR" destroy -auto-approve -input=false -no-color \
       >"${WORK}/destroy.log" 2>&1; then
        ok "and destroys it again with the same policy"
    else
        bad "and destroys it again with the same policy" \
            "$(grep -iE 'not authorized|AccessDenied|Error:' "${WORK}/destroy.log" | head -8)"
    fi
else
    bad "and destroys it again with the same policy" "the apply did not finish"
fi
stop_moto

# ---------------------------------------------------------------------------
info ""
info "=== Removing one action stops the apply ==="
# ---------------------------------------------------------------------------
# Without these, a green run above is equally consistent with authorization
# never having been switched on. Three shapes of permission, deliberately:
#
#   ec2:CreateVpc        nothing works without it
#   ec2:DescribeImages   a read, not a write: the AMI data source resolves
#                        before anything is created, so this fails the plan
#                        rather than the apply
#   iam:GetRole          a read of something the profile itself created
#
# `ec2:DescribeNetworkAcls` was the obvious third and is NOT here, because
# the apply succeeds without it. The provider asks for it and does not need
# the answer, which is the clearest evidence available that this policy is
# derived from what the profile REQUESTS rather than from what it requires --
# a safe upper bound, not a minimal set. docs/least-privilege.md says so, and
# names the pruning pass that would settle the difference.
for victim in ec2:CreateVpc ec2:DescribeImages iam:GetRole; do
    label="without-${victim//:/-}"
    apply_as "$label" --without "$victim"
    rc=$?
    if [[ "$rc" == "99" ]]; then
        continue
    elif [[ "$rc" != "0" ]]; then
        ok "without ${victim}, the apply fails"
    else
        bad "without ${victim}, the apply fails" \
            "it applied anyway, so the policy says more than this suite proves"
    fi
    stop_moto
done

# The same for the upgrade. The apply has to succeed first -- the action is
# not needed to create the template -- so a failure here is the bump's.
apply_as without-bump-permission --without ec2:CreateLaunchTemplateVersion
rc=$?
if [[ "$rc" == "0" ]]; then
    if bump_as without-bump-permission; then
        bad "without ec2:CreateLaunchTemplateVersion, the bump fails" \
            "it bumped anyway, so the positive bump above proves nothing"
    elif grep -q 'ec2:CreateLaunchTemplateVersion' "${WORK}/without-bump-permission-bump.log"; then
        ok "without ec2:CreateLaunchTemplateVersion, the apply succeeds and the bump fails naming it"
    else
        bad "without ec2:CreateLaunchTemplateVersion, the bump fails naming it" \
            "$(grep -iE 'Error:' "${WORK}/without-bump-permission-bump.log" | head -4)"
    fi
elif [[ "$rc" != "99" ]]; then
    bad "without ec2:CreateLaunchTemplateVersion, the apply still succeeds" \
        "$(grep -iE 'not authorized|AccessDenied|Error:' "${WORK}/without-bump-permission-apply.log" | head -4)"
fi
stop_moto

# ---------------------------------------------------------------------------
info ""
info "=== The teardown empties a bucket only with the teardown policy ==="
# ---------------------------------------------------------------------------
# See WHY THE TEARDOWN HAS A CASE OF ITS OWN in the header.

# Path-style addressing, for the same reason provider_override.tf sets it:
# there is no wildcard DNS in front of the emulator.
printf '[default]\ns3 =\n    addressing_style = path\n' > "${WORK}/aws-config"

# creds_for <name> — the key pair setup_identity.py printed for that user.
creds_for() {
    awk -v n="$1" '$1 == n { print $2, $3 }' <<< "$CREDS"
}

# run_as <name|apply> <command...> — run one command as that identity.
run_as() {
    local who="$1"; shift
    local key secret
    if [[ "$who" == "apply" ]]; then
        key="$KEY_ID"; secret="$SECRET"
    else
        read -r key secret <<< "$(creds_for "$who")"
    fi
    AWS_ACCESS_KEY_ID="$key" AWS_SECRET_ACCESS_KEY="$secret" \
    AWS_DEFAULT_REGION=us-east-1 TF_IN_AUTOMATION=1 \
    AWS_ENDPOINT_URL="$ENDPOINT" AWS_CONFIG_FILE="${WORK}/aws-config" \
    AWS_SHARED_CREDENTIALS_FILE=/dev/null \
        "$@"
}

state_count() {
    terraform -chdir="$TF_DIR" state list 2>/dev/null | wc -l | tr -d '[:space:]'
}

apply_as teardown --teardown "$TEARDOWN_POLICY" --teardown-without s3:DeleteObject
rc=$?
if [[ "$rc" == "0" ]]; then
    BUCKET="$(terraform -chdir="$TF_DIR" output -raw vault_snapshot_bucket 2>/dev/null)"

    # What a running cluster leaves: two versions of one snapshot, and a
    # delete marker over another, which is what the lifecycle rule's expiry
    # writes. Three versions and one marker, and the counts are pinned below.
    printf 'snapshot one\n' > "${WORK}/one.snap"
    printf 'snapshot two\n' > "${WORK}/two.snap"
    WROTE=true
    for step in "put-object --key snapshots/a.snap --body ${WORK}/one.snap" \
                "put-object --key snapshots/a.snap --body ${WORK}/two.snap" \
                "put-object --key snapshots/b.snap --body ${WORK}/one.snap" \
                "delete-object --key snapshots/b.snap"; do
        # shellcheck disable=SC2086  # word splitting is the point here
        if ! run_as writer aws s3api $step --bucket "$BUCKET" \
            >>"${WORK}/writer.log" 2>&1; then
            WROTE=false
        fi
    done
    if [[ "$WROTE" == true ]]; then
        ok "the bucket holds snapshots before the teardown (${BUCKET})"
    else
        bad "the bucket holds snapshots before the teardown" "$(tail -5 "${WORK}/writer.log")"
    fi
    BEFORE_COUNT="$(state_count)"

    # The scope is evaluated, not only the actions: the teardown identity is
    # refused a version listing on a bucket the pattern does not name. The
    # stand-in lets it create one, which a real teardown identity never
    # needs to.
    if run_as teardown aws s3api create-bucket --bucket unrelated-bucket \
        >"${WORK}/scope.log" 2>&1; then
        if run_as teardown aws s3api list-object-versions --bucket unrelated-bucket \
            >>"${WORK}/scope.log" 2>&1; then
            bad "the teardown policy reaches only snapshot buckets" \
                "it listed the versions in unrelated-bucket"
        elif grep -q 'AccessDenied' "${WORK}/scope.log"; then
            ok "the teardown policy reaches only snapshot buckets"
        else
            bad "the teardown policy reaches only snapshot buckets" \
                "$(tail -3 "${WORK}/scope.log")"
        fi
    else
        bad "the teardown policy reaches only snapshot buckets" \
            "could not create the unrelated bucket: $(tail -3 "${WORK}/scope.log")"
    fi

    # As the apply identity: refused at the listing.
    run_as apply "$TEARDOWN" --cloud aws --dir "$TF_DIR" --yes \
        >"${WORK}/teardown-as-apply.log" 2>&1
    rc=$?
    if [[ "$rc" != "0" ]] \
       && grep -q 'Could not list Versions' "${WORK}/teardown-as-apply.log" \
       && ! grep -q '=== terraform destroy ===' "${WORK}/teardown-as-apply.log" \
       && [[ "$(state_count)" == "$BEFORE_COUNT" ]]; then
        ok "as the apply identity, the teardown stops at the listing and destroys nothing"
    else
        bad "as the apply identity, the teardown stops at the listing and destroys nothing" \
            "rc=${rc}, ${BEFORE_COUNT} -> $(state_count) resources; $(grep -E 'ERROR|===' "${WORK}/teardown-as-apply.log" | tail -3)"
    fi

    # Lacking s3:DeleteObject: the listing succeeds and the delete is
    # refused, which S3 answers with 200 and an Errors list.
    run_as teardown-without "$TEARDOWN" --cloud aws --dir "$TF_DIR" --yes \
        >"${WORK}/teardown-as-without.log" 2>&1
    rc=$?
    if [[ "$rc" != "0" ]] \
       && grep -q 'delete-objects refused Versions' "${WORK}/teardown-as-without.log" \
       && ! grep -q '=== terraform destroy ===' "${WORK}/teardown-as-without.log" \
       && [[ "$(state_count)" == "$BEFORE_COUNT" ]]; then
        ok "without s3:DeleteObject, the teardown stops at the delete and destroys nothing"
    else
        bad "without s3:DeleteObject, the teardown stops at the delete and destroys nothing" \
            "rc=${rc}, ${BEFORE_COUNT} -> $(state_count) resources; $(grep -E 'ERROR|===' "${WORK}/teardown-as-without.log" | tail -3)"
    fi

    # With both policies: empties the bucket by the counts written, then
    # destroys everything.
    run_as teardown "$TEARDOWN" --cloud aws --dir "$TF_DIR" --yes \
        >"${WORK}/teardown-as-teardown.log" 2>&1
    rc=$?
    if [[ "$rc" == "0" ]] \
       && grep -q 'deleting 3 Versions' "${WORK}/teardown-as-teardown.log" \
       && grep -q 'deleting 1 DeleteMarkers' "${WORK}/teardown-as-teardown.log" \
       && grep -q 'Destroy completed' "${WORK}/teardown-as-teardown.log" \
       && [[ "$(state_count)" == "0" ]]; then
        ok "with the teardown policy, it empties 3 versions and 1 marker and destroys all ${BEFORE_COUNT} resources"
    else
        bad "with the teardown policy, it empties the bucket and destroys everything" \
            "rc=${rc}, $(state_count) resources left; $(grep -E 'deleting|ERROR|Error:|===' "${WORK}/teardown-as-teardown.log" | tail -6)"
    fi
elif [[ "$rc" != "99" ]]; then
    bad "the teardown case's apply succeeds" \
        "$(grep -iE 'not authorized|AccessDenied|Error:' "${WORK}/teardown-apply.log" | head -4)"
fi
stop_moto

# ---------------------------------------------------------------------------
info ""
info "=== The policy file itself ==="
# ---------------------------------------------------------------------------
# IAM's managed-policy limit is 6144 characters and excludes whitespace, so
# the committed file can stay readable. It is worth asserting because the file
# is one statement per service and growing a service is how it gets exceeded —
# at which point the policy has to be split and the instructions change.
python3 - "$POLICY" <<'PY' >"${WORK}/policy.txt" 2>&1
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
minified = len(json.dumps(doc, separators=(",", ":")))
actions = [a for s in doc["Statement"] for a in s["Action"]]
print(f"minified={minified}")
print(f"actions={len(actions)}")
print(f"unique={len(set(actions))}")
print(f"wildcards={sum(1 for a in actions if '*' in a)}")
print(f"services={len({a.split(':')[0] for a in actions})}")
PY
eval "$(sed 's/^/P_/' "${WORK}/policy.txt")" 2>/dev/null || true

if [[ "${P_minified:-99999}" -le 6144 ]]; then
    ok "it fits IAM's 6144-character managed-policy limit (${P_minified})"
else
    bad "it fits IAM's 6144-character managed-policy limit" \
        "${P_minified} characters — split it, and update docs/least-privilege.md"
fi

# A wildcard would make the suite above pass while proving much less, and is
# the easiest way for this file to quietly stop being a least-privilege one.
if [[ "${P_wildcards:-1}" == "0" ]]; then
    ok "and names every action, with no wildcard standing in for a list"
else
    bad "and names every action, with no wildcard standing in for a list" \
        "${P_wildcards} action(s) contain a *"
fi

# The refresh half of the upgrade. Nothing above evaluates these, because the
# emulator does not implement instance refresh, so the most this suite can do
# is notice one going missing. Pinned by name, all three: dropping Cancel and
# Describe would pass every bump except one started while a refresh runs.
REFRESH_MISSING=""
for action in autoscaling:StartInstanceRefresh autoscaling:CancelInstanceRefresh \
              autoscaling:DescribeInstanceRefreshes; do
    jq -e --arg a "$action" '[.Statement[].Action[]] | index($a)' "$POLICY" >/dev/null \
        || REFRESH_MISSING="${REFRESH_MISSING} ${action}"
done
if [[ -z "$REFRESH_MISSING" ]]; then
    ok "and carries the three instance-refresh actions nothing here can evaluate"
else
    bad "and carries the three instance-refresh actions nothing here can evaluate" \
        "missing:${REFRESH_MISSING} -- the bump's refresh would be refused on AWS"
fi

# Where the teardown's three actions live is a decision, and these pin it.
# The apply policy carries no S3 delete but the bucket's own -- checked by
# prefix rather than by the three names, so `s3:DeleteObjectTagging` or a
# wildcard cannot arrive unnoticed -- and the teardown policy carries the
# three and nothing else.
APPLY_S3_DELETES="$(jq -r '[.Statement[].Action[] | select(test("^s3:(Delete|ListBucketV)"))] | sort | join(" ")' "$POLICY")"
if [[ "$APPLY_S3_DELETES" == "s3:DeleteBucket" ]]; then
    ok "the apply policy can delete the bucket and nothing in it"
else
    bad "the apply policy can delete the bucket and nothing in it" \
        "it carries: ${APPLY_S3_DELETES} -- the teardown's actions belong in ${TEARDOWN_POLICY##*/}"
fi

TEARDOWN_ACTIONS="$(jq -r '[.Statement[].Action[]] | sort | join(" ")' "$TEARDOWN_POLICY")"
if [[ "$TEARDOWN_ACTIONS" == "s3:DeleteObject s3:DeleteObjectVersion s3:ListBucketVersions" ]]; then
    ok "the teardown policy carries the three actions, s3:DeleteObjectVersion included"
else
    bad "the teardown policy carries exactly the three actions" \
        "it carries: ${TEARDOWN_ACTIONS}"
fi

if [[ "${P_actions:-0}" == "${P_unique:-1}" ]]; then
    ok "and lists each action once"
else
    bad "and lists each action once" \
        "${P_actions} entries, ${P_unique} distinct"
fi

# ---------------------------------------------------------------------------
printf '\n=== Results ===\n'
# ---------------------------------------------------------------------------
printf 'passed: %d\nfailed: %d\n' "$PASS" "$FAIL"
if [[ "$FAIL" -gt 0 ]]; then
    red "FAILED"
    exit 1
fi
green "All ${PASS} assertions passed."
