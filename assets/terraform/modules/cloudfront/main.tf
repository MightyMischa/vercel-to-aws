# CloudFront in front of the ECS Express load balancer, with the uploads bucket
# as a second origin on /<public_prefix>/* (the prefix is declared once, in the
# env root, and passed to this module and to modules/s3-uploads).
#
# Stage 1 has NO alias and NO custom certificate. The distribution is reachable
# only at its own *.cloudfront.net name, which means app-staging.example.com
# keeps resolving straight to the ALB and nothing that works today can break.
# Putting the CDN in the live path is a DNS change plus a certificate, and both
# are a deliberate later operator step (see variables.tf).
#
# Two rules the origins impose, neither of them cosmetic:
#
# 1. The DEFAULT behaviour does not cache, and only paths that provably cannot
#    carry a session get a behaviour that does. Every path the default
#    behaviour serves is a Next.js response - a session-dependent page, an API
#    route, a Server Action - and caching any of those at the edge serves one
#    club's data to another. Managed-CachingDisabled is the explicit statement
#    of that.
#
#    Exactly two carve-outs exist, and each is content-addressed rather than
#    session-addressed:
#      - /<public_prefix>/* - the uploads bucket, a different origin entirely.
#      - /_next/static/*    - build output. The path contains the build id or
#                             the content hash, Next serves it with
#                             `Cache-Control: public, max-age=31536000,
#                             immutable`, and the cache policy forwards no
#                             cookies, so the origin has nothing to personalise
#                             on even if it wanted to. Without this behaviour
#                             CloudFront is a pure pass-through for the largest
#                             slice of request volume there is: every chunk of
#                             every page load reaches the single ECS task.
#
#    /_next/image is deliberately NOT a third one. Its response varies on the
#    full query string (`url`, `w`, `q`) AND on the viewer's `Accept` header -
#    Next negotiates AVIF/WebP/JPEG there - so caching it needs a CUSTOM cache
#    policy keyed on both, and getting either half wrong serves one image (or
#    one format) in place of another. The volume argument does not carry it
#    either: `images.remotePatterns` is empty (next.config.js), so the only
#    thing the optimiser is pointed at is /<public_prefix>/*, which the uploads
#    behaviour already caches at the edge as immutable bytes.
#
# 2. The default behaviour forwards everything EXCEPT the Host header. The
#    Express-managed ALB routes by Host: Express writes ONE listener rule,
#    matching its own ka-....on.aws name and app-staging.example.com, and
#    everything else gets the listener's 404 fixed-response default
#    (docs/operations/aws-staging-db-runbook.md, "Two things about this ALB
#    that Terraform does not own").
#    Forwarding the viewer's Host would send d....cloudfront.net - which
#    matches no rule, so the whole site would answer 404 until an operator
#    added the distribution's name to that rule's host-header condition by
#    hand. Dropping it instead makes CloudFront send the ORIGIN's domain name
#    as Host, which is the name the rule already matches, and therefore needs
#    no operator step at all - now or at the DNS switch.
#
#    The app does NOT pay for that with wrong redirects, and the reason is
#    worth stating precisely because the naive reading says it should:
#
#      - src/middleware.ts:972 and :1280 do build the auth redirects as
#        `new URL('/admin/auth/login', request.url)` / `new URL('/auth/login',
#        request.url)`. So the question is what NextRequest.url is here.
#        Those two are the INVALID-token branches. The branch a bare request
#        actually takes - no cookie at all - is src/middleware.ts:925 and
#        :1116, which build the URL as `request.nextUrl.clone()` instead.
#        Same answer: NextURL reads no x-forwarded-host
#        (next/dist/server/web/next-url.js), so its origin is the same
#        bind-address origin and the same relativization applies.
#      - This image runs `output: 'standalone'` (next.config.js) with
#        HOSTNAME=0.0.0.0 and PORT=3000 (Dockerfile). In that server
#        NextRequest.url is built from the server's OWN bind address, never
#        from Host: next/dist/server/lib/router-utils/resolve-routes.js
#        computes `initURL` as `${x-forwarded-proto}://${opts.hostname}:${opts.port}${req.url}`
#        and only falls back to `https://${req.headers.host}` when
#        `experimental.trustHostHeader` is set - which is the Vercel/minimal
#        path and is NOT set in next.config.js.
#      - The same file then runs `relativizeURL(location, initURL)` over the
#        middleware's Location header. Same origin in, path out: what leaves
#        the task is `Location: /auth/login`, and the browser resolves that
#        against whatever public origin it actually used.
#      - Every ABSOLUTE URL the app emits (invitation links, e-mails, Stripe
#        returns) goes through src/lib/base-url.ts, which reads
#        NEXT_PUBLIC_APP_URL - a value this configuration sets explicitly.
#
#    So Host reaches no URL the app hands back, and forwarding the viewer's
#    Host would buy nothing while costing a manual listener-rule edit that
#    `terraform apply` cannot restore. Two conditions keep that true, and both
#    are cheap to re-check if this ever stops holding: `trustHostHeader` stays
#    unset, and the container keeps being the standalone server with HOSTNAME
#    and PORT set. `terraform output cloudfront_smoke_tests` prints the one
#    curl that proves it against the running distribution.
#
#    Everything else the app needs does come through: cookies (the session and
#    CSRF pair), the x-csrf-token header, Authorization, and the query string.
#
#    What does NOT come through on its own is the one header the app's rate
#    limiter wants - see the origin request policy and the viewer-request
#    function below, which is where that is fixed.

