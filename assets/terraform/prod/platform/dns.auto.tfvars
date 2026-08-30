# GENERATED from the live example.com zone on ns1.registrar.example, against the
# registrar's own DNS table. Do not hand-edit values: regenerate with
# scripts/aws/gen-dns-tfvars.mjs and diff.
#
# The apex NS and SOA are deliberately absent - Route 53 creates them with the
# zone, and declaring them here fights the delegation (variables.tf validates it).
#
# ---------------------------------------------------------------------------
# ANONYMISED. Every opaque token below (verification strings, DKIM public keys,
# certificate-validation labels) has been replaced with a fake of the same SHAPE.
# The shape is the point and the values are not: what this file teaches is which
# record types a real zone carries, that the apex NS/SOA must be omitted, and
# that a DKIM TXT value longer than 255 bytes has to be split into quoted chunks
# (see the resend._domainkey entry, and gen-dns-tfvars.mjs for why).
#
# Regenerate this file from YOUR registrar's export. Do not copy these records.
# ---------------------------------------------------------------------------

dns_zone_enabled = true

dns_records = {
  "example.com A" = {
    name   = "example.com"
    type   = "A"
    ttl    = 300
    values = ["216.198.79.1"] # the old platform's documented apex address
  }
  "db.example.com A" = {
    name   = "db.example.com"
    type   = "A"
    ttl    = 300
    values = ["203.0.113.10"]
  }
  "studio.example.com A" = {
    name   = "studio.example.com"
    type   = "A"
    ttl    = 300
    values = ["203.0.113.10"]
  }
  # A certificate-validation record. The label and target are issued by the CA
  # per request - never reuse one, and never copy this.
  "_00000000000000000000000000000000.app-staging.example.com CNAME" = {
    name   = "_00000000000000000000000000000000.app-staging.example.com"
    type   = "CNAME"
    ttl    = 300
    values = ["_11111111111111111111111111111111.aaaaaaaaaa.acm-validations.aws."]
  }
  "app.example.com CNAME" = {
    name   = "app.example.com"
    type   = "CNAME"
    ttl    = 300
    values = ["abc123def456.vercel-dns-017.com."]
  }
  "app-staging.example.com CNAME" = {
    name   = "app-staging.example.com"
    type   = "CNAME"
    ttl    = 300
    values = ["ka-0123456789abcdef0123456789abcdef.ecs.eu-central-1.on.aws."]
  }
  "www.example.com CNAME" = {
    name   = "www.example.com"
    type   = "CNAME"
    ttl    = 300
    values = ["def456abc789.vercel-dns-017.com."]
  }
  "example.com MX" = {
    name   = "example.com"
    type   = "MX"
    ttl    = 300
    values = ["10 mail.registrar.example."]
  }
  "send.example.com MX" = {
    name   = "send.example.com"
    type   = "MX"
    ttl    = 300
    values = ["10 feedback-smtp.eu-west-1.amazonses.com."]
  }
  "example.com TXT" = {
    name   = "example.com"
    type   = "TXT"
    ttl    = 300
    values = ["v=spf1 a mx include:spf.registrar.example include:amazonses.com ~all", "google-site-verification=REPLACE_WITH_YOUR_OWN_TOKEN"]
  }
  "_dmarc.example.com TXT" = {
    name   = "_dmarc.example.com"
    type   = "TXT"
    ttl    = 300
    values = ["v=DMARC1;p=none;rua=mailto:dmarc-rua@example.com;ruf=mailto:dmarc-ruf@example.com;fo=1;"]
  }
  "_vercel.example.com TXT" = {
    name   = "_vercel.example.com"
    type   = "TXT"
    ttl    = 300
    values = ["vc-domain-verify=www.example.com,00000000000000000000", "vc-domain-verify=example.com,11111111111111111111"]
  }
  # A DKIM value over 255 bytes MUST be split into quoted chunks separated by a
  # space, or Route 53 rejects the change batch. That split - not this key - is
  # what this record is here to show.
  "sel1._domainkey.example.com TXT" = {
    name   = "sel1._domainkey.example.com"
    type   = "TXT"
    ttl    = 300
    values = ["\"v=DKIM1; k=rsa; p=REPLACE_WITH_THE_FIRST_255_BYTES_OF_YOUR_OWN_DKIM_PUBLIC_KEY_THIS_IS_NOT_A_REAL_KEY_AND_WILL_NOT_VALIDATE_REGENERATE_THIS_FILE_FROM_YOUR_REGISTRARS_EXPORT_RATHER_THAN_EDITING_IT_BY_HAND_SEE_THE_HEADER_COMMENT_ABOVE_FOR_WHY\" \"REPLACE_WITH_THE_REMAINDER_OF_YOUR_OWN_DKIM_PUBLIC_KEY\""]
  }
  "resend._domainkey.example.com TXT" = {
    name   = "resend._domainkey.example.com"
    type   = "TXT"
    ttl    = 300
    values = ["p=REPLACE_WITH_YOUR_OWN_MAIL_PROVIDERS_DKIM_PUBLIC_KEY"]
  }
  "send.example.com TXT" = {
    name   = "send.example.com"
    type   = "TXT"
    ttl    = 300
    values = ["v=spf1 include:amazonses.com ~all"]
  }
}
