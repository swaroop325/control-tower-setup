# Control Tower Landing Zone — Architecture

This document describes a layered, **declarative-first** (no standing Lambda)
AWS Control Tower landing zone that matches the target multi-account
architecture: a management account running the governance tooling, a Core OU
with shared/log-archive/security accounts, and Prod/UAT OUs holding per-customer
workload accounts, each running a highly available web application.

The design is split into three composable layers plus a small set of documented
one-time manual actions for the handful of operations AWS does not expose as
native CloudFormation resources.

---

## 1. Design goals

- **Declarative-first / no Lambda.** Everything that can be a native
  CloudFormation resource is one. We do not run a standing Lambda for setup.
- **Toggle-driven.** Optional pieces (landing-zone creation, individual
  guardrails, workload features) are controlled by parameters so one codebase
  serves "already have Control Tower" and "greenfield" cases.
- **OU-targeted and auto-propagating.** Baselines deploy via service-managed
  StackSets targeting OUs, so new accounts that land in an OU inherit the
  baseline automatically.
- **Honest about gaps.** The two or three operations with no native CFN
  resource are called out explicitly and handled as one-time steps, not hidden
  behind undocumented glue.

---

## 2. Diagram walkthrough

The reference architecture has five numbered stages:

1. **Org onboarding** — the partner-owned organization invites the
   customer-owned management account (AWS Organizations invite/handshake).
2. **Management account tooling** — Amazon S3, AWS CodePipeline, AWS
   Organizations, IAM Identity Center (SSO), AWS Service Catalog, AWS Systems
   Manager Parameter Store, and the account baseline live here.
3. **OU structure** — a Core OU, a Prod OU, and a UAT OU.
4. **Core and workload accounts** —
   - Shared Services account (central VPC/networking),
   - Log Archive account (aggregated CloudTrail + AWS Config logs),
   - Security account (cross-account roles, Amazon GuardDuty, Amazon SNS),
   - per-customer **Prod** and **UAT** workload accounts (EC2, RDS, ALB).
5. **Workload account (expanded)** — a client reaches CloudFront + AWS WAF, then
   Route 53, then an Application Load Balancer, then the app in private subnets,
   backed by Amazon RDS with Multi-AZ synchronous replication.

---

## 3. Layer mapping

| Diagram element | How it is built | Native / declarative? |
| --- | --- | --- |
| Org, management account, OUs (Core/Prod/UAT) | Control Tower landing zone + `AWS::Organizations::OrganizationalUnit` | Yes |
| IAM Identity Center (SSO) | Control Tower enables it; assignments via `AWS::SSO::Assignment` | Mostly |
| CodePipeline orchestration | Native `AWS::CodePipeline::Pipeline` (or CfCT's provided pipeline) | Yes |
| Account baseline (every account) | Service-managed **StackSet**, OU-targeted (IAM roles, VPC, Config) | Yes |
| Log Archive aggregation | Provided natively by Control Tower (CloudTrail/Config → Log Archive) | Yes |
| Security account roles + SNS | StackSet targeted at the Security account | Yes |
| Control guardrails on OUs | `AWS::ControlTower::EnabledControl` | Yes (no Lambda) |
| GuardDuty **detector** per account/Region | `AWS::GuardDuty::Detector` in a StackSet | Yes |
| GuardDuty **org delegated-admin** to Security account | `guardduty:EnableOrganizationAdminAccount` | **No native resource** |

---

## 4. The three layers

### Layer 1 — Governance (`layer1-governance/`)
- `organizational-units.yaml` — creates the Core/Prod/UAT OU structure (and
  nested OUs) via `AWS::Organizations::OrganizationalUnit`. Skippable if the OUs
  already exist in Control Tower.
- `guardrails.yaml` — enables Control Tower controls on target OUs via
  `AWS::ControlTower::EnabledControl`. The set of controls and their OU targets
  is parameterized so you add/remove controls by editing a list, not code.
- `policies/` — sample SCP and RCP JSON plus `AWS::Organizations::Policy`
  resources and attachments for preventive guardrails you author yourself.

### Layer 2 — Baselines (`layer2-baseline/`)
- `account-baseline-stackset.yaml` — a **service-managed StackSet** targeting
  OUs. Deploys the per-account baseline (execution/cross-account IAM roles, a
  baseline VPC, AWS Config settings). Auto-deploys to new accounts in the OU.
- `security-account.yaml` — resources for the Security account: cross-account
  read/audit roles and an SNS topic for security notifications.
- `guardduty-detector-stackset.yaml` — a StackSet that creates an
  `AWS::GuardDuty::Detector` across the chosen Regions in member accounts.

> The sample workload layer (`layer3-workload/`) was removed. Workload accounts are
> created by Account Factory / enrollment and inherit everything from the OU.

---

## 5. Toggles (parameters)

| Toggle | Default | Effect |
| --- | --- | --- |
| `CreateLandingZone` | `false` | Create the Control Tower landing zone, or assume it exists |
| `CreateOrganizationalUnits` | `false` | Create OUs, or reference existing ones |
| per-control enable flags | varies | Enable/disable individual guardrails |
| `GuardDutyRegions` | home Region | Regions to create GuardDuty detectors in |

---

## 6. Deploy order

Superseded by the [README](../README.md): `scripts/deploy.sh` runs layers 0 (foundation and landing zone),
1 (governance) and 2 (baseline) in order, skipping anything that already exists.
