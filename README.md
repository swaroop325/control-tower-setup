# Control Tower Landing Zone (CloudFormation + one script)

A layered, declarative AWS Control Tower landing zone built from native
CloudFormation resources, driven end to end by `scripts/deploy.sh`. No standing
Lambda. Every step is idempotent: anything that already exists (organization,
landing zone, accounts, OUs, controls, policies) is detected and skipped.

See [ARCHITECTURE.md](ARCHITECTURE.md) for the design and rationale.

## Layout

```
layer0-foundation/   prerequisites.yaml (Security OU, Log Archive + Audit accounts, CT roles)
                     landing-zone.yaml  (AWS::ControlTower::LandingZone, v4 manifest)
layer1-governance/   organizational-units.yaml  Infrastructure / Sandbox / Workloads(Prod, UAT)
                     controls.txt               Control Tower controls enabled on every target OU
                     budgets.yaml               50/80/100% alerts + optional deny-new-spend SCP
                     policies/                  SCPs, RCP, tag policy
layer2-baseline/     account-baseline-stackset.yaml  per-account audit role (service-managed StackSet)
                     security-account.yaml           Audit account: SNS + EventBridge alerting
                     guardduty-detector-stackset.yaml  optional; GuardDuty is org-wide via the script
scripts/             deploy.sh, destroy.sh, harden-accounts.sh, lib.sh
```

## Prerequisites

- AWS CLI v2 with credentials for the **management account** .
- `cp config.env.example config.env` and set at least `ALERT_EMAIL`, plus
  `LOG_ARCHIVE_EMAIL` / `AUDIT_EMAIL` (new, never-used addresses) when the accounts don't exist yet.
- If the account is not in an Organization, also set `CREATE_ORG=true` (creating one is hard to undo).

## Deploy

```
scripts/deploy.sh          # layers 0, 1, 2
scripts/deploy.sh 1        # any single layer; re-running is safe
```

What it automates (no console steps): organization check, trusted access and policy
types, Log Archive/Audit accounts, Control Tower roles, the landing zone (30-60 min),
OUs, 14 controls + region deny on each target OU, SCP/RCP/tag policies, budgets,
GuardDuty delegated admin + org-wide auto-enable, the account baseline StackSet,
and alerting inside the Audit account (assumed via `AWSControlTowerExecution`).
Optional: `ENABLE_SECURITY_HUB=true`, `ENABLE_SPEND_DENY=true`, `ATTACH_RCP=true`.

## Preventive vs detective

| Type | What enforces it |
|---|---|
| Preventive (blocks the action) | SCPs (deny root, protect org membership + GuardDuty/Security Hub, protect billing), region-deny control, root-access-key and S3-TLS controls, EC2 declarative policy (IMDSv2 only, no serial console, no public AMIs/snapshots), optional RCP and spend-deny SCP |
| Detective (reports after the fact) | 16 Control Tower controls (MFA, SSH/RDP, encryption, public S3/RDS/EBS, public IPs, versioning), GuardDuty, Config, Access Analyzer, critical-event alerts, budgets and cost anomalies |
| Account-level settings | `scripts/harden-accounts.sh`: password policy, S3 Block Public Access, EBS default encryption |

### Adding an existing workload account
Move or invite it into the organization, enrol it in Control Tower under one of the target
OUs (Workloads/Sandbox/Infrastructure), then run `scripts/harden-accounts.sh <account-id>`.
OU-level SCPs, controls, the declarative policy and the StackSets then apply automatically.
Check first that nothing in the account relies on IMDSv1, public AMI/snapshot sharing, or
non-TLS S3 access. Set `ENFORCE_EC2_DECLARATIVE=false` to skip the EC2 policy.

## Teardown

```
scripts/destroy.sh                         # layers 2 -> 1; keeps the landing zone
DESTROY_LANDING_ZONE=true scripts/destroy.sh --yes
```

Not removed: the Organization, the retained Log Archive/Audit accounts and Security
OU, and OUs that still contain accounts.
Controls are removed only if this repo enabled them (tagged `ManagedBy`).

## Validation

`cfn-lint` passes on all templates and every template passes
`aws cloudformation validate-template`. The deploy/destroy scripts have not been run
against a live organization yet, so test in a disposable Organization first.

## Known limits

- Identity Center groups and permission sets are created by Control Tower
  (`accessManagement`); this repo adds none.
- EBS default encryption, S3 account public-access block and IAM password policy have no
  CloudFormation resource; they are covered by detective controls, not enforced.
- Account Factory defaults and AFT/CfCT customizations are out of scope.
- Security Hub is off by default (no audit requirement).
- Paid hardening items are deliberately not included (Network Firewall, DNS Firewall, Inspector, Macie,
  regional WAF, Shield Advanced, SIEM).
