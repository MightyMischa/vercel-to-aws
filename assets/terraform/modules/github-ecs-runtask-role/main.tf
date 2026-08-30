# GitHub Actions → "run the migration task" and nothing else. A second, narrow
# role next to the ECR publisher: it may register a revision of ONE task
# family, run it in ONE cluster, wait for it and read its log group. It cannot
# touch images, services, other task families or any IAM.
#
# Lives in the platform layer with the OIDC provider; the ARNs it is scoped to
# are name patterns, so an env destroy/recreate does not invalidate it.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  account  = data.aws_caller_identity.current.account_id
  region   = data.aws_region.current.region
  cluster  = "arn:aws:ecs:${local.region}:${local.account}:cluster/${var.cluster_name}"
  families = [for f in var.task_families : "arn:aws:ecs:${local.region}:${local.account}:task-definition/${f}"]
}

data "aws_iam_policy_document" "trust" {
  statement {
    sid     = "GitHubActionsEnvironment"
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [var.oidc_provider_arn]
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

resource "aws_iam_role" "runtask" {
  name                 = "acme-gha-migrate-${var.environment}"
  description          = "GitHub Actions (${var.github_repository}, environment ${var.github_environment}): run ${join(", ", var.task_families)}. Nothing else."
  assume_role_policy   = data.aws_iam_policy_document.trust.json
  max_session_duration = 3600
}

data "aws_iam_policy_document" "runtask" {
  # Register a revision with the commit's image tag, and read it back.
  statement {
    sid = "TaskDefinition"
    actions = [
      "ecs:RegisterTaskDefinition",
      "ecs:DescribeTaskDefinition",
    ]
    # Register/Describe do not support resource-level ARNs; the family is
    # enforced by the condition on RunTask below and by IAM PassRole scope.
    resources = ["*"]
  }

  # Start the task in the one cluster, only with the one family.
  statement {
    sid       = "RunMigrateTask"
    actions   = ["ecs:RunTask"]
    resources = [for f in local.families : "${f}:*"]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [local.cluster]
    }
  }

  statement {
    sid = "WatchTasks"
    actions = [
      "ecs:DescribeTasks",
      "ecs:StopTask",
    ]
    resources = ["arn:aws:ecs:${local.region}:${local.account}:task/${var.cluster_name}/*"]
    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [local.cluster]
    }
  }

  # The task definition names the execution role; RunTask needs PassRole for it.
  statement {
    sid       = "PassExecutionRole"
    actions   = ["iam:PassRole"]
    resources = [var.execution_role_arn]
    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }

  # Print the task's output in the workflow log.
  statement {
    sid = "ReadMigrateLogs"
    actions = [
      "logs:GetLogEvents",
      "logs:FilterLogEvents",
      "logs:DescribeLogStreams",
    ]
    resources = ["arn:aws:logs:${local.region}:${local.account}:log-group:${var.log_group_name}:*"]
  }

  # Resolve the subnets / security group for RunTask by tag instead of
  # copying ids into GitHub variables that drift on the next env recreate.
  statement {
    sid = "DiscoverNetwork"
    actions = [
      "ec2:DescribeSubnets",
      "ec2:DescribeSecurityGroups",
    ]
    resources = ["*"]
  }

  # Confirm the commit's migrate image exists before registering a revision.
  statement {
    sid       = "CheckImageExists"
    actions   = ["ecr:DescribeImages"]
    resources = var.ecr_repository_arns
  }

  statement {
    sid    = "NoPrivilegeEscalation"
    effect = "Deny"
    actions = [
      "sts:AssumeRole",
      "iam:*",
      "ecs:CreateService",
      "ecs:UpdateService",
      "ecs:DeleteService",
      "ecs:DeregisterTaskDefinition",
      "ecs:DeleteTaskDefinitions",
    ]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "runtask" {
  name   = "ecs-run-migrate-task"
  role   = aws_iam_role.runtask.id
  policy = data.aws_iam_policy_document.runtask.json
}
