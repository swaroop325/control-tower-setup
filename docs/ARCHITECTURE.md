# Architecture

A layered, idempotent AWS Control Tower landing zone. Native CloudFormation resources do the
declarative work; a small set of shell scripts handles the parts CloudFormation cannot express
(delegated administrators, OU registration, control enablement, account-level settings). No Lambda,
container or agent runs in the customer account; the scripts run locally with the operator's
credentials and only the templates are sent to CloudFormation.

## Account and OU model

```
Root
├── Security          Log Archive (CloudTrail + Config logs), Audit (security admin account)
├── Infrastructure    shared-service / network accounts (empty by default)
├── Workloads         application accounts
│   ├── Prod
│   └── UAT
└── Sandbox           experimentation
Management account    billing payer, Control Tower, Organizations; kept out of workload use
```
OU names and the set of OUs that receive policies, controls and alerts are settings
(`OU_*_NAME`, `TARGET_OU_NAMES`, `ALERT_OU_NAMES`).

## Layers

| Layer | Template / mechanism | What it creates |
|---|---|---|
| 0 Foundation | `prerequisites.yaml` | Security OU (or reuse), Log Archive + Audit accounts, the four Control Tower service roles (or reuse) |
| | `landing-zone.yaml` | `AWS::ControlTower::LandingZone` (v4 manifest): governed Regions, centralized logging, Config, security roles, Identity Center integration |
| | script | trusted access, SCP/RCP/tag/declarative policy types |
| 1 Governance | `organizational-units.yaml` | Infrastructure, Workloads (Prod, UAT), Sandbox, created only when missing |
| | script + `controls.txt` | OU registration (`AWSControlTowerBaseline`), preventive and detective controls, region deny |
| | `policies/organization-policies.yaml` | SCPs (deny root, protect org and security services, protect billing), RCP, tag policy, EC2 declarative policy |
| | `budgets.yaml` | Budget with alert thresholds, cost-anomaly subscription, optional deny-new-spend SCP |
| 3 Accounts | `scripts/new-account.sh` (+ `layer3-accounts/account.yaml`) | On demand: new OU (registered with Control Tower) and/or new account through Account Factory, then tags, hardening, membership and StackSet checks |
| 2 Baseline | script | GuardDuty and Security Hub delegated to Audit, Access Analyzer delegation |
| | `account-baseline-stackset.yaml` | Cross-account audit role per member account (service-managed StackSet) |
| | `security-account.yaml` (in Audit) | SNS topic, org event bus, alert rules, organization Access Analyzer |
| | `event-alerts.yaml` | Forwards root sign-in, IAM / security-group changes and logging-disabled events to Audit (StackSet for members, plain stack for the management account) |
| | `scripts/harden-accounts.sh` | IAM password policy, S3 account-level public-access block, EBS default encryption |

## Why some things are scripted, not templated
- **Delegated administrators** (GuardDuty, Security Hub, Access Analyzer) have no stable CloudFormation resource.
- **Controls** are enabled one at a time; Control Tower allows one operation per OU at once, so parallel
  CloudFormation resources are unsafe.
- **OU registration** is an API operation whose version depends on the landing zone version.
- **Account-level settings** (password policy, S3 public-access block, EBS default encryption) have no resources.

## Idempotence and safety rules
1. Look before acting: every step detects existing resources and skips them.
2. Never take over silently: replacing an existing delegated administrator needs an explicit
   `*_REPLACE_ADMIN=true`.
3. Own only what we created: controls are tagged `ManagedBy=control-tower-setup`, and teardown disables
   only tagged ones; OUs that exist outside our stack are never created or deleted by it.
4. Lookups tolerate pagination (`first_value`) and API key casing differences.

## Preventive vs detective

| Preventive (blocks) | Detective (reports) |
|---|---|
| SCPs, region-deny control, root-access-key and S3-TLS controls, EC2 declarative policy, optional RCP and spend-deny SCP | Config-rule controls (MFA, SSH/RDP, encryption, public S3/RDS/EBS, public IPs, versioning), GuardDuty, Security Hub, Access Analyzer, critical-event alerts, budgets, anomalies |

## Boundaries
- Management account is exempt from SCP/RCP and OU-level declarative policies.
- Identity Center users, groups and assignments are managed by the customer; Control Tower adds its
  own groups and permission sets.
- Paid hardening (Network Firewall, DNS Firewall, Inspector, Macie, Backup Vault Lock, regional WAF,
  Shield Advanced, SIEM) is intentionally excluded.

See [RUNBOOK.md](RUNBOOK.md) for operating procedures and manual follow-ups.