locals {
  alb_origin_id     = "alb"
  uploads_origin_id = "uploads"
  has_custom_domain = var.acm_certificate_arn != ""

  # ONE declaration, three consumers that must agree: the origin custom header,
  # the origin request policy's exclusion list, and the output the operator's
  # ALB listener-rule command reads. A fourth copy lives in that listener rule
  # and cannot live here - Express Mode owns it.
  origin_verify_header = "X-Origin-Verify"
}

# SigV4 on every origin request to S3. The bucket policy trusts this
# distribution's ARN, so an OAC is what replaces "make the bucket public".
resource "aws_cloudfront_origin_access_control" "uploads" {
  name                              = "acme-uploads-${var.environment}"
  description                       = "ACME ${var.environment} uploads bucket"
  origin_access_control_origin_type = "s3"
  signing_behavior                  = "always"
  signing_protocol                  = "sigv4"
}

# Managed CACHE policies by name rather than by id: the ids are opaque UUIDs
# that nobody can review, and these names are stable AWS-owned resources. The
# origin REQUEST policy is not among them - see the custom one below and the
# reason it has to be custom.
data "aws_cloudfront_cache_policy" "caching_disabled" {
  name = "Managed-CachingDisabled"
}

data "aws_cloudfront_cache_policy" "caching_optimized" {
  name = "Managed-CachingOptimized"
}

