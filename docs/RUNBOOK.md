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

## Adding a workload account
Create or enrol the account under `Workloads` (or `Prod`/`UAT`) with Account Factory. OU controls,
policies, the baseline StackSet and event alerts then apply automatically. Run
`make harden ACCOUNTS=<id>` to apply the account-level settings. Before enrolling an existing account,
check it for IMDSv1 use, public AMI/snapshot sharing and non-TLS S3 access, which the policies block, and
for an existing Config recorder or CloudTrail trail that must be removed or adjusted.

## Changing governed Regions
Edit `GOVERNED_REGIONS` (and `ALLOWED_REGIONS`), then `scripts/deploy.sh 0` updates the landing zone and
`scripts/deploy.sh 1` updates the region-deny parameters. Governing a Region adds Config recording cost.

## Changing the delegated administrator
GuardDuty and Security Hub each allow one admin per Region. Set `GUARDDUTY_REPLACE_ADMIN=true` or
`SECURITYHUB_REPLACE_ADMIN=true` for one run; the previous admin keeps its own detector or hub.

## Troubleshooting
| Symptom | Cause / fix |
|---|---|
| `InvalidCloudWatchLogsLogGroupArnException` during landing zone | Old `AWSControlTowerCloudTrailRolePolicy` only allows `.../CloudTrailLogs`; the script widens it to `CloudTrailLogs*` |
| `OU does not have a successful config baseline` | OU not registered; layer 1 registers it (`OU_BASELINE_VERSION=5.0` for LZ 4.x) |
| `Limit exceeded on dimensional spend monitor creation` | One service anomaly monitor per account; layer 1 reuses the existing one |
| `another account is already enabled as ... delegated administrator` | Set the matching `*_REPLACE_ADMIN=true` |
| Stack in `ROLLBACK_COMPLETE` | Cannot be updated; the next deploy deletes and recreates it |

## Teardown
`make destroy` removes layers 2 and 1. `DESTROY_LANDING_ZONE=true make destroy` also removes the landing
zone (slow). The Organization, retained accounts and the Security OU are never touched.
