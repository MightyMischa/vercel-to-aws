# EventBridge Scheduler in front of the application's own cron routes.
#
# Why this module exists
# ----------------------
# Nothing has been firing the scheduled work since the move off Vercel:
# `vercel.json` lost its `crons` array (commit ade1397c3) and the Inngest app it
# handed them to registers zero functions in every environment. On AWS the
# schedule comes from here, and the target is a Fargate task that calls the
# route the work already lives behind.
#
# Why RunTask and not an API destination, which would need no container at all:
# EventBridge imposes a hard FIVE SECOND client-execution timeout on an API
# destination endpoint
# (https://docs.aws.amazon.com/eventbridge/latest/userguide/eb-api-destinations.html).
# `run-daily` fans out to sixteen sub-jobs in one request and budgets 300 s, so
# every invocation would time out and then be retried up to 185 times against a
# job that was in fact still running. A task that owns its own timeout is the
# only shape that fits.
#
# What this module does NOT cover
# -------------------------------
# The Inngest reminder pipeline - event reminders, RPE nudges, CRM task
# reminders, assigned-training reminders - is event-driven with `sleepUntil` and
# `cancelOn`, not scheduled. A scheduler cannot express "wake 24 h before this
# specific event, unless it moved". Those functions stay dark until phase 7.
#
# The observability problem this closes
# -------------------------------------
# EventBridge Scheduler considers a schedule delivered the moment RunTask accepts
# it. A task that then exits 1 is invisible to every Scheduler metric, and
# `run-daily` makes that worse by answering HTTP 200 with a `summary.failed`
# count rather than an error status. So there are two independent alarms:
#   - the log metric filter below, for "the job ran and failed", and
#   - TargetErrorCount, for "the job never started".
# Neither is redundant; they observe different halves of the path.

data "aws_caller_identity" "current" {}
data "aws_region" "current" {}

locals {
  name_prefix = "acme-cron-${var.environment}"
}

# --- The role EventBridge Scheduler assumes to call RunTask -------------------

data "aws_iam_policy_document" "assume" {
  statement {
    effect  = "Allow"
    actions = ["sts:AssumeRole"]

    principals {
      type        = "Service"
      identifiers = ["scheduler.amazonaws.com"]
    }

    # Confused-deputy guard. Without SourceAccount any EventBridge Scheduler
    # schedule in any account could name this role in its target.
    condition {
      test     = "StringEquals"
      variable = "aws:SourceAccount"
      values   = [data.aws_caller_identity.current.account_id]
    }

    # The ARN here must be the SCHEDULE GROUP, not a schedule and not a name
    # prefix. AWS is explicit: "The value of aws:SourceArn must be your
    # EventBridge Scheduler schedule group ARN ... Do not scope the
    # aws:SourceArn statement to a specific schedule or a schedule name prefix."
    # (scheduler/latest/UserGuide/cross-service-confused-deputy-prevention.html)
    # A schedule-shaped ARN here does not merely over-restrict: Scheduler cannot
    # assume the role at all and CreateSchedule fails during the apply.
    condition {
      test     = "ArnEquals"
      variable = "aws:SourceArn"
      values   = [aws_scheduler_schedule_group.cron.arn]
    }
  }
}

