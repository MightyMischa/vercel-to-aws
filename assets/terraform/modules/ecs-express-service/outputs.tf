output "service_arn" {
  value = aws_ecs_express_gateway_service.web.service_arn
}

output "service_name" {
  value = aws_ecs_express_gateway_service.web.service_name
}

output "endpoints" {
  description = "The URLs Express Mode created for the service. The load balancer ARN is deliberately not exported by the resource; read it with `aws ecs describe-express-gateway-service` when the idle timeout or a CloudFront origin needs it."
  value       = [for p in aws_ecs_express_gateway_service.web.ingress_paths : p.endpoint]
}

output "log_group" {
  value = aws_cloudwatch_log_group.web.name
}
