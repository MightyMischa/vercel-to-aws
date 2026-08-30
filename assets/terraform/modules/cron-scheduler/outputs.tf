output "schedule_group_name" {
  description = "Schedule group holding every ACME cron schedule."
  value       = aws_scheduler_schedule_group.cron.name
}

output "schedule_names" {
  description = "Every schedule created, keyed by job slug."
  value       = { for k, s in aws_scheduler_schedule.job : k => s.name }
}

output "scheduler_role_arn" {
  description = "Role EventBridge Scheduler assumes to call RunTask."
  value       = aws_iam_role.scheduler.arn
}

output "verify_commands" {
  description = "Copy-paste proof that a schedule exists, that it fired, and what the job said. The last one is the phase-6 P1 criterion: a job's own log line, not a green dashboard."
  value       = <<-EOT
    # 1. The schedules exist and are ENABLED
    aws scheduler list-schedules --group-name ${aws_scheduler_schedule_group.cron.name} --query 'Schedules[].{name:Name,state:State}' --output table

    # 2. One schedule's expression, timezone and command override
    aws scheduler get-schedule --group-name ${aws_scheduler_schedule_group.cron.name} --name ${local.name_prefix}-db-role-check --query '{expr:ScheduleExpression,tz:ScheduleExpressionTimezone,input:Target.Input}'

    # 3. Fire one NOW without waiting for the clock, with the overrides the schedule uses
    aws ecs run-task --cluster ${var.cluster_arn} --task-definition ${var.task_definition_arn} --launch-type FARGATE --network-configuration 'awsvpcConfiguration={subnets=[${join(",", var.subnet_ids)}],securityGroups=[${join(",", var.security_group_ids)}],assignPublicIp=${var.assign_public_ip ? "ENABLED" : "DISABLED"}}' --overrides '{"containerOverrides":[{"name":"${var.container_name}","command":["node","scripts/aws/run-cron-job.mjs","db-role-check"]}]}'

    # 4. The job's own line. PowerShell needs $env:PYTHONUTF8="1" first, and the
    #    stream is still empty for a few seconds after the task stops.
    aws logs filter-log-events --log-group-name ${var.log_group_name} --filter-pattern '"[run-cron-job]"' --query 'events[].message' --output text
  EOT
}
