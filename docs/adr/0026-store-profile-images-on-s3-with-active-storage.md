# 0026. Store profile images on S3 with Active Storage

Status: Accepted

## Context

The [admin page](../PRD.md#admin-page) needs private profile images. The
web tasks of [ADR 0021](0021-host-the-account-service-on-aws.md) can be
replaced during a release, so their local disks cannot hold the images.

## Decision

Active Storage keeps image metadata and attachments in PostgreSQL. Its S3
service stores the objects in the account service's AWS account, in a
private, encrypted bucket in the protected data stack. The web task has a
dedicated role that can read, write and delete only objects in that
bucket. This updates ADR 0021’s decision about ECS task roles. The mail
worker retains its SES role.

The account service disables Active Storage's routes and serves the
original image only through the browser-admin route. It stores each new
object before changing the profile, so an upload failure preserves the
previous attachment. Active Job runs the purge inline after the database
commit. The service serves original images and generates no variants, so
it can purge without listing the bucket.

## Alternatives considered

A file on a web task's disk would disappear when the task was replaced.
Putting image bytes in PostgreSQL would grow its backups with binary data.
Direct S3 URLs would expose a second path to images outside admin access.

## Consequences

The data stack retains the bucket on stack deletion or replacement.
The bucket has no object versions, so a purge removes the stored file.
The database backup contains attachment metadata. It does not contain
the S3 objects. Local development and tests store files on disk.