# --- The client IP, and why this is not the managed policy ------------------
#
# This is a CUSTOM copy of Managed-AllViewerExceptHostHeader: all viewer
# headers except Host, all cookies, all query strings. Same behaviour, but ours
# - and that matters, because the header the app actually needs cannot be
# expressed by ANY single origin request policy, managed or not.
#
# The app wants `CloudFront-Viewer-Address`, and reads it outright when
# TRUST_CLOUDFRONT_VIEWER_ADDRESS=true (src/lib/request-context.ts). Without it
# the rate limiter falls back to counting X-Forwarded-For hops, which cannot
# tell a client-forged entry from a proxy-appended one once the chain is
# exactly as long as the hop count allows - a per-request bucket rotation, i.e.
# no rate limiting at all for anyone who bothers.
#
# WHAT MAKES THAT HEADER TRUSTWORTHY IS NOT WHAT THE NAME SUGGESTS. AWS does
# NOT document any rule that a viewer cannot send a `CloudFront-*` header of
# their own; the earlier version of this comment asserted one, and it was
# wrong. The page that enumerates what CloudFront does to inbound headers
# ("HTTP request headers and CloudFront behavior",
# https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/RequestAndResponseBehaviorCustomOrigin.html)
# lists removals explicitly - `X-Real-IP`: "CloudFront removes the header",
# `X-Forwarded-Proto`: "CloudFront removes the header", `X-Edge-*`: "CloudFront
# removes all X-Edge-* headers" - and says of every CloudFront-* row only
# "CloudFront does not add the header before forwarding the request to your
# origin". Not adding is not removing. An inbound `CloudFront-Viewer-Address`
# is an "other-defined header", which that same table forwards.
#
# So the unforgeability is MANUFACTURED HERE, by two controls, and the header
# is worth exactly as much as the weaker of them:
#
#   1. Single writer, in place: the viewer-request function below deletes any
#      inbound copy and writes its own from the terminated connection. This
#      policy asks CloudFront for no generated headers at all, so the function
#      is the only writer on this distribution.
#   2. Origin isolation, NOT in place: control 1 only holds for requests that
#      went through the distribution. app_domain still resolves to the
#      Express-managed ALB, so anyone can send the header straight there. See
#      `origin_verify_secret` in variables.tf for the half Terraform owns and
#      `origin_lockdown_commands` in outputs.tf for the half it does not.
#
# TRUST_CLOUDFRONT_VIEWER_ADDRESS must stay false until BOTH hold. With only
# control 1 the flag would replace one spoofable source (the XFF head) with
# another (a header sent to the ALB directly) - strictly worse, because the
# app stops cross-checking the chain at all.
#
# `CloudFront-Viewer-Address` is not a viewer header. CloudFront GENERATES it,
# and the API has exactly one behaviour that asks for generated headers:
# `allViewerAndWhitelistCloudFront`. That behaviour forwards ALL viewer headers
# - Host included - which is precisely the thing rule 2 above cannot afford.
# `allExcept`'s header list is an EXCLUSION list and nothing else
# (https://docs.aws.amazon.com/cloudfront/latest/APIReference/API_OriginRequestPolicyHeadersConfig.html),
# so "allExcept Host, plus one CloudFront header" is not a representable
# policy. The remaining option - `whitelist` - would mean enumerating every
# header Next.js needs (RSC, Next-Router-State-Tree, Next-Router-Prefetch,
# Next-Action, Next-Url, Accept-Language for next-intl, Origin and Referer for
# the CSRF check...), where forgetting one breaks a framework path silently.
#
# So the header is written by the viewer-request function below instead, and
# this policy's job is to let it through. That job is real, not a formality:
# AWS's own true-client-ip function sample carries the warning "You must add
# this header to the allowed list of headers forwarded to the origin as part of
# a CloudFront origin request policy. Otherwise, CloudFront removes this header
# before making the request to the origin"
# (https://github.com/aws-samples/amazon-cloudfront-functions/tree/main/add-true-client-ip-header,
# the code of which the developer guide reproduces verbatim at
# https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/example_cloudfront_functions_add_true_client_ip_header_section.html).
# `allExcept` is an allowed list stated as a complement - "All viewer headers
# except - You specify which HTTP headers are NOT included in origin requests.
# All other HTTP headers in viewer requests, except for the ones specified, are
# included"
# (https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/origin-request-understand-origin-request-policy.html)
# - and the function runs at viewer-request, before the origin request is
# built, so its header is one of "all other HTTP headers in viewer requests".
# The smoke test that proves this end to end rather than by reading is
# `viewer_address_is_rewritten` plus the through-the-CDN check named beside it
# in staging/env/outputs.tf.
#
# Narrowing this policy to `whitelist` later, or dropping the function, breaks
# the header silently in opposite directions - one strips it, the other leaves
# the viewer's own copy standing. The `viewer_address_forwarded` output asserts
# both halves and is what the env root reads before it may set the trust flag.
#
# What the swap GIVES UP, named rather than left as "same behaviour", because a
# dropped header is a silent change on every request. The managed policy's
# settings block reads "all headers in the viewer request except Host", but its
# prose adds "additional CloudFront request headers for HTTP protocol, HTTP
# version, TLS version, and all device type and viewer location headers"
# (https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/using-managed-origin-request-policies.html).
# Read against the enumerated AllViewerAndCloudFrontHeaders-2022-06 list on the
# same page, that means the managed policy adds CloudFront-Forwarded-Proto,
# CloudFront-Viewer-Http-Version, CloudFront-Viewer-TLS, the six
# CloudFront-Is-*-Viewer flags and the CloudFront-Viewer-Country / -City /
# -Latitude / -Longitude / -Metro-Code / -Postal-Code / -Time-Zone / -ASN group,
# and this policy drops all of them. It also settles the question the docs make
# look open: `CloudFront-Viewer-Address` is NOT in that prose list - it is
# enumerated separately in the 2022-06 policy - so the managed policy would not
# have delivered the one header this whole mechanism exists for either.
#
# Nothing regresses, and that is checkable rather than assumed: a
# case-insensitive grep for "cloudfront" across src/ matches exactly one header
# read, `request.headers.get('cloudfront-viewer-address')`
# (src/lib/request-context.ts), and nothing anywhere reads x-forwarded-proto -
# the app derives its scheme from NEXT_PUBLIC_APP_URL. Re-run both greps before
# assuming this paragraph is still true.
resource "aws_cloudfront_origin_request_policy" "app" {
  name = "acme-app-${var.environment}"
  # CloudFront caps this field at 128 characters and answers a longer one with
  # a hard `InvalidArgument: The parameter Comment is too big` at CREATE time -
  # it is not truncated and it is not a warning. The 144-character version this
  # replaces failed the first apply after everything else had been created, so
  # keep the reasoning in the block comment above and the field short.
  comment = "All viewer values except Host; viewer address added by the viewer-request function."

  # Two exclusions, for two different reasons.
  #
  # Host: rule 2 at the top of this file - the Express listener rule matches the
  # ORIGIN's name, and "When you use the All viewer headers except setting to
  # remove the viewer's Host header, CloudFront adds a new Host header with the
  # origin's domain name to the origin request"
  # (https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/origin-request-understand-origin-request-policy.html),
  # which is exactly the name that rule already matches.
  #
  # X-Origin-Verify: the origin custom header on the ALB origin below carries
  # the shared secret, and the same page says "Do not specify a header that is
  # already included in your Origin Custom Headers settings". CloudFront does
  # overwrite a present header before forwarding
  # (https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/add-origin-custom-headers.html),
  # so this is not what makes the secret unspoofable - but a viewer who sends
  # the header TWICE lands in the multiValue merge, whose outcome for an
  # origin-custom-header collision AWS does not document. Excluding the name
  # removes the question instead of reasoning about it. Nothing in the app reads
  # this header, so dropping the viewer's copy costs nothing.
  headers_config {
    header_behavior = "allExcept"
    headers {
      items = ["Host", local.origin_verify_header]
    }
  }

  cookies_config {
    cookie_behavior = "all"
  }

  query_strings_config {
    query_string_behavior = "all"
  }
}

