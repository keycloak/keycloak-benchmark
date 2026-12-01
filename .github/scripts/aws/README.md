# AWS access for CI

The workflows in `.github/workflows` create and delete AWS resources, for example ROSA clusters, Aurora databases, EC2 instances and Global Accelerators.
They authenticate with GitHub OIDC federation and assume the IAM role `keycloak-benchmark-ci`.
No long-lived AWS access keys are stored in the repository secrets.

## How it works

1. The job requests an OIDC token from GitHub, which needs `id-token: write` in the job permissions.
2. `aws-actions/configure-aws-credentials` exchanges the token for temporary credentials of the role in the repository secret `AWS_ROLE_ARN`.
3. The credentials are exported as environment variables, so the `aws` CLI, `rosa`, OpenTofu and Ansible use them without further configuration.

All AWS resources that belong to this setup are named `keycloak-benchmark-*`.

## Setup in AWS

Run these commands as an administrator of the AWS account.
Replace `<owner>` with the owner of the repository, which is `keycloak` for the upstream repository.

1. Create the IAM OIDC identity provider once per AWS account.
   Skip this step if `aws iam list-open-id-connect-providers` already lists `token.actions.githubusercontent.com`.

   ```bash
   aws iam create-open-id-connect-provider \
     --url https://token.actions.githubusercontent.com \
     --client-id-list sts.amazonaws.com
   ```

2. Create the role with a trust policy for that provider.
   The `sub` claim is restricted to workflow runs on branches of this repository, so pull requests can't assume the role.
   The maximum session duration of 6 hours matches `role-duration-seconds` in the workflows.

   ```bash
   ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
   cat > trust.json <<JSON
   {
     "Version": "2012-10-17",
     "Statement": [{
       "Effect": "Allow",
       "Principal": {"Federated": "arn:aws:iam::${ACCOUNT}:oidc-provider/token.actions.githubusercontent.com"},
       "Action": "sts:AssumeRoleWithWebIdentity",
       "Condition": {
         "StringEquals": {"token.actions.githubusercontent.com:aud": "sts.amazonaws.com"},
         "StringLike": {"token.actions.githubusercontent.com:sub": "repo:<owner>/keycloak-benchmark:ref:refs/heads/*"}
       }
     }]
   }
   JSON
   aws iam create-role --role-name keycloak-benchmark-ci \
     --assume-role-policy-document file://trust.json \
     --max-session-duration 21600
   ```

