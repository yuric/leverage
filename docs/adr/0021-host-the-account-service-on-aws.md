# 0021. Host the account service on AWS

Status: Accepted

## Context

[ADR 0020](0020-hosted-leverage-accounts.md) establishes a hosted account
directory separate from each Mac workspace. The directory needs a durable
database, a public HTTPS origin and a way to deliver verification and recovery
emails when the originating request has finished.

## Decision

Run the existing Rails image on ECS Fargate in us-east-1. One service runs Puma
behind a host-specific HTTPS listener and one runs the outbox worker. The
worker's ECS task role sends mail with SES. The web task role accesses profile
images as described in
[ADR 0026](0026-store-profile-images-on-s3-with-active-storage.md). Each release
uses an immutable ECR image digest. RDS PostgreSQL runs in two dedicated private
subnets with an isolated route table. A database security group allows
connections from account tasks; Rails connects with an application database
role over verified TLS. A separate release task prepares this role.

## Consequences

The first deployment uses a single database instance and one task per service.
Instance or zone maintenance can interrupt sign-in until recovery. RDS keeps
encrypted automated backups for 14 days. Restore the account directory into
an isolated instance to verify recovery. Leverage pays for database capacity,
compute, load balancing, public addresses, logging and email.
[Account operations](../../infra/accounts/README.md) lists the rollout and checks.
