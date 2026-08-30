# Pipeline probe: the smallest image that proves GitHub Actions can reach ECR
# through OIDC. Tagged pipeline-probe-<sha>; the ECR lifecycle policy expires
# these after 7 days. Not the application image.
FROM public.ecr.aws/docker/library/alpine:3.20
CMD ["echo", "acme pipeline probe"]