3. Create the permission policy and attach it to the role.
   It covers what the workflows and the OpenTofu modules in `provision/` use:

   * EC2, load balancers, RDS, Global Accelerator, Lambda, CloudWatch Logs and Secrets Manager in the regions used by the workflows.
   * The OpenTofu state in the S3 bucket `kcb-tf-state` and the DynamoDB table `app-state`.
   * IAM roles and policies, which the ROSA HCP module creates per cluster, limited to names starting with `gh-` or `keycloak-benchmark-`.
   * IAM OIDC providers for ROSA clusters.
   * An explicit deny prevents the role from changing itself and the GitHub OIDC provider.

   ```bash
   cat > policy.json <<JSON
   {
     "Version": "2012-10-17",
     "Statement": [
       {
         "Sid": "RegionalServices",
         "Effect": "Allow",
         "Resource": "*",
         "Condition": {"StringEquals": {"aws:RequestedRegion": ["eu-central-1", "eu-west-1", "us-east-1", "us-east-2", "us-west-2"]}},
         "Action": [
           "ec2:*", "elasticloadbalancing:*", "rds:*", "globalaccelerator:*",
           "lambda:*", "logs:*", "secretsmanager:*", "servicequotas:Get*", "servicequotas:List*"
         ]
       },
       {
         "Sid": "Discovery",
         "Effect": "Allow",
         "Resource": "*",
         "Action": ["tag:GetResources", "iam:Get*", "iam:List*", "iam:CreateServiceLinkedRole"]
       },
       {
         "Sid": "TofuState",
         "Effect": "Allow",
         "Resource": ["arn:aws:s3:::kcb-tf-state", "arn:aws:s3:::kcb-tf-state/*"],
         "Action": ["s3:ListBucket", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
       },
       {
         "Sid": "TofuLock",
         "Effect": "Allow",
         "Resource": "arn:aws:dynamodb:eu-west-1:${ACCOUNT}:table/app-state",
         "Action": ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:DeleteItem", "dynamodb:DescribeTable"]
       },
       {
         "Sid": "ClusterIamRolesAndPolicies",
         "Effect": "Allow",
         "Resource": [
           "arn:aws:iam::${ACCOUNT}:role/gh-*", "arn:aws:iam::${ACCOUNT}:role/keycloak-benchmark-*",
           "arn:aws:iam::${ACCOUNT}:policy/gh-*", "arn:aws:iam::${ACCOUNT}:policy/keycloak-benchmark-*"
         ],
         "Action": [
           "iam:CreateRole", "iam:DeleteRole", "iam:UpdateAssumeRolePolicy", "iam:TagRole", "iam:UntagRole", "iam:PassRole",
           "iam:AttachRolePolicy", "iam:DetachRolePolicy", "iam:PutRolePolicy", "iam:DeleteRolePolicy",
           "iam:CreatePolicy", "iam:DeletePolicy", "iam:CreatePolicyVersion", "iam:DeletePolicyVersion",
           "iam:TagPolicy", "iam:UntagPolicy"
         ]
       },
       {
         "Sid": "ClusterOidcProviders",
         "Effect": "Allow",
         "Resource": "arn:aws:iam::${ACCOUNT}:oidc-provider/*",
         "Action": [
           "iam:CreateOpenIDConnectProvider", "iam:DeleteOpenIDConnectProvider", "iam:TagOpenIDConnectProvider",
           "iam:UpdateOpenIDConnectProviderThumbprint", "iam:AddClientIDToOpenIDConnectProvider"
         ]
       },
       {
         "Sid": "ProtectCiSetup",
         "Effect": "Deny",
         "Action": "iam:*",
         "Resource": [
           "arn:aws:iam::${ACCOUNT}:role/keycloak-benchmark-ci",
           "arn:aws:iam::${ACCOUNT}:policy/keycloak-benchmark-ci",
           "arn:aws:iam::${ACCOUNT}:oidc-provider/token.actions.githubusercontent.com"
         ]
       }
     ]
   }
   JSON
   aws iam create-policy --policy-name keycloak-benchmark-ci \
     --policy-document file://policy.json
   aws iam attach-role-policy --role-name keycloak-benchmark-ci \
     --policy-arn arn:aws:iam::${ACCOUNT}:policy/keycloak-benchmark-ci
   ```

   If a run fails with an access denied error, add the missing action.
   To change the policy later, publish a new default version:

   ```bash
   aws iam create-policy-version --set-as-default \
     --policy-arn arn:aws:iam::${ACCOUNT}:policy/keycloak-benchmark-ci \
     --policy-document file://policy.json
   ```

4. Set the repository secret to the ARN of the role.
   The ARN is a secret so that the AWS account ID is masked in the logs of this public repository:

   ```bash
   gh secret set AWS_ROLE_ARN -R <owner>/keycloak-benchmark \
     --body "arn:aws:iam::${ACCOUNT}:role/keycloak-benchmark-ci"
   ```

5. Remove the old `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` repository secrets:

   ```bash
   gh secret delete AWS_ACCESS_KEY_ID -R <owner>/keycloak-benchmark
   gh secret delete AWS_SECRET_ACCESS_KEY -R <owner>/keycloak-benchmark
   ```

## Verify

Run the workflow `ROSA Scheduled Delete` from the Actions tab, which exercises the read and delete calls without creating resources.

## References

* [Configuring OpenID Connect in Amazon Web Services](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)
* [aws-actions/configure-aws-credentials](https://github.com/aws-actions/configure-aws-credentials)
