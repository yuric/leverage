# 0056. Route accounts through an HTTP API

Status: Accepted

## Context

The public load balancer and its two public IPv4 addresses continue to bill
when the accounts service scales to zero. The owner wants to remove that
fixed cost while preserving browser sessions, Mac sign-in and signed Stripe
deliveries. The account service and its public hostname remain the same.

## Decision

Amend the host-specific HTTPS listener in
[ADR 0028](0028-host-the-account-service-with-a-web-task-role.md). Use
CloudFront for HTTPS, redirects and viewer IP attribution. Send all
methods without caching to a regional API Gateway HTTP API. A VPC link
reaches the web task through a private AWS Cloud Map SRV registration.

API Gateway reserves the forwarding headers Rails needs. An unprivileged
nginx container in the web task accepts traffic on a dedicated port from
the VPC link, verifies a CloudFront origin header and forwards to Puma
over loopback. The adapter supplies the public host, HTTPS scheme and
the viewer address from the CloudFront function. Keep client credentials
and signed request bodies unchanged. Suppress request logging at the
adapter. The application, worker, database and public interface are
unchanged. The [runbook](../../infra/accounts/README.md#gateway-rollout)
describes the monitored overlap, rollback and removal order.

## Alternatives considered

Keeping the load balancer would retain the fixed cost. Sending gateway
traffic directly to Puma would give Rails a different proxy contract.
Moving the application to functions would change how the web service runs.

## Consequences

The HTTP API allows 30 seconds per integration, 10 MB per payload and
10,240 bytes for the request line and headers combined. CloudFront redirects
GET and HEAD with 301. HTTP/1.1 writes receive a method-preserving 307.
The adapter shares task capacity with the app and must be healthy before
the new route serves it. The external health check and generated origin
secret have ongoing costs. Access to CloudFront distribution configuration
must be limited because the origin header is visible there. Continue to
use the same verified web image throughout the network migration.
