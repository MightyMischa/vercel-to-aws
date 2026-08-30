<#
.SYNOPSIS
    Substitute project identity into a copied vercel-to-aws asset tree.

.DESCRIPTION
    Dry-run by default. Pass -Apply to write.

    This edits infrastructure code by string replacement over thousands of lines,
    which is exactly the kind of change that looks right and is not. Read the
    dry-run output, then verify with `terraform fmt -check -recursive` and
    `terraform init -backend=false; terraform validate` in every root.

    Refuses to run on the skill's own assets/ directory.

.EXAMPLE
    .\rename.ps1 -Path C:\repo\terraform -Slug myproject -Repo myorg/myrepo

.EXAMPLE
    .\rename.ps1 -Path C:\repo\terraform -Slug myproject -Repo myorg/myrepo `
                 -ProdAccount 111111111111 -StagingAccount 222222222222 `
                 -Region eu-west-1 -Apex example.com -Apply
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Path,

    # Lowercase project slug. Replaces "acme" in resource names, log groups,
    # secret paths, image tag prefixes and database role names.
    [Parameter(Mandatory)][ValidatePattern('^[a-z][a-z0-9-]{1,30}$')][string]$Slug,

    # owner/repo — the OIDC trust policy matches this EXACTLY.
    [string]$Repo,

    [ValidatePattern('^\d{12}$')][string]$ProdAccount,
    [ValidatePattern('^\d{12}$')][string]$StagingAccount,
    [ValidatePattern('^\d{12}$')][string]$MgmtAccount,

    # Home region. us-east-1 is deliberately NOT substituted: the CDN certificate
    # must live there regardless of where everything else runs.
    [string]$Region,

    # Apex domain, e.g. example.com. Production and staging hostnames are derived
    # as app.<apex> and app-staging.<apex> unless overridden.
    [string]$Apex,
    [string]$ProdHost,
    [string]$StagingHost,

    # Value for the Owner tag.
    [string]$Owner,

    [switch]$Apply
)

$ErrorActionPreference = 'Stop'

# --- guard: never edit the skill's own pristine copy -------------------------
$resolved = (Resolve-Path -LiteralPath $Path).Path
if ($resolved -match '\\\.claude\\skills\\vercel-to-aws\\assets(\\|$)') {
    throw "Refusing to run in place on the skill's own assets/. Copy the tree first, then rename the copy."
}
if (-not (Test-Path -LiteralPath $resolved)) { throw "Path not found: $resolved" }

# --- build the substitution list ---------------------------------------------
# Order matters: longer and more specific patterns first, so a later rule cannot
# eat part of an earlier match.
$subs = [ordered]@{}

if ($ProdHost)    { $subs['app.example.com']         = $ProdHost }
elseif ($Apex)    { $subs['app.example.com']         = "app.$Apex" }

if ($StagingHost) { $subs['app-staging.example.com'] = $StagingHost }
elseif ($Apex)    { $subs['app-staging.example.com'] = "app-staging.$Apex" }

if ($Repo)           { $subs['acme-org/acme-app'] = $Repo }
if ($ProdAccount)    { $subs['111111111111']           = $ProdAccount }
if ($StagingAccount) { $subs['222222222222']           = $StagingAccount }
if ($MgmtAccount)    { $subs['333333333333']           = $MgmtAccount }
if ($Region)         { $subs['eu-central-1']           = $Region }
if ($Apex)           { $subs['example.com']             = $Apex }
if ($Owner)          { $subs['platform-team']          = $Owner }

# Database roles before the bare slug, so acme_app does not become <slug>_app
# via two overlapping rules.
$subs['acme_migrator'] = "${Slug}_migrator"
$subs['acme_readonly'] = "${Slug}_readonly"
$subs['acme_app']      = "${Slug}_app"
$subs['ACME']          = $Slug.ToUpper()
$subs['Acme']          = (Get-Culture).TextInfo.ToTitleCase($Slug)
$subs['acme']          = $Slug

$extensions = @('.tf', '.tfvars', '.hcl', '.md', '.yml', '.yaml', '.mjs', '.js', '.ts', '.sh', '.json')
$files = Get-ChildItem -LiteralPath $resolved -Recurse -File |
         Where-Object { $extensions -contains $_.Extension -or $_.Name -eq 'Dockerfile' }

if (-not $files) { throw "No candidate files under $resolved" }

# --- pass ---------------------------------------------------------------------
$changedFiles = 0
$totalHits    = 0
$perPattern   = @{}

foreach ($file in $files) {
    $original = [System.IO.File]::ReadAllText($file.FullName)
    $text     = $original
    $fileHits = 0

    foreach ($pattern in $subs.Keys) {
        $count = ([regex]::Matches($text, [regex]::Escape($pattern))).Count
        if ($count -gt 0) {
            $text = $text.Replace($pattern, $subs[$pattern])
            $fileHits += $count
            $perPattern[$pattern] = ($perPattern[$pattern] + $count)
        }
    }

    if ($fileHits -gt 0) {
        $changedFiles++
        $totalHits += $fileHits
        $rel = $file.FullName.Substring($resolved.Length).TrimStart('\')
        "{0,6}  {1}" -f $fileHits, $rel

        if ($Apply) {
            # Write LF-only, no BOM — matches the source tree.
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($file.FullName, ($text -replace "`r`n", "`n"), $utf8NoBom)
        }
    }
}

# --- report -------------------------------------------------------------------
""
"Substitutions by pattern:"
foreach ($p in $subs.Keys) {
    if ($perPattern[$p]) { "{0,6}  {1}  ->  {2}" -f $perPattern[$p], $p, $subs[$p] }
}
""
"$changedFiles of $($files.Count) files, $totalHits replacements."

if (-not $Apply) {
    ""
    "DRY RUN. Nothing was written. Re-run with -Apply."
} else {
    ""
    "Written. Now verify, from the repo root:"
    "  terraform fmt -check -recursive <dir>        # do NOT pipe this; a pipe eats the exit code"
    "  # then in each root:"
    "  terraform init -backend=false ; terraform validate"
    ""
    "Still to do by hand (rename.ps1 cannot decide these):"
    "  - rename dockerignore.txt to .dockerignore at your repo root"
    "  - set optional_secret_names = [] until the secrets actually exist"
    "  - recreate prod/env/secrets.auto.tfvars (never in git)"
    "  - choose DIFFERENT VPC CIDRs per environment (only decidable at creation)"
    "  - confirm the GitHub environment name; the OIDC trust sub is matched exactly"
    "  - reconsider, do not rename: task_count, instance class, retention days,"
    "    cache ceilings, cron expressions"
}
