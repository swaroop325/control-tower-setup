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
| Workload stack (CloudFront/WAF/R53/ALB/EC2/RDS) | Plain CFN template per workload account | Yes |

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

### Layer 3 — Workload (`layer3-workload/`)
- `application-stack.yaml` — the step-5 application: CloudFront + AWS WAF in
  front of Route 53, an Application Load Balancer, an EC2 Auto Scaling group in
  private subnets, and a Multi-AZ Amazon RDS instance. Parameterized for
  VPC/subnets/domain/instance sizing so it can be deployed per workload account
  or published as a Service Catalog product.

---

## 5. Toggles (parameters)

| Toggle | Default | Effect |
| --- | --- | --- |
| `CreateLandingZone` | `false` | Create the Control Tower landing zone, or assume it exists |
| `CreateOrganizationalUnits` | `false` | Create OUs, or reference existing ones |
| per-control enable flags | varies | Enable/disable individual guardrails |
| `GuardDutyRegions` | home Region | Regions to create GuardDuty detectors in |
| workload feature flags (WAF, Multi-AZ, CloudFront) | `true` | Toggle app-stack features |

---

## 6. Deploy order

1. **(One-time, manual)** Accept the AWS Organizations invite from the partner
   org, if applicable (diagram step 1).
2. **(Optional)** Create the Control Tower landing zone — console, or
   `AWS::ControlTower::LandingZone`. Skip if Control Tower already exists.
3. **Layer 1** — deploy OUs (if needed), then guardrails and policies.
4. **(One-time, manual)** Delegate security services to the Security account
   (see section 7). This has no native CFN resource.
5. **Layer 2** — deploy the account-baseline StackSet, security-account stack,
   and GuardDuty detector StackSet.
6. **Layer 3** — deploy the workload application stack into each workload
   account (directly, via StackSet, or as a Service Catalog product).

---

## 7. One-time manual steps (no native CloudFormation resource)

These are AWS gaps, not design choices. They are one-time, org-level actions and
do **not** require a standing Lambda:

1. **Organization invite/handshake** (diagram step 1) — accept the partner org
   invitation. Console or `aws organizations accept-handshake`.

2. **Security-service org delegated-administrator** to the Security/Audit
   account. There is no native CFN resource for these delegations. Run once from
   the management account, for example:
   ```
   aws guardduty enable-organization-admin-account --admin-account-id <SECURITY_ACCT_ID>
   aws securityhub enable-organization-admin-account --admin-account-id <SECURITY_ACCT_ID>
   aws macie2 enable-organization-admin-account --admin-account-id <SECURITY_ACCT_ID>
   aws detective enable-organization-admin-account --account-id <SECURITY_ACCT_ID>
   aws inspector2 enable-delegated-admin-account --delegated-admin-account-id <SECURITY_ACCT_ID>
   aws fms associate-admin-account --admin-account <SECURITY_ACCT_ID>
   ```
   Note: Security Hub also has the native `AWS::SecurityHub::DelegatedAdmin`
   resource, so that one delegation can optionally be done declaratively instead
   of via the CLI.

   After delegation, the per-account GuardDuty **detectors** are managed
   declaratively by the Layer 2 StackSet.

---

## 8. Why not a standing Lambda

Earlier sample solutions (e.g. the SAM-based org-setup sample) wrap the
delegation API calls in a Lambda custom resource. That works, but it is
imperative: CloudFormation does not track the delegations as resources, so there
is no drift detection and deleting the stack does not undo them. For a
declarative-first design we instead do those few calls once, out of band, and
keep everything else as native, drift-tracked CloudFormation.

---

## 9. Prerequisites

- An AWS Organization with all features enabled.
- AWS Control Tower landing zone (or use the optional creation step).
- AWS CLI v2 configured for the management account (and a deployment role if you
  deploy cross-account).
- cfn-lint (optional) for local template validation.
