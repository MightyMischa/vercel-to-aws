# The two IAM roles every ECS Express Mode service needs. They live in the
# platform layer because the infrastructure role cannot be changed after the
# service exists (changing it replaces the service) and because an env destroy
# must not take them away.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

# Lets ECS create and manage the ALB, target groups, security groups and
# auto-scaling on our behalf (Express Mode).
data "aws_iam_policy_document" "infrastructure_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "infrastructure" {
  name               = "acme-ecs-express-infrastructure-${var.environment}"
  description        = "ECS Express Mode infrastructure role (ALB, target groups, SGs, scaling)."
  assume_role_policy = data.aws_iam_policy_document.infrastructure_trust.json
}

resource "aws_iam_role_policy_attachment" "infrastructure" {
  role       = aws_iam_role.infrastructure.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSInfrastructureRoleforExpressGatewayServices"
}

# Lets the ECS agent pull the image, write logs and inject secrets into the task.
data "aws_iam_policy_document" "execution_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "execution" {
  name               = "acme-ecs-task-execution-${var.environment}"
  description        = "ECS task execution role: pull from ECR, write CloudWatch Logs, read acme/${var.environment}/* secrets."
  assume_role_policy = data.aws_iam_policy_document.execution_trust.json
}

resource "aws_iam_role_policy_attachment" "execution" {
  role       = aws_iam_role.execution.name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy"
}

data "aws_iam_policy_document" "execution_secrets" {
  statement {
    sid     = "ReadEnvironmentSecrets"
    actions = ["secretsmanager:GetSecretValue"]
    resources = [
      "arn:aws:secretsmanager:${data.aws_region.current.region}:${data.aws_caller_identity.current.account_id}:secret:acme/${var.environment}/*",
    ]
  }
}

resource "aws_iam_role_policy" "execution_secrets" {
  name   = "read-environment-secrets"
  role   = aws_iam_role.execution.id
  policy = data.aws_iam_policy_document.execution_secrets.json
}