data "aws_iam_policy_document" "run_task" {
  statement {
    sid     = "RunTheCronFamily"
    effect  = "Allow"
    actions = ["ecs:RunTask"]
    # Any revision of this one family, and only inside this one cluster.
    resources = ["${var.task_definition_family_arn}:*"]

    condition {
      test     = "ArnEquals"
      variable = "ecs:cluster"
      values   = [var.cluster_arn]
    }
  }

  statement {
    sid       = "PassTheTaskRoles"
    effect    = "Allow"
    actions   = ["iam:PassRole"]
    resources = var.pass_role_arns

    condition {
      test     = "StringEquals"
      variable = "iam:PassedToService"
      values   = ["ecs-tasks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "scheduler" {
  name               = "${local.name_prefix}-scheduler"
  description        = "Assumed by EventBridge Scheduler to run the ACME cron task family. RunTask on that family only, inside one cluster."
  assume_role_policy = data.aws_iam_policy_document.assume.json
  tags               = var.tags
}

resource "aws_iam_role_policy" "scheduler" {
  name   = "run-cron-task"
  role   = aws_iam_role.scheduler.id
  policy = data.aws_iam_policy_document.run_task.json
}

# --- The schedules -----------------------------------------------------------

resource "aws_scheduler_schedule_group" "cron" {
  name = local.name_prefix
  tags = var.tags
}

resource "aws_scheduler_schedule" "job" {
  for_each = var.schedules

  name        = "${local.name_prefix}-${each.key}"
  group_name  = aws_scheduler_schedule_group.cron.name
  description = "${each.value.description} (unix: ${each.value.unix_equivalent})"
  state       = "ENABLED"

  # OFF, not a window. These jobs assume the clock they document: run-daily
  # reports its own schedule as "0 3 * * *" to the cron monitor, and a
  # 15-minute jitter would make that report a lie.
  flexible_time_window {
    mode = "OFF"
  }

  schedule_expression = each.value.expression
  # The application's crons are defined in UTC and the monitors compare against
  # UTC. Setting a local zone here would move every job twice a year.
  schedule_expression_timezone = "UTC"

  target {
    arn      = var.cluster_arn
    role_arn = aws_iam_role.scheduler.arn

    ecs_parameters {
      task_definition_arn = var.task_definition_arn
      launch_type         = "FARGATE"
      task_count          = 1

      network_configuration {
        subnets          = var.subnet_ids
        security_groups  = var.security_group_ids
        assign_public_ip = var.assign_public_ip
      }
    }

    # For the templated ECS target, `input` is the RunTask overrides object.
    input = jsonencode({
      containerOverrides = [
        {
          name    = var.container_name
          command = ["node", "scripts/aws/run-cron-job.mjs", each.key]
        }
      ]
    })

    # Retries here only ever re-attempt the RunTask CALL - a task that started
    # and then failed is already "delivered" as far as Scheduler is concerned.
    # So this covers capacity and throttling, nothing else. One hour rather than
    # the 24-hour default: a daily job re-launched the following evening is
    # worse than a daily job that was skipped and alarmed on.
    retry_policy {
      maximum_retry_attempts       = 3
      maximum_event_age_in_seconds = 3600
    }
  }
}

# --- Alarm 1: the job ran and failed -----------------------------------------
#
# scripts/aws/run-cron-job.mjs prints a literal OK or FAILED token before its
# JSON payload precisely so this filter can exist. A CloudWatch filter pattern
# is a substring match over the log line; it cannot read into the JSON.

resource "aws_cloudwatch_log_metric_filter" "job_failed" {
  name           = "${local.name_prefix}-job-failed"
  log_group_name = var.log_group_name
  pattern        = "\"[run-cron-job] FAILED\""

  metric_transformation {
    name      = "CronJobFailed"
    namespace = "ACME/Cron"
    value     = "1"
    unit      = "Count"
    # A zero datapoint for every period in which the log group saw traffic but
    # no failure. It is NOT what keeps the alarm out of INSUFFICIENT_DATA -
    # `treat_missing_data = "notBreaching"` below does that, and it covers the
    # periods this cannot: the ones where the group was silent entirely.
    default_value = 0
  }
}

resource "aws_cloudwatch_metric_alarm" "job_failed" {
  alarm_name        = "${local.name_prefix}-job-failed"
  alarm_description = "A ACME cron job ran and reported a failure. Look for the FAILED line in ${var.log_group_name}; its JSON names the job and, for the dispatchers, every sub-job that failed."

  namespace           = "ACME/Cron"
  metric_name         = "CronJobFailed"
  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = var.alarm_topic_arn == "" ? [] : [var.alarm_topic_arn]
  ok_actions    = var.alarm_topic_arn == "" ? [] : [var.alarm_topic_arn]

  tags = var.tags
}

# --- Alarm 2: the job never started ------------------------------------------

resource "aws_cloudwatch_metric_alarm" "target_error" {
  alarm_name        = "${local.name_prefix}-not-started"
  alarm_description = "EventBridge Scheduler could not start a ACME cron task. This is a launch failure, not a job failure: nothing ran, and no log line exists to look at."

  namespace   = "AWS/Scheduler"
  metric_name = "TargetErrorCount"
  dimensions = {
    ScheduleGroup = aws_scheduler_schedule_group.cron.name
  }

  statistic           = "Sum"
  period              = 3600
  evaluation_periods  = 1
  threshold           = 0
  comparison_operator = "GreaterThanThreshold"
  treat_missing_data  = "notBreaching"

  alarm_actions = var.alarm_topic_arn == "" ? [] : [var.alarm_topic_arn]

  tags = var.tags
}
