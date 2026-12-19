#!/usr/bin/env python3
#
# setup_identity.py — create the narrow IAM identities the suite applies as
#
# Usage:
#   setup_identity.py <endpoint> <policy.json> [--without ACTION]
#                     [--teardown <teardown.json> [--teardown-without ACTION]]
#
# The first line of stdout is `<access_key_id> <secret_access_key>` for the
# apply identity, so the caller can read it with `read`. With --teardown,
# further lines follow as `<name> <access_key_id> <secret_access_key>`.
# Everything else goes to stderr.
#
# WHAT THIS DOES
#
# Creates an IAM user whose only permission is the policy file, mints an
# access key for it, and then switches the emulator's authorization on. moto
# lets the first N actions through unauthenticated so that setup like this
# can happen; POSTing 0 to /moto-api/reset-auth ends that. Every identity a
# case needs is created here, before that, because nothing can create one
# after.
#
# --without removes one action, which is how the suite checks that its own
# positive result means anything.
#
# --teardown adds three more users to the same emulator:
#
#   teardown          the apply policy plus the teardown policy, with the
#                     teardown statements copied verbatim -- Resource
#                     included, so the bucket scoping is evaluated too
#   teardown-without  the same, minus --teardown-without ACTION, if given
#   writer            s3:PutObject and s3:DeleteObject, standing in for the
#                     Vault node that writes snapshots and the lifecycle
#                     rule that leaves delete markers. Not under test.
#
# WHY S3 GETS A STAND-IN, AND WHY IT IS NOT s3:*
#
# moto names S3 actions from botocore OPERATION names rather than IAM action
# names. A bucket HEAD is checked as `s3:HeadBucket`, which IAM does not have
# at all, and the bucket sub-resources do not line up either. Handing the
# emulator the real S3 statement would fail on names that are correct.
#
# So the apply policy's S3 statement is excluded from what this run proves,
# explicitly and in one place, rather than by writing emulator names into a
# policy meant for AWS. The S3 half of that file is derived from the recorded
# requests and is NOT verified here; docs/least-privilege.md says so.
#
# The stand-in used to be `s3:*`, which also granted the three actions the
# teardown policy exists to carry, so no case could tell an identity holding
# the teardown policy from one without it. S3_STANDIN below is `s3:*` with
# those three carved out. It is the three that moto DOES name as IAM does
# -- a version listing is checked as s3:ListBucketVersions and a batch delete
# as s3:DeleteObject -- which is why they, unlike the rest of S3, can be
# evaluated here at all. The carve-out is asserted rather than trusted: a
# pattern added later that matched one of them would make the teardown cases
# pass while proving nothing.
import json
import re
import sys

import boto3
import requests

TEARDOWN_ACTIONS = ("s3:ListBucketVersions", "s3:DeleteObject",
                    "s3:DeleteObjectVersion")

# Every S3 request the apply, the bump and the destroy make, by the names
# moto checks them under, and none of the three above.
S3_STANDIN = [
    "s3:Create*", "s3:Get*", "s3:Head*", "s3:Put*",
    "s3:DeleteBucket*", "s3:DeletePublicAccessBlock",
    "s3:ListAllMyBuckets", "s3:ListBucket", "s3:ListBucketMultipartUploads",
    "s3:ListMultipartUploadParts",
]


def matches(pattern, action):
    # The same translation moto's evaluator makes.
    return re.match("^" + pattern.replace("*", ".*") + "$", action) is not None


for pattern in S3_STANDIN:
    for action in TEARDOWN_ACTIONS:
        if matches(pattern, action):
            sys.exit(f"the S3 stand-in {pattern} grants {action}, so the "
                     "teardown cases would prove nothing")


def take(flag):
    if flag not in args:
        return None
    i = args.index(flag)
    value = args[i + 1]
    del args[i:i + 2]
    return value


args = sys.argv[1:]
without = take("--without")
teardown_path = take("--teardown")
teardown_without = take("--teardown-without")
endpoint, policy_path = args[:2]

doc = json.loads(open(policy_path, encoding="utf-8").read())
actions = sorted({a for s in doc["Statement"] for a in s["Action"]})
if without:
    if without not in actions:
        sys.exit(f"{without} is not in {policy_path}, so removing it proves nothing")
    actions.remove(without)
    print(f"removed {without}", file=sys.stderr)

# Not in the shipped policy. See WHY S3 GETS A STAND-IN above.
actions = [a for a in actions if not a.startswith("s3:")] + S3_STANDIN
apply_statement = {"Effect": "Allow", "Action": actions, "Resource": "*"}

iam = boto3.client("iam", endpoint_url=endpoint, region_name="us-east-1",
                   aws_access_key_id="setup", aws_secret_access_key="setup")


def make_user(name, statements):
    iam.create_user(UserName=name)
    iam.put_user_policy(
        UserName=name, PolicyName=f"{name}-policy",
        PolicyDocument=json.dumps({"Version": "2012-10-17",
                                   "Statement": statements}))
    return iam.create_access_key(UserName=name)["AccessKey"]


lines = []
key = make_user("terraform-apply", [apply_statement])
lines.append(f"{key['AccessKeyId']} {key['SecretAccessKey']}")

if teardown_path:
    teardown = json.loads(open(teardown_path, encoding="utf-8").read())
    statements = teardown["Statement"]
    key = make_user("terraform-teardown", [apply_statement] + statements)
    lines.append(f"teardown {key['AccessKeyId']} {key['SecretAccessKey']}")

    if teardown_without:
        named = [a for s in statements for a in s["Action"]]
        if teardown_without not in named:
            sys.exit(f"{teardown_without} is not in {teardown_path}, "
                     "so removing it proves nothing")
        narrowed = [dict(s, Action=[a for a in s["Action"] if a != teardown_without])
                    for s in statements]
        narrowed = [s for s in narrowed if s["Action"]]
        key = make_user("terraform-teardown-without", [apply_statement] + narrowed)
        lines.append(f"teardown-without {key['AccessKeyId']} {key['SecretAccessKey']}")
        print(f"teardown-without lacks {teardown_without}", file=sys.stderr)

    key = make_user("snapshot-writer", [{
        "Effect": "Allow", "Action": ["s3:PutObject", "s3:DeleteObject"],
        "Resource": "*"}])
    lines.append(f"writer {key['AccessKeyId']} {key['SecretAccessKey']}")

r = requests.post(f"{endpoint}/moto-api/reset-auth", data=b"0", timeout=10)
r.raise_for_status()
print(f"authorization is on; {len(actions)} actions allowed to the apply identity",
      file=sys.stderr)

print("\n".join(lines))
