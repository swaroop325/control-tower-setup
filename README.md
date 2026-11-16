# Control Tower Landing Zone (CloudFormation + shell)

A layered, declarative AWS Control Tower landing zone built from native CloudFormation
resources and driven by one idempotent script. No standing Lambda. Anything that already
exists (organization, landing zone, accounts, OUs, controls, policies) is detected and skipped.

Design and rationale: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md). Operating procedures: [docs/RUNBOOK.md](docs/RUNBOOK.md).

## Repository layout

```
config/defaults.env        every name and tunable, with its default (no account IDs or emails)
config.env.example         copy to config.env (git-ignored) and override only what you need
layer0-foundation/         prerequisites.yaml  Security OU, Log Archive + Audit accounts, CT roles
                           landing-zone.yaml   AWS::ControlTower::LandingZone (v4 manifest)
layer1-governance/         organizational-units.yaml, budgets.yaml, controls.txt, policies/
layer2-baseline/           account-baseline-stackset.yaml, security-account.yaml,
                           event-alerts.yaml, guardduty-detector-stackset.yaml (optional)
scripts/                   deploy.sh, destroy.sh, new-account.sh (layer 3), harden-accounts.sh, lib/ (common, cfn, org, controls, stacksets)
tests/lint.sh              offline checks, also run in CI (.github/workflows/lint.yml)
Makefile                   make lint | validate | deploy | destroy | harden
docs/                      ARCHITECTURE.md, RUNBOOK.md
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
| `CREATE_OUS` | `true` | Create missing OUs; `false` uses only OUs that already exist (with `TARGET_OU_NAMES` choosing which get policies/controls) |
| `ENABLE_BUDGETS` | `false` | Budget, alert emails and cost-anomaly subscription (off unless set `true`) |
| `MONTHLY_BUDGET_USD`, `ENABLE_SPEND_DENY` | `500`, `false` | Budget limit and automatic spend-deny SCP |
| `PASSWORD_MAX_AGE_DAYS` | `90` | `0` disables password expiry |
| `HARDEN_ACCOUNTS` | `true` | Run account hardening at the end of layer 2 |
| `ENABLE_SECURITY_HUB` | `false` | Delegate Security Hub to `Audit`, enable standards and auto-enable there |
| `SECURITYHUB_REPLACE_ADMIN` | `false` | Allow replacing an existing Security Hub admin (also `GUARDDUTY_REPLACE_ADMIN`) |
| `SECURITYHUB_STANDARDS` | FSBP | Standards enabled in `Audit` (comma list; add CIS if needed) |
| `BUDGET_ALERT_*_PERCENT` | `50/80/100` | Budget alert thresholds |

Every setting is listed in `config.env.example` (generated from `config/defaults.env`, and checked by
`tests/lint.sh` so they can't drift). `make config` creates your `config.env`. Stack, OU and policy names are
settings too.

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

### Layer 3 - add an OU and/or a new account
`scripts/new-account.sh` is standalone and plan-first (`--apply` makes changes). It detects the landing zone,
Account Factory, the OU and any existing account, then runs one of three modes:

| Mode | You pass | Result |
|---|---|---|
| **A** account in an existing OU | `--ou Prod --name ... --email ...` (add `--no-create-ou` to forbid creating) | enrolls the account; the OU is registered first if needed |
| **B** from scratch | `--ou Finance --new-ou --name ... --email ...` | creates the OU under `--parent` (default `Workloads`), registers it, enrolls the account |
| **C** OU only | `--ou Finance` | creates and registers the OU, stops |

Both engines produce the same result: `--engine cli` (default) calls the APIs; `--engine stack` deploys one
CloudFormation stack per account from [layer3-accounts/account.yaml](layer3-accounts/account.yaml) in two steps
(OU + registration, wait for Account Factory, then the account). The stack retains the OU, registration and account
on delete. After enrollment the script tags the account, hardens it, checks GuardDuty / Security Hub membership
and the StackSet rollout, and can add a per-account budget.
```
make new-account ARGS="--ou Finance --new-ou --name finance-prod --email aws-finance-prod@example.com \
    --sso-email jane@example.com --sso-first Jane --sso-last Doe --env prod --owner jane --project fin \
    --cost-center cc1 --data-class internal"                                                  # plan
make new-account APPLY=1 ARGS="..."                                                            # do it
```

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

`tests/lint.sh` passes (cfn-lint, shell syntax, JSON, parameter wiring, config documentation). Layers 0, 1
and 2 have been run against a real organization: landing zone ACTIVE and IN_SYNC, OUs registered,
controls and policies applied, GuardDuty and Access Analyzer delegated to Audit. The bugs found in that
run are fixed and are listed in the [runbook](docs/RUNBOOK.md) troubleshooting table. Security Hub
delegation and the Security-OU event alerts are implemented but have not run live yet. Test any change in a
disposable organization first.

## Known limits

- Identity Center groups and permission sets come from Control Tower, not this repo.
- EBS default encryption, S3 account-level public-access block and the IAM password policy have
  no CloudFormation resource, so `harden-accounts.sh` applies them; accounts created later need a re-run.
- Account Factory defaults and AFT/CfCT customizations are out of scope.
- Security Hub is off by default. Paid hardening items are not included (Network Firewall,
  DNS Firewall, Inspector, Macie, Backup Vault Lock, regional WAF, Shield Advanced, SIEM).
