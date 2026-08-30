variable "name" {
  description = "Repository name for application images; the cache repository is <name>-buildcache."
  type        = string
  default     = "acme"
}

variable "environment" {
  description = "Tag prefix whose newest images are retained (staging | prod)."
  type        = string
}

variable "keep_images" {
  description = "How many <environment>-<sha> images to keep."
  type        = number
  default     = 20
}
