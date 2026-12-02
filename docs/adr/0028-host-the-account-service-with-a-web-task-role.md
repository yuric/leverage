# 0028. Host the account service on AWS, with a web task role for images

Status: Accepted

Amended by [ADR 0031](0031-the-account-service-roles-call-the-hosting-admin-api.md)
(role scopes for the hosting admin API). The rest of this decision stands.

## Context

[ADR 0021](0021-host-the-account-service-on-aws.md) put the hosted account
service on AWS, with an ECS task role for the mail worker only. The admin
page's profile images
([ADR 0026](0026-store-profile-images-on-s3-with-active-storage.md)) need
the web task to read and write a private S3 bucket. An accepted ADR is not
rewritten, so this one states the whole current hosting decision and
supersedes ADR 0021.

## Decision

Run the existing Rails image on ECS Fargate in us-east-1. One service runs Puma
behind a host-specific HTTPS listener and one runs the outbox worker. The
worker's ECS task role sends mail with SES and nothing else. The web task has
its own task role, which can read, write and delete only the objects of the
private profile-image bucket of ADR 0026. Each release uses an immutable ECR
image digest. RDS PostgreSQL runs in two dedicated private subnets with an
isolated route table. A database security group allows connections from
account tasks; Rails connects with an application database role over
verified TLS. A separate release task prepares this role.

## Consequences

The consequences of ADR 0021 still hold: a single database instance and one
task per service, possible sign-in interruption during maintenance, 14 days
of encrypted automated backups, and the costs Leverage pays. In addition, the
IAM administrator creates the web task role before the data and service
stacks are updated, in the order
[Account operations](../../infra/accounts/README.md) gives.
