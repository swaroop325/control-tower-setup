# Control Tower Landing Zone (CloudFormation, no-Lambda-first)

A layered, declarative AWS Control Tower landing zone built from native
CloudFormation resources. It provisions org governance (OUs + guardrails),
per-account baselines via service-managed StackSets, and a highly available
workload application stack — without a standing Lambda.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the full design, diagram walkthrough,
and rationale.

## Repository layout

```
control-tower-setup/
├── ARCHITECTURE.md                       # full design + diagram mapping
├── README.md                             # this file
├── layer1-governance/
│   ├── organizational-units.yaml         # Core/Prod/UAT OUs (optional)
│   ├── guardrails.yaml                    # AWS::ControlTower::EnabledControl
│   └── policies/
│       ├── scp-deny-root.json            # sample SCP
│       ├── rcp-enforce-org.json          # sample RCP
│       └── organization-policies.yaml    # AWS::Organizations::Policy + attach
├── layer2-baseline/
│   ├── account-baseline-stackset.yaml    # service-managed StackSet (OU-targeted)
│   ├── security-account.yaml             # cross-account roles + SNS
│   └── guardduty-detector-stackset.yaml  # GuardDuty detector per Region/account
└── layer3-workload/
    └── application-stack.yaml            # CloudFront+WAF+R53+ALB+EC2+Multi-AZ RDS
```

## Prerequisites

- AWS Organization with all features enabled.
- AWS Control Tower landing zone (or create it as the optional first step).
- AWS CLI v2 configured for the **management account**.
- (Optional) `cfn-lint` for local validation.

> AWS CLI and cfn-lint are installed; configure management-account credentials
> before deploying.

## Quick start (deploy order)

1. **(Manual, one-time)** Accept the AWS Organizations invite, if applicable.
2. **(Optional)** Create the Control Tower landing zone (console or
   `AWS::ControlTower::LandingZone`). Skip if Control Tower already exists.
3. **Layer 1 — governance**
   ```
   aws cloudformation deploy --template-file layer1-governance/organizational-units.yaml \
     --stack-name ct-ous --capabilities CAPABILITY_NAMED_IAM
   aws cloudformation deploy --template-file layer1-governance/guardrails.yaml \
     --stack-name ct-guardrails
   aws cloudformation deploy --template-file layer1-governance/policies/organization-policies.yaml \
     --stack-name ct-org-policies
   ```
4. **(Manual, one-time)** Delegate security services to the Security account
   (see ARCHITECTURE.md section 7 — no native CFN resource for most of these).
5. **Layer 2 — baselines**
   ```
   aws cloudformation deploy --template-file layer2-baseline/account-baseline-stackset.yaml \
     --stack-name ct-account-baseline --capabilities CAPABILITY_NAMED_IAM
   aws cloudformation deploy --template-file layer2-baseline/security-account.yaml \
     --stack-name ct-security-account --capabilities CAPABILITY_NAMED_IAM
   aws cloudformation deploy --template-file layer2-baseline/guardduty-detector-stackset.yaml \
     --stack-name ct-guardduty-detectors
   ```
6. **Layer 3 — workload** (per workload account)
   ```
   aws cloudformation deploy --template-file layer3-workload/application-stack.yaml \
     --stack-name app-prod --capabilities CAPABILITY_NAMED_IAM \
     --parameter-overrides VpcId=vpc-xxxx ...
   ```

## Teardown

Scripts: `scripts/deploy.sh [1|2|3|all]` (reads params from env vars, see header)
and `scripts/destroy.sh [--yes]`.

Delete in reverse order: layer 3 -> layer 2 -> layer 1 (`destroy.sh` does this).

```
scripts/destroy.sh
```

Things the script does not handle:
- **OUs with accounts:** the `ct-ous` stack fails to delete while an OU still
  contains accounts or child OUs. Move or close the accounts first.
- **RDS snapshot:** the DB uses `DeletionPolicy: Snapshot`, so a final snapshot
  remains and keeps billing. Delete it with `aws rds delete-db-snapshot`.
- **Security-service delegations** (ARCHITECTURE.md section 7) are manual to undo.
- **Control Tower landing zone** itself is not removed.
- StackSet deletion removes instances in every member account and can be slow.
- CloudFront and ALB deletions take several minutes.

## Validation

Templates were authored and manually reviewed for structure (single Conditions
block, resolvable condition/intrinsic references, valid resource properties).
Automated linting was not run here because cfn-lint / Python are not installed
on this machine. Once installed, validate with:

```
pip install cfn-lint
cfn-lint layer1-governance/**/*.yaml layer2-baseline/*.yaml layer3-workload/*.yaml
```

Or validate a single template against the CloudFormation service:

```
aws cloudformation validate-template --template-body file://layer3-workload/application-stack.yaml
```

## Notes

- **No standing Lambda.** Every resource is native CloudFormation. The only
  imperative actions are the one-time security-service delegations, done via CLI
  (see ARCHITECTURE.md section 7).
- **StackSets are service-managed and OU-targeted**, so new accounts landing in
  an OU inherit the baseline automatically.
- All optional pieces are controlled by template parameters/toggles.
