# Control Tower Landing Zone (CloudFormation + shell)

A layered, declarative AWS Control Tower landing zone built from native CloudFormation
resources and driven by one idempotent script. No standing Lambda. Anything that already
exists (organization, landing zone, accounts, OUs, controls, policies) is detected and skipped.

Design and rationale: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Repository layout

```
config/defaults.env        every name and tunable, with its default (no account IDs or emails)
config.env.example         copy to config.env (git-ignored) and override only what you need
layer0-foundation/         prerequisites.yaml  Security OU, Log Archive + Audit accounts, CT roles
                           landing-zone.yaml   AWS::ControlTower::LandingZone (v4 manifest)
layer1-governance/         organizational-units.yaml, budgets.yaml, controls.txt, policies/
layer2-baseline/           account-baseline-stackset.yaml, security-account.yaml,
                           event-alerts.yaml, guardduty-detector-stackset.yaml (optional)
scripts/                   deploy.sh, destroy.sh, harden-accounts.sh, lib/ (common, cfn, org, controls, stacksets)
tests/lint.sh              offline checks, also run in CI (.github/workflows/lint.yml)
Makefile                   make lint | validate | deploy | destroy | harden
docs/                      ARCHITECTURE.md
```

## Configuration

Settings resolve in this order: command-line environment, then `config.env`, then
`config/defaults.env`. Account IDs are never stored; they are discovered from Organizations.

| Setting | Default | Purpose |
|---|---|---|
| `HOME_REGION` | CLI default region | Landing zone home Region |
| `GOVERNED_REGIONS` | `HOME_REGION` | Regions Control Tower governs (cost scales with count) |
| `ALLOWED_REGIONS` | governed + `us-east-1` | Region-deny control allow-list |
| `LOG_ARCHIVE_EMAIL`, `AUDIT_EMAIL` | none (required for layer 0) | New, never-used root emails |
| `ALERT_EMAIL` | none | Budget + security alert recipient |
| `ENABLE_ACCESS_MANAGEMENT` | `true` | Integrate with IAM Identity Center |
| `MONTHLY_BUDGET_USD`, `ENABLE_SPEND_DENY` | `500`, `false` | Budget and automatic spend-deny SCP |
| `PASSWORD_MAX_AGE_DAYS` | `90` | `0` disables password expiry |
| `HARDEN_ACCOUNTS` | `true` | Run account hardening at the end of layer 2 |

Stack, OU and policy names are settings too (see `config/defaults.env`).

## Usage

```
make lint                          # offline checks
make validate                      # templates against the CloudFormation API
make deploy-0                      # or: scripts/deploy.sh 0   (landing zone, 30-60 min)
make deploy-1 / deploy-2           # governance / baseline
make deploy                        # all layers
make harden ACCOUNTS="1234..."     # harden specific (e.g. existing workload) accounts
make destroy                       # layers 2 -> 1; DESTROY_LANDING_ZONE=true also removes layer 0
```

Layers: **0** foundation (accounts, roles, landing zone, trusted access) -> **1** governance
(OUs, controls, SCP/RCP/tag/EC2 policies, budgets) -> **2** baseline (GuardDuty org-wide,
StackSets, Audit-account alerting, account hardening). The scripts run locally with your
credentials; only the templates are sent to CloudFormation.

## Preventive vs detective

| Type | What enforces it |
|---|---|
| Preventive (blocks the action) | SCPs (deny root, protect org membership + GuardDuty/Security Hub, protect billing), region-deny, root-access-key and S3-TLS controls, EC2 declarative policy (IMDSv2 only, no serial console, no public AMIs/snapshots); optional RCP and spend-deny SCP |
| Detective (reports after the fact) | Control Tower detective controls (MFA, SSH/RDP, encryption, public S3/RDS/EBS, public IPs, versioning), GuardDuty, Config, Access Analyzer, critical-event alerts, budgets, cost anomalies |
| Account-level settings | `scripts/harden-accounts.sh`: password policy, S3 Block Public Access, EBS default encryption |

### Adding an existing workload account
Enrol it in Control Tower under one of the target OUs (Workloads / Sandbox / Infrastructure),
then `make harden ACCOUNTS=<id>`. OU-level policies, controls and StackSets apply automatically.
Check first that nothing relies on IMDSv1, public AMI/snapshot sharing, or non-TLS S3 access
(`ENFORCE_EC2_DECLARATIVE=false` skips the EC2 policy).

## Teardown

`make destroy` removes layers 2 and 1. Not removed: the Organization, retained accounts
(Log Archive, Audit), the Security OU, OUs that still contain accounts. Controls are removed
only if this repo enabled them (tagged `ManagedBy=control-tower-setup`).

## Validation status

`cfn-lint` and `validate-template` pass on every template, and `tests/lint.sh` passes. The
deploy/destroy scripts have not been run against a live organization; test in a disposable
Organization first.

## Known limits

- Identity Center groups and permission sets come from Control Tower, not this repo.
- EBS default encryption, S3 account-level public-access block and the IAM password policy have
  no CloudFormation resource, so `harden-accounts.sh` applies them; accounts created later need a re-run.
- Account Factory defaults and AFT/CfCT customizations are out of scope.
- Security Hub is off by default. Paid hardening items are not included (Network Firewall,
  DNS Firewall, Inspector, Macie, Backup Vault Lock, regional WAF, Shield Advanced, SIEM).