# Writes `CloudFront-Viewer-Address` from the connection CloudFront actually
# terminated. This is control 1 of the two named on the origin request policy
# above - it makes the header unforgeable FOR REQUESTS THAT COME THROUGH THIS
# DISTRIBUTION, and nothing more. A request that reaches the origin some other
# way never meets this function.
#
# `delete` before assignment is load-bearing twice over: it drops a viewer's
# own copy of the header (the spoof this whole mechanism exists to prevent),
# and it clears the `multiValue` array a duplicated header would produce.
# CloudFront's merge rule is explicit about what happens otherwise - "If the
# multiValue array exists and has any modification, then that modification is
# applied... Otherwise, any modification to the value property is applied, and
# subsequent values (if they exist) remain unchanged"
# (https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/functions-event-structure.html)
# - so assigning `.value` over a duplicated header leaves the viewer's extra
# values standing and the origin sees `<ours>, <theirs>`, which
# src/lib/request-context.ts rejects as unparseable and silently falls back to
# X-Forwarded-For.
#
# `event.viewer.ip` is "the IP address of the viewer (client) that sent the
# request" (same page) - a bare address, no port. The real CloudFront-generated
# header carries `<ip>:<port>`; AWS documents exactly one example of it,
# `198.51.100.10:46532`, and no IPv6 rendering at all
# (https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/adding-cloudfront-headers.html).
# Writing the bare address is therefore the safer of the two shapes as well as
# the only one available here: normalizeViewerAddress() strips a trailing
# `:<digits>` first and re-parses the unstripped value second, so a portless
# value parses on the second attempt, and nothing depends on guessing how
# CloudFront would have bracketed an IPv6 viewer. Nothing here fabricates a
# port to imitate a header AWS did not send.
#
# Checked against the enumerated lists rather than assumed
# (https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/edge-function-restrictions-all.html):
# the only CloudFront-* name among the disallowed headers is
# CloudFront-Viewer-Cert-PEM, and the read-only headers in viewer request
# events are CDN-Loop, Content-Length, Host, Transfer-Encoding and Via. So a
# function may add `CloudFront-Viewer-Address`, and may NOT touch Host - which
# is also why the Host question is settled by the origin request policy above
# and not here. A function that adds a disallowed header or edits a read-only
# one "fails CloudFront validation and CloudFront returns HTTP status code 502
# (Bad Gateway) to the viewer", which is loud rather than silent, and is what
# the `app_reachable` smoke test in staging/env/outputs.tf watches for.
resource "aws_cloudfront_function" "viewer_address" {
  name    = "acme-viewer-address-${var.environment}"
  runtime = "cloudfront-js-2.0"
  comment = "Sets CloudFront-Viewer-Address from the terminated connection; drops any client-sent copy."
  publish = true

  code = <<-JS
    function handler(event) {
      var request = event.request;
      delete request.headers['cloudfront-viewer-address'];
      request.headers['cloudfront-viewer-address'] = { value: event.viewer.ip };
      return request;
    }
  JS
}

