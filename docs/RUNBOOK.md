# Runbook

## First deployment (greenfield or existing organization)
1. `make config`, then fill `LOG_ARCHIVE_EMAIL`, `AUDIT_EMAIL`, `ALERT_EMAIL` and the Regions.
2. `make lint && make whoami` - confirm you are in the management account.
3. `make deploy-0` (30-60 min), then `make deploy-1`, then `make deploy-2`. Each layer is safe to re-run.

## Manual steps the scripts cannot do
| When | Step |
|---|---|
| After layer 1 | Confirm the budget subscription email sent to `ALERT_EMAIL` |
| After layer 2 | Confirm the SNS subscription email from the `security-notifications` topic (in Audit) |
| Always | Enable MFA on each account's root user and store root credentials in a vault |
| Optional | Click *Allow* on the GuardDuty "delegation policy" banner only if you use GuardDuty configuration policies |
| When ready | Delete legacy trails duplicating the org trail (`aws cloudtrail delete-trail`) once the Control Tower trail is verified |
| Identity Center | Add people to the Control Tower groups and assign permission sets to accounts |

## Adding a workload account (layer 3)
Use `scripts/new-account.sh` (see the README for modes A/B/C and `--engine cli|stack`). It is plan-first, idempotent and detects the existing setup:
- A new OU must sit under an OU in `TARGET_OU_NAMES` (default parent `Workloads`) so it inherits the SCPs,
  RCP, tag and EC2 policies and Control Tower controls; it refuses anything else with the reason.
- The OU is registered with Control Tower before the account is created (Account Factory only offers registered OUs).
- Account Factory needs an Identity Center user for the account (`--sso-email/--sso-first/--sso-last`).
- Accounts that already exist but were not created through Account Factory are not enrolled by the script;
  enrol them in the console (Control Tower > Organization), then run `make harden ACCOUNTS=<id>`. Before enrolling,
  check for IMDSv1 use, public AMI/snapshot sharing, non-TLS S3 access, and an existing Config recorder or trail.
- Account Factory provisions one account at a time; allow 10-30 minutes.

## Changing governed Regions
Edit `GOVERNED_REGIONS` (and `ALLOWED_REGIONS`), then `scripts/deploy.sh 0` updates the landing zone and
`scripts/deploy.sh 1` updates the region-deny parameters. Governing a Region adds Config recording cost.

## Changing the delegated administrator
GuardDuty and Security Hub each allow one admin per Region. Set `GUARDDUTY_REPLACE_ADMIN=true` or
`SECURITYHUB_REPLACE_ADMIN=true` for one run; the previous admin keeps its own detector or hub.

## Troubleshooting
| Symptom | Cause / fix |
|---|---|
| "IAM role AWSControlTowerCloudTrailRole does not exist or have sufficient permissions" during landing zone | The role needs the AWS **managed** policy `service-role/AWSControlTowerCloudTrailRolePolicy` attached; an inline policy of the same name is not accepted. The template and script attach it |
| `OU does not have a successful config baseline` | OU not registered; layer 1 registers it (`OU_BASELINE_VERSION=5.0` for LZ 4.x) |
| `Limit exceeded on dimensional spend monitor creation` | One service anomaly monitor per account; layer 1 reuses the existing one |
| `another account is already enabled as ... delegated administrator` | Set the matching `*_REPLACE_ADMIN=true` |
| Stack in `ROLLBACK_COMPLETE` | Cannot be updated; the next deploy deletes and recreates it |

## Teardown
`make destroy` removes layers 2 and 1. `DESTROY_LANDING_ZONE=true make destroy` also removes the landing
zone (slow). The Organization, retained accounts and the Security OU are never touched.
