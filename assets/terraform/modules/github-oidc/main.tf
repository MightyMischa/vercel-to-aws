# GitHub Actions → AWS without long-lived keys. One OIDC provider per account,
# plus a publisher role that can do exactly one thing: push images to the given
# ECR repositories. Trust is pinned to a single GitHub Environment via an exact
# `sub` match; `environment:*` or branch wildcards are deliberately not accepted.

data "aws_caller_identity" "current" {}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  # thumbprint_list omitted on purpose: AWS validates GitHub's issuer against its
  # own CA trust store and only falls back to a thumbprint when that fails.
}

data "aws_iam_policy_document" "trust" {
  statement {
    sid     = "GitHubActionsEnvironment"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:aud"
      values   = ["sts.amazonaws.com"]
    }
    condition {
      test     = "StringEquals"
      variable = "token.actions.githubusercontent.com:sub"
      values   = ["repo:${var.github_repository}:environment:${var.github_environment}"]
    }
  }
}

resource "aws_iam_role" "publisher" {
  name                 = "acme-gha-ecr-publisher-${var.environment}"
  description          = "GitHub Actions (${var.github_repository}, environment ${var.github_environment}): push images to ECR. Nothing else."
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "publisher" {
  statement {
    sid       = "EcrLogin"
    actions   = ["ecr:GetAuthorizationToken"]
    resources = ["*"]
  }

  statement {
    sid = "EcrPushPull"
    actions = [
      "ecr:BatchCheckLayerAvailability",
      "ecr:BatchGetImage",
      "ecr:GetDownloadUrlForLayer",
      "ecr:InitiateLayerUpload",
      "ecr:UploadLayerPart",
      "ecr:CompleteLayerUpload",
      "ecr:PutImage",
      "ecr:DescribeImages",
      "ecr:DescribeRepositories",
      "ecr:ListImages",
    ]
    resources = var.repository_arns
  }

  # The role publishes images; it never reshapes the registry or gains new identities.
  statement {
    sid    = "NoPrivilegeEscalation"
    effect = "Deny"
    actions = [
      "sts:AssumeRole",
      "iam:*",
      "ecr:SetRepositoryPolicy",
      "ecr:DeleteRepositoryPolicy",
      "ecr:PutLifecyclePolicy",
      "ecr:DeleteLifecyclePolicy",
      "ecr:PutImageTagMutability",
      "ecr:DeleteRepository",
      "ecr:BatchDeleteImage",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "publisher" {
  name   = "ecr-publish"
  role   = aws_iam_role.publisher.id
  policy = data.aws_iam_policy_document.publisher.json
}
