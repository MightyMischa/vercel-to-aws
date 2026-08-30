# Two repositories, because BuildKit's registry cache rewrites the same tag on
# every build and an IMMUTABLE repository rejects that on the second push:
#   <name>             IMMUTABLE — application images; a tag points at one digest forever
#   <name>-buildcache  MUTABLE   — BuildKit layer cache, short-lived
#
# Tag scheme is prefix-first (`staging-<sha>`, `pipeline-probe-<sha>`) because
# ECR lifecycle rules match on tag PREFIXES only.

resource "aws_ecr_repository" "app" {
  name                 = var.name
  image_tag_mutability = "IMMUTABLE"
  force_delete         = false

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }
}

resource "aws_ecr_lifecycle_policy" "app" {
  repository = aws_ecr_repository.app.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "pipeline probes expire after 7 days"
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = ["pipeline-probe-"]
          countType     = "sinceImagePushed"
          countUnit     = "days"
          countNumber   = 7
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "keep the ${var.keep_images} newest ${var.environment} images"
        selection = {
          tagStatus     = "tagged"
          tagPrefixList = ["${var.environment}-"]
          countType     = "imageCountMoreThan"
          countNumber   = var.keep_images
        }
        action = { type = "expire" }
      },
      {
        rulePriority = 3
        description  = "untagged layers expire after 1 day"
        selection = {
          tagStatus   = "untagged"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 1
        }
        action = { type = "expire" }
      },
    ]
  })
}

resource "aws_ecr_repository" "buildcache" {
  name                 = "${var.name}-buildcache"
  image_tag_mutability = "MUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = false
  }

  encryption_configuration {
    encryption_type = "AES256"
  }
}

resource "aws_ecr_lifecycle_policy" "buildcache" {
  repository = aws_ecr_repository.buildcache.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "cache entries expire after 14 days"
        selection = {
          tagStatus   = "any"
          countType   = "sinceImagePushed"
          countUnit   = "days"
          countNumber = 14
        }
        action = { type = "expire" }
      },
    ]
  })
}
