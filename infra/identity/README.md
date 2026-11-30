# Leverage account directory

The website and Mac use separate public clients of one Cognito user pool.
Keep the pool and client IDs across site deploys, app releases and rollbacks.

## Choose the directory and sender

Confirm the AWS account and Region with the release owner. Use the production
Leverage directory if one already exists. List pools with
`aws cognito-idp list-user-pools --max-results 60 --profile bot-profile --region "$region"`.
An access error leaves the inventory unknown. For an existing pool, keep its
issuer and review its self-registration, verified email, recovery and delivery
settings against [directory.yaml](directory.yaml). Inventory its clients with
`aws cognito-idp list-user-pool-clients --user-pool-id "$pool_id" --profile bot-profile --region "$region"`.
Managed login requires the Essentials or Plus plan and domain version 2.
A branding-version change affects all clients on that domain, so coordinate
any upgrade with its owner and test each existing sign-in. Apply changes in
the owning stack and go directly to the clients step.
[AWS managed login branding](https://docs.aws.amazon.com/cognito/latest/developerguide/managed-login-branding.html).

For a new directory, choose an available Cognito domain prefix. The default
sender supports a small first-user trial. Cognito limits its default delivery
to 50 emails per account per day, including verification, resend and recovery.
For higher volume, supply both `SesIdentityArn` and `FromAddress` to the
directory stack. The SES identity must cover the address and be in a Region
supported by the pool. The sending Region needs SES production access and
sending enabled. Cognito may need to create its email service-linked role.
Test signup, resend and recovery with an ordinary external inbox using the
chosen sender. [Cognito email delivery](https://docs.aws.amazon.com/cognito/latest/developerguide/user-pool-email.html)
and [quotas](https://docs.aws.amazon.com/cognito/latest/developerguide/quotas.html).

## Provision the stacks

Run these commands from this directory with the confirmed `region` and chosen
`prefix`. Create the directory stack only for a new production pool.

```sh
aws cloudformation create-stack --profile bot-profile --region "$region" \
  --stack-name leverage-production-directory --template-body file://directory.yaml \
  --parameters "ParameterKey=DomainPrefix,ParameterValue=$prefix" \
  --enable-termination-protection --stack-policy-body file://stack-policy.json
aws cloudformation wait stack-create-complete --profile bot-profile --region "$region" \
  --stack-name leverage-production-directory
aws cloudformation describe-stacks --profile bot-profile --region "$region" \
  --stack-name leverage-production-directory --query 'Stacks[0].Outputs' --output table
```

Set `pool_id` to the confirmed directory's ID. Create the client stack once.
If Leverage already has production clients, preserve their IDs and apply the
client settings in their owning stack.

```sh
aws cloudformation create-stack --profile bot-profile --region "$region" \
  --stack-name leverage-production-clients --template-body file://clients.yaml \
  --parameters "ParameterKey=UserPoolId,ParameterValue=$pool_id" \
  --enable-termination-protection --stack-policy-body file://stack-policy.json
aws cloudformation wait stack-create-complete --profile bot-profile --region "$region" \
  --stack-name leverage-production-clients
aws cloudformation describe-stacks --profile bot-profile --region "$region" \
  --stack-name leverage-production-clients --query 'Stacks[0].Outputs' --output table
```

For updates, inspect the change set and its validation events. The stack
policy permits in-place changes. The pool also has active deletion protection
and CloudFormation retention. Record the issuer, hosted login origin and
client IDs in release configuration. Confirm the issuer against its
`/.well-known/openid-configuration` document.

## Client contract

| Client | Registered callback | Registered sign-out return |
| --- | --- | --- |
| Website | `https://ageoflever.com/auth/callback.html` | `https://ageoflever.com/` |
| Mac | `com.ageoflever.leverage://auth/callback` | `com.ageoflever.leverage://auth/logout` |

Start web transactions on the apex host, including those begun from www,
so the callback can access the initiating browser session. On the Mac, use
the app-owned scheme with a system browser authentication session and match
the full callback. Both clients must request `openid email`, `response_type=code`,
fresh state and nonce, and PKCE S256. Cognito accepts PKCE when requested.
The clients must require it on every attempt, consume each transaction once,
and verify the returned identity. Compare the same issuer and subject from
both clients in the [first-user rehearsal](../../docs/first-public-release.md).
[AWS authorization endpoint](https://docs.aws.amazon.com/cognito/latest/developerguide/authorization-endpoint.html).

## Offline checks

```sh
cfn-lint --regions us-east-1 --template directory.yaml clients.yaml
cfn-guard validate -r identity.guard -d directory.yaml -d clients.yaml --show-summary all
```