# Attached to /uploads/* ONLY, never to the app. The app builds its own
# Content-Security-Policy per request, with a per-request nonce
# (src/middleware.ts), and next.config.js sets HSTS, X-Frame-Options and
# X-Content-Type-Options alongside it. A response-headers policy on the default
# behaviour would be a second, un-overridable writer of that same set: whatever
# it emits, the app can no longer change per route, and the nonce'd CSP is
# exactly the kind of per-request header a static edge policy cannot express.
# On /uploads/* there is no application to set headers at all, and
# X-Content-Type-Options: nosniff on bytes a user uploaded is worth having.
data "aws_cloudfront_response_headers_policy" "security_headers" {
  name = "Managed-SecurityHeadersPolicy"
}

resource "aws_cloudfront_distribution" "this" {
  enabled         = true
  is_ipv6_enabled = true
  comment         = "ACME ${var.environment}"
  http_version    = "http2and3"

  # Europe + North America. The users are German clubs; the remaining edge
  # locations would add cost for latency nobody in this environment measures.
  price_class = var.price_class

  # Empty in stage 1 - the distribution answers on its *.cloudfront.net name
  # only, and the live hostname keeps pointing at the ALB.
  aliases = var.aliases

  origin {
    origin_id   = local.alb_origin_id
    domain_name = var.alb_domain_name

    # Control 2, the half Terraform owns. CloudFront adds this header to every
    # origin request; the ALB listener rule is what has to REQUIRE it, and that
    # rule belongs to ECS Express Mode, not to this configuration
    # (docs/operations/aws-staging-db-runbook.md, "Two things about this ALB
    # that Terraform does not own"). `terraform output
    # origin_lockdown_commands` prints the operator half.
    #
    # Empty until the operator sets it, and empty means the block is absent
    # rather than present-and-blank: a `custom_header` with an empty value
    # would be a header the ALB could match on and everyone could guess.
    #
    # This is a shared secret of modest strength by construction - it lives in
    # the distribution config, so anyone with cloudfront:GetDistribution or
    # read access to the state bucket can read it. It is a second factor behind
    # the security-group prefix list, not a credential; rotate it by changing
    # the variable and the listener rule together.
    dynamic "custom_header" {
      for_each = var.origin_verify_secret != "" ? [var.origin_verify_secret] : []
      content {
        name  = local.origin_verify_header
        value = custom_header.value
      }
    }

    custom_origin_config {
      http_port  = 80
      https_port = 443
      # The Express ALB terminates TLS with an AWS certificate for its own
      # ka-....on.aws name, so CloudFront can verify it. Never allow HTTP:
      # the leg from the edge to the ALB crosses the public internet.
      origin_protocol_policy = "https-only"
      origin_ssl_protocols   = ["TLSv1.2"]

      # Long enough for a cold Next.js route and a slow database read; the
      # default 30 s turns a slow page into a 504 the app never sees.
      origin_read_timeout      = 60
      origin_keepalive_timeout = 60
    }
  }

  origin {
    origin_id                = local.uploads_origin_id
    domain_name              = var.uploads_bucket_regional_domain_name
    origin_access_control_id = aws_cloudfront_origin_access_control.uploads.id
  }

  default_cache_behavior {
    target_origin_id = local.alb_origin_id

    # https-only, NOT redirect-to-https. The reason is NOT that a redirect
    # would eat the request body - it would not, and an earlier version of this
    # comment claimed otherwise. AWS is explicit
    # (https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/using-https-viewers-to-cloudfront.html):
    # under redirect-to-https, GET/HEAD get a 301, while "If you send POST,
    # PUT, DELETE, OPTIONS, or PATCH over HTTP with an HTTP to HTTPS cache
    # behavior and a request protocol version of HTTP 1.1 or above, CloudFront
    # redirects the request to a HTTPS location with a HTTP status code 307
    # (Temporary Redirect). This guarantees that the request is sent again to
    # the new location using the same method and body payload." Below HTTP/1.1
    # it is 403. So a downgraded, bodyless write is not a failure mode that
    # exists here.
    #
    # The real argument is about what a plaintext request has ALREADY done by
    # the time either policy answers. This behaviour is the session-bearing one:
    # its origin request policy forwards all cookies, so a plaintext request to
    # it has put the session cookie, the CSRF pair and any body on the wire in
    # the clear before CloudFront reads a byte. Neither policy can un-send that.
    # What they differ on is the next step: a 307 tells the browser to replay
    # those same credentials and complete the transaction, so the leak succeeds
    # and leaves nothing behind; a 403 refuses, and the caller sees it. Given
    # that the credentials should then be treated as disclosed, completing the
    # request is the worse of the two.
    #
    # That trade is only affordable because nothing legitimate arrives here over
    # http: every absolute URL the app emits comes from NEXT_PUBLIC_APP_URL
    # (https, src/lib/base-url.ts), the client's own fetches are same-origin
    # relative from an https document, and next.config.js sends
    # `Strict-Transport-Security: max-age=63072000; includeSubDomains; preload`,
    # so any browser that has loaded this site once rewrites http to https
    # before a request leaves it. The cost is one plaintext GET - somebody
    # typing http://<host>/ in an address bar gets 403 rather than an upgrade,
    # once per browser that has never seen the site.
    #
    # The two ordered behaviours below carry no session and choose
    # redirect-to-https for exactly that reason.
    viewer_protocol_policy = "https-only"

    # Every method the app uses. Omitting the write methods would make the
    # CDN answer 403 for every form submission.
    allowed_methods = ["GET", "HEAD", "OPTIONS", "PUT", "POST", "PATCH", "DELETE"]
    cached_methods  = ["GET", "HEAD"]

    cache_policy_id          = data.aws_cloudfront_cache_policy.caching_disabled.id
    origin_request_policy_id = aws_cloudfront_origin_request_policy.app.id

    # The only place the viewer-address function is attached, because it is the
    # only behaviour whose responses come from application code that reads the
    # header. The two ordered behaviours serve static bytes - one from the
    # bucket, one from Next's own static handler, which src/middleware.ts:1350
    # excludes from the matcher - so nothing there keys on a client IP, and an
    # association would spend an invocation per asset for a header nothing
    # reads.
    function_association {
      event_type   = "viewer-request"
      function_arn = aws_cloudfront_function.viewer_address.arn
    }

    # Managed-CachingDisabled carries no gzip/brotli in the cache key, so edge
    # compression cannot apply here whatever this says. The Next.js server
    # compresses its own responses (next.config.js does not disable it), so
    # nothing is lost - saying false is just refusing to configure a knob that
    # does nothing.
    compress = false
  }

  # Next.js build output. First in the list because it is by far the most
  # requested prefix; the two ordered patterns cannot overlap, so the order is
  # readability rather than routing.
  ordered_cache_behavior {
    path_pattern     = "/_next/static/*"
    target_origin_id = local.alb_origin_id

    # redirect-to-https here, the opposite of the default behaviour, and the
    # difference is credentials rather than method. This prefix carries no
    # cookie - the CachingOptimized cache key contains none and no origin
    # request policy is attached - so a plaintext request leaks nothing and the
    # 301 is a free upgrade rather than a completed leak. Same reasoning as the
    # uploads behaviour below.
    viewer_protocol_policy = "redirect-to-https"

    allowed_methods = ["GET", "HEAD"]
    cached_methods  = ["GET", "HEAD"]

    # Managed-CachingOptimized honours the object's own Cache-Control (Next
    # sends `public, max-age=31536000, immutable` for this prefix) and its
    # cache key contains NO cookies and NO headers. That second half is the
    # security statement, not a performance one: with no cookie in the cache
    # key AND none forwarded, one viewer's session can never end up keyed to
    # another's asset, and the origin has nothing to personalise on. It is also
    # why NO origin request policy is attached - the default forwards nothing
    # beyond what CloudFront always sends, and Host stays the origin's name, so
    # the Express listener rule still matches.
    #
    # Forwarding no cookie is only safe because the origin cannot answer with a
    # redirect here: src/middleware.ts:1350 excludes `_next/static` from its
    # matcher, so the auth guard never runs on this prefix. If it did, a
    # cookieless request would get a 307 to /auth/login and this policy would
    # cache that for a year - a self-inflicted outage rather than a slow page.
    # Re-check that matcher before widening this path pattern.
    cache_policy_id = data.aws_cloudfront_cache_policy.caching_optimized.id

    # No response-headers policy on purpose, for the same reason the default
    # behaviour has none: next.config.js already writes HSTS, X-Frame-Options,
    # X-Content-Type-Options and the CSP from one `/:path*` rule, and an edge
    # policy here would be a second writer of that same set with no way for the
    # app to win. It also sets no Cache-Control of its own anywhere (grep says
    # so), so nothing competes with what Next emits for this prefix.

    # CachingOptimized carries gzip/brotli in the cache key, so unlike the
    # default behaviour this flag actually does something.
    compress = true
  }

  ordered_cache_behavior {
    path_pattern     = "/${var.public_prefix}/*"
    target_origin_id = local.uploads_origin_id

    # redirect-to-https here, deliberately different from the default
    # behaviour above: this behaviour serves public bytes from the bucket with
    # no cookie forwarded and no session in play, so a plaintext request
    # discloses nothing and an upgrade is strictly better than a 403 for a link
    # someone pasted with an http:// scheme.
    viewer_protocol_policy = "redirect-to-https"

    allowed_methods = ["GET", "HEAD"]
    cached_methods  = ["GET", "HEAD"]

    # Managed-CachingOptimized: max TTL one year, and it honours the object's
    # own Cache-Control. Every upload is written with
    # `public, max-age=31536000, immutable` (IMMUTABLE_CACHE_CONTROL in
    # src/lib/storage/object-store.ts) and every key carries a timestamp, so
    # "long TTL" here is the object's own statement rather than an override
    # that could serve a stale replacement.
    cache_policy_id            = data.aws_cloudfront_cache_policy.caching_optimized.id
    response_headers_policy_id = data.aws_cloudfront_response_headers_policy.security_headers.id

    compress = true
  }

  restrictions {
    geo_restriction {
      restriction_type = "none"
    }
  }

  # Exactly one of the three certificate sources may be set, hence the nulls
  # rather than a second block. Stage 1 takes the first branch.
  viewer_certificate {
    cloudfront_default_certificate = local.has_custom_domain ? null : true
    acm_certificate_arn            = local.has_custom_domain ? var.acm_certificate_arn : null
    ssl_support_method             = local.has_custom_domain ? "sni-only" : null
    minimum_protocol_version       = local.has_custom_domain ? "TLSv1.2_2021" : null
  }

  tags = { Name = "acme-${var.environment}" }
}
