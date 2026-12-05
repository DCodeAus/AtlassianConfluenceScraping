<#
Confluence storage HTML -> paste-ready HTML for SharePoint.

Automating SharePoint page creation needs an Entra ID app registration to
call the Graph API, and that's not something every account can do (needs
admin rights, or at least an admin's one-time consent). This script is the
fallback that works with nothing more than the page-editing access you
already have: it turns each page classified "sharepoint" in
page_destinations.csv into a clean, standalone .html file. Open it in a
browser, Ctrl+A, Ctrl+C, paste into a new SharePoint page's text web part,
done - no reformatting headings/tables/lists by hand.

Images can't survive that copy-paste (a pasted <img src="local/path"> has
nothing to load once it's in a browser's clipboard, there's no server
behind a relative local path), so each one becomes a visible placeholder
telling you which file to drag in manually from the images/ folder sitting
next to content.html, using SharePoint's own image tool.

Reads the same manifest.json + page_destinations.csv that
confluence_html_to_markdown.ps1 uses, so run that script first (at least
far enough to get pages classified in the CSV) before this one.

Run:
    .\confluence_sharepoint_paste.ps1

Asks which export folder this is for and where to put the paste-ready
.html files, defaulting to confluence_export / confluence_sharepoint_paste
- give it the same export folder name you gave confluence_extractor.ps1
for whichever space this is. Set CONFLUENCE_EXPORT_DIR and
CONFLUENCE_PASTE_EXPORT_DIR to fix both in advance for unattended runs.

Then, optionally, your SharePoint site's address. Leave it blank and
nothing else changes. Give it, and the script ALSO builds a
power_automate\ConfluenceImport folder for the Power Automate flow in
docs/power-automate.md: every page ready to upload, with its images and
links already pointing at where they'll live in SharePoint, plus
pages.json (every page) and pages_test.json (just the first one) for the
flow to read. You drag that folder into the site's Site Assets library
in your browser, then run the flow. Set CONFLUENCE_SHAREPOINT_SITE_URL
to answer this in advance. Like everything here, this needs nothing
installed - just the Windows PowerShell 5.1 every Windows machine has.

NOT YET TRIED AGAINST A REAL SHAREPOINT SITE - docs/power-automate.md
says how to test it safely on one page first.

Get "Could not find a part of the path" partway through, even though
folders are visibly being created? Already fixed - this was Windows
PowerShell 5.1 specifically: "cd" moves PowerShell's own idea of where
you are, but doesn't tell .NET's file-writing functions, which quietly
keep using wherever the window first opened instead. Grab a fresh copy
if you're still seeing this.

Something broken or unclear? Raise an issue at
https://github.com/DCodeAus/AtlassianConfluenceScraping/issues
#>

# Everything the scripts here have in common - the questions, talking to
# Confluence, reading an export folder - lives in confluence_common.ps1,
# so a fix there fixes every script at once. It has to be in the same
# folder as this one.
$commonScript = Join-Path $PSScriptRoot "confluence_common.ps1"
if (-not (Test-Path -LiteralPath $commonScript)) {
    Write-Host "Can't find confluence_common.ps1 - it needs to be in the same folder"
    Write-Host "as this script. Download the whole repository rather than just this"
    Write-Host "one file."
    exit 1
}
. $commonScript

Add-Type -AssemblyName System.Xml.Linq

# Asked every run rather than hardcoded, so pasting a second space's
# export just means answering this differently - give it the exact same
# name you gave the extractor for that space. Set CONFLUENCE_EXPORT_DIR
# for unattended runs.
$exportDirHelp = @(
    "Which extraction this is for - the exact folder name you gave (or",
    "accepted the default for) when running confluence_extractor.ps1",
    "for this space.",
    "Leave blank for: confluence_export"
)
$exportDir = Read-ExportDir -Prompt "Export folder (blank for 'confluence_export')" -HelpText $exportDirHelp

# Suggest a matching output folder name, same idea as
# confluence_html_to_markdown.ps1, so a second space's paste-ready HTML
# doesn't land in (and overwrite) the first one's.
$suggestedPasteExportDir = Get-SuggestedOutputDir -ExportDir $exportDir -Prefix "confluence_sharepoint_paste"
$pasteExportDirHelp = @(
    "Where the paste-ready .html files should go.",
    "Leave blank for: $suggestedPasteExportDir"
)
$pasteExportDir = if ($env:CONFLUENCE_PASTE_EXPORT_DIR) { $env:CONFLUENCE_PASTE_EXPORT_DIR } else { (Read-HostWithHelp "Output folder (blank for '$suggestedPasteExportDir')" $pasteExportDirHelp).Trim() }
if (-not $pasteExportDir) { $pasteExportDir = $suggestedPasteExportDir }

# The SharePoint site's address, or blank to skip the Power Automate
# files. CONFLUENCE_SHAREPOINT_SITE_URL answers it in advance. Asked again
# until it's blank or looks like a web address, so a typo here doesn't
# quietly build links that point nowhere.
$siteUrlHelp = @(
    "Only needed for the Power Automate flow (docs/power-automate.md),",
    "which creates the SharePoint pages for you instead of copy-paste.",
    "Open the SharePoint site the pages are going to in your browser and",
    "copy the address - e.g. https://contoso.sharepoint.com/sites/Team",
    "(the address of any page on that site works too).",
    "Leave blank to just make the copy-paste files, as before."
)
$siteUrl = $env:CONFLUENCE_SHAREPOINT_SITE_URL
while ($true) {
    if ($null -eq $siteUrl) {
        $siteUrl = Read-HostWithHelp "SharePoint site address for Power Automate (blank to skip)" $siteUrlHelp
        if ($null -eq $siteUrl) { $siteUrl = "" }
    }
    $siteUrl = $siteUrl.Trim().Trim('"').Trim("'")
    if (-not $siteUrl -or $siteUrl -match '^https?://[^/]+') { break }
    Write-Host "That doesn't look like a web address - it should start with https://"
    $siteUrl = $null
}

$classificationPath = Join-Path $exportDir "page_destinations.csv"

$export = Get-ExportManifest -Dir $exportDir
$manifestPath = $export.Path

if (-not (Test-Path $classificationPath)) {
    Write-Host "Can't find $classificationPath."
    Write-Host "Run confluence_html_to_markdown.ps1 first, at least far enough"
    Write-Host "to get pages classified as azure or sharepoint in that CSV."
    exit 1
}

$manifest = $export.Manifest

$classificationLookup = @{}
foreach ($row in (Import-Csv -Path $classificationPath)) {
    $classificationLookup[$row.id] = ($row.destination -replace '\s', '').ToLower()
}

# @()-wrapped: without it, exactly one page classified "sharepoint" (easy
# to hit early in a migration, testing on just one page) would have
# PowerShell unwrap the filtered result to a bare object instead of a
# one-item array, and the .Count checks just below would misfire - this
# script would wrongly report "nothing to do" and convert nothing.
# This is the actual list of pages this script cares about - everything
# else in the manifest gets ignored (that's what confluence_html_to_markdown.ps1
# and the Azure git push are for).
$sharePointPages = @($manifest | Where-Object { $classificationLookup[$_.id] -eq "sharepoint" })

if (-not $sharePointPages -or $sharePointPages.Count -eq 0) {
    Write-Host "No pages classified 'sharepoint' in the CSV yet, nothing to do."
    exit 0
}

# Built from the full manifest, not just the sharepoint-classified subset,
# since a page's children (or parent) might be headed to Azure or still
# sitting unsorted - we still want to show their titles.
# This maps: parent page id -> list of its children's titles. Used later
# to build the "Related pages" section on each page (see
# Get-RelatedPagesHtml below).
$childrenByParentId = @{}
foreach ($pageEntry in $manifest) {
    if ($pageEntry.parent_id) {
        $parentKey = [string]$pageEntry.parent_id
        if (-not $childrenByParentId.ContainsKey($parentKey)) {
            $childrenByParentId[$parentKey] = @()
        }
        $childrenByParentId[$parentKey] += $pageEntry.title
    }
}

function ConvertTo-EscapedHtmlText {
    # Text pulled out of the XML is plain decoded content, not HTML-escaped
    # - a literal <, >, or & in the original page text would otherwise be
    # misread as markup once this gets written out as real HTML.
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return "" }
    return $Text.Replace("&", "&amp;").Replace("<", "&lt;").Replace(">", "&gt;")
}

function ConvertTo-EscapedHtmlAttr {
    # Same escaping as above, plus quotes, for text going inside an HTML
    # attribute like href="..." rather than as visible page text.
    param([string]$Value)
    return (ConvertTo-EscapedHtmlText $Value).Replace('"', "&quot;")
}

# Set once per page (see the main loop below) to that page's manifest
# "attachments" entry, mapping the original Confluence filename to whatever
# it actually got saved as - the image placeholder below points at the
# right file.
$script:currentAttachmentMap = @{}

# Loaded once (see the main loop below) from user_display_names.json -
# @mentions only carry an opaque userkey/username in the storage HTML,
# this is the extractor's best-effort resolution of those to a real name.
$script:userDisplayNames = @{}

# --- The Power Automate version (only if you give a site address) ---
#
# Each page is converted twice: once for copy-paste (placeholders for
# images and links, as above), and once for the Power Automate flow. For
# the flow we already know exactly where every image and page WILL be in
# SharePoint once uploaded, so they can be real images and real links
# straight away. $script:flowMode says which of the two is being built.
$script:flowMode = $false

# The site's path without the https://name.sharepoint.com part, e.g.
# "/sites/Team" - "" for the tenant's top-level site.
$script:sitePath = ""

# The folder you'll drag into the site's Site Assets library, and the
# folder the flow puts the pages in inside Site Pages. Same name for both,
# so it's easy to find (and to delete everything if a test goes wrong).
# Site Pages gets its own folder so an imported page can never overwrite
# one of the site's own pages, such as Home.aspx.
$importFolder = "ConfluenceImport"

# The blank page you make by hand once, which the flow copies for every
# imported page - copying a real page SharePoint made itself is the most
# reliable way to get a proper modern page without admin rights.
$templatePageName = "Confluence-import-template.aspx"

# Filled in once per run (further down): page title -> where that page
# will be in SharePoint, for every page being imported, so links between
# them can be real links. And title -> manifest entry for every page in
# the export, for images one page borrows from another. Dictionaries, not
# @{}, because @{} ignores upper/lower case and two titles can differ
# only by that.
$script:pageUrlByTitle = New-Object 'System.Collections.Generic.Dictionary[string,string]'
$script:pageByTitle = New-Object 'System.Collections.Generic.Dictionary[string,object]'

# Filled in per page while flowMode is on: the page being converted, and
# the image/attachment files it needs uploaded with it, as
# name-in-the-upload-folder -> where it is in the export.
$script:currentPage = $null
$script:currentFlowFiles = New-Object 'System.Collections.Generic.Dictionary[string,string]'

function Get-AttributeValue {
    # One attribute's value by its short name (ignoring the ri:/ac: part),
    # or $null if it isn't there.
    param([System.Xml.Linq.XElement]$Element, [string]$Name)
    if (-not $Element) { return $null }
    $attribute = $Element.Attributes() | Where-Object { $_.Name.LocalName -eq $Name } | Select-Object -First 1
    if ($attribute) { return $attribute.Value }
    return $null
}

function Get-SitePathFromUrl {
    # The site part of whatever SharePoint address was pasted in -
    # https://contoso.sharepoint.com/sites/Team/SitePages/Home.aspx gives
    # /sites/Team. Sites live under /sites/ or /teams/; anything else is
    # the tenant's top-level site, whose path is empty. An address copied
    # from the browser has spaces etc. percent-encoded (%20), so that's
    # undone here - it's encoded again, once, wherever it's used.
    param([string]$Url)
    $pathParts = @(([System.Uri]$Url.Trim()).AbsolutePath.Split("/") | Where-Object { $_ } | ForEach-Object { [System.Uri]::UnescapeDataString($_) })
    if ($pathParts.Count -ge 2 -and $pathParts[0].ToLower() -in @("sites", "teams")) {
        return "/" + $pathParts[0] + "/" + $pathParts[1]
    }
    return ""
}

function ConvertTo-EncodedUrlPath {
    # A server-relative path made safe for a link or a REST call - spaces,
    # accents and so on percent-encoded, the slashes kept.
    param([string]$Path)
    return [System.Uri]::EscapeDataString($Path).Replace("%2F", "/")
}

function Get-PageFileName {
    # The file name a page gets in Site Pages, from its title: letters and
    # numbers kept, every run of anything else (spaces, punctuation, curly
    # quotes) becomes one hyphen, so it's always safe in a SharePoint
    # address. A second page that comes out the same gets its page id
    # added, so neither overwrites the other.
    param([string]$Title, [string]$PageId, $UsedNames)
    $name = ([regex]::Replace($Title, '[^\w]+', '-')).Trim('-', '_')
    if ($name.Length -gt 80) { $name = $name.Substring(0, 80) }
    $name = $name.Trim('-', '_')
    if (-not $name) { $name = "Page" }
    if ($UsedNames.Contains($name.ToLower())) { $name = "$name-$PageId" }
    [void]$UsedNames.Add($name.ToLower())
    return "$name.aspx"
}

function Find-AttachmentFile {
    # For an image or attachment link, which file in the export it means -
    # as the name to upload it under - or $null if it isn't in this export
    # (never saved, or from another space). Usually it's the current
    # page's own file; an image "borrowed" from another page in the same
    # space names that page. Each file found is remembered in
    # currentFlowFiles so it gets copied into the upload folder.
    param([System.Xml.Linq.XElement]$AttachmentRef)
    $filename = Get-AttributeValue $AttachmentRef "filename"
    if (-not $filename) { return $null }
    $owner = $script:currentPage
    $borrowedFrom = $AttachmentRef.Elements() | Where-Object { $_.Name.LocalName -eq "page" } | Select-Object -First 1
    if ($borrowedFrom) {
        if (Get-AttributeValue $borrowedFrom "space-key") { return $null }
        $ownerTitle = Get-AttributeValue $borrowedFrom "content-title"
        if (-not $ownerTitle -or -not $script:pageByTitle.ContainsKey($ownerTitle)) { return $null }
        $owner = $script:pageByTitle[$ownerTitle]
    }
    $ownerMap = Get-AttachmentMap $owner.attachments
    $savedName = if ($ownerMap.ContainsKey($filename)) { $ownerMap[$filename] } else { $filename }
    $source = Join-Path $exportDir (Join-Path $owner.folder (Join-Path "images" $savedName))
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { return $null }
    # Two different files with the same name (one the page's own, one
    # borrowed): the borrowed one gets its page id in front, so both fit
    # in the same folder.
    $uploadName = $savedName
    if ($script:currentFlowFiles.ContainsKey($uploadName) -and $script:currentFlowFiles[$uploadName] -ne $source) {
        $uploadName = "$($owner.id)-$savedName"
    }
    $script:currentFlowFiles[$uploadName] = $source
    return $uploadName
}

function Get-FlowFileUrl {
    # Where an uploaded image/attachment will be once you've dragged the
    # ConfluenceImport folder into Site Assets.
    param([string]$UploadName)
    return ConvertTo-EncodedUrlPath "$($script:sitePath)/SiteAssets/$importFolder/$($script:currentPage.id)/$UploadName"
}

function Convert-NodeToHtml {
    # Walks an element's children in document order (text + child elements),
    # dispatching each child to its HTML equivalent. Real HTML elements nest
    # on their own, unlike the Markdown converter there's no need to track
    # list depth by hand.
    param([System.Xml.Linq.XElement]$node)

    $stringBuilder = New-Object System.Text.StringBuilder

    foreach ($childNode in $node.Nodes()) {
        if ($childNode -is [System.Xml.Linq.XText]) {
            [void]$stringBuilder.Append((ConvertTo-EscapedHtmlText $childNode.Value))
        }
        elseif ($childNode -is [System.Xml.Linq.XElement]) {
            [void]$stringBuilder.Append((Convert-ElementToHtml $childNode))
        }
    }

    return $stringBuilder.ToString()
}

function Convert-ElementToHtml {
    # Given one specific tag, decides what real HTML it should become.
    # Unlike the Markdown converter, this is its own separate function
    # (not folded into Convert-NodeToHtml above), so it can be called
    # directly on a single element when needed (see "task-list" below).
    param([System.Xml.Linq.XElement]$childNode)

    $tag = $childNode.Name.LocalName

    switch ($tag) {
        { $_ -in @("h1", "h2", "h3", "h4", "h5", "h6") } {
            return "<$tag>$(Convert-NodeToHtml $childNode)</$tag>"
        }

        "p" { return "<p>$(Convert-NodeToHtml $childNode)</p>" }
        "br" { return "<br>" }
        { $_ -in @("strong", "b") } { return "<strong>$(Convert-NodeToHtml $childNode)</strong>" }
        { $_ -in @("em", "i") } { return "<em>$(Convert-NodeToHtml $childNode)</em>" }
        "code" { return "<code>$(Convert-NodeToHtml $childNode)</code>" }

        "a" {
            $hrefAttribute = $childNode.Attributes() | Where-Object { $_.Name.LocalName -eq "href" } | Select-Object -First 1
            $linkText = Convert-NodeToHtml $childNode
            if ($hrefAttribute) {
                return "<a href=`"$(ConvertTo-EscapedHtmlAttr $hrefAttribute.Value)`">$linkText</a>"
            }
            return $linkText
        }

        "link" {
            # <ac:link> covers three different reference types depending on
            # which ri: child it wraps - page, attachment, or user.
            $pageRef = $childNode.Elements() | Where-Object { $_.Name.LocalName -eq "page" } | Select-Object -First 1
            $attachmentRef = $childNode.Elements() | Where-Object { $_.Name.LocalName -eq "attachment" } | Select-Object -First 1
            $userRef = $childNode.Elements() | Where-Object { $_.Name.LocalName -eq "user" } | Select-Object -First 1
            $linkText = (Convert-NodeToHtml $childNode).Trim()

            if ($attachmentRef) {
                # Link to a downloadable attachment (not an <ac:image>
                # embed) - same problem as images: a pasted
                # <a href="images/..."> can't resolve once it's in a
                # browser's clipboard, so this needs the same visible
                # placeholder treatment rather than a real link.
                $filenameAttribute = $attachmentRef.Attributes() | Where-Object { $_.Name.LocalName -eq "filename" } | Select-Object -First 1
                # For the flow the file gets uploaded too, so this can be a
                # real link to where it'll be.
                $uploadName = if ($script:flowMode) { Find-AttachmentFile $attachmentRef } else { $null }
                if ($uploadName) {
                    $shownText = if ($linkText) { $linkText } elseif ($filenameAttribute) { $filenameAttribute.Value } else { "attachment" }
                    return "<a href=`"$(ConvertTo-EscapedHtmlAttr (Get-FlowFileUrl $uploadName))`">$(ConvertTo-EscapedHtmlText $shownText)</a>"
                }
                if ($filenameAttribute) {
                    $filename = $filenameAttribute.Value
                    $savedName = if ($script:currentAttachmentMap.ContainsKey($filename)) { $script:currentAttachmentMap[$filename] } else { $filename }
                    $displayText = if ($linkText) { $linkText } else { $filename }
                    $escapedFilename = ConvertTo-EscapedHtmlText $filename
                    $escapedSavedName = ConvertTo-EscapedHtmlText $savedName
                    return "$(ConvertTo-EscapedHtmlText $displayText) <strong>[ATTACH FILE HERE: `"$escapedFilename`" - find it in the images folder next to this file as `"$escapedSavedName`", then delete this placeholder]</strong>"
                }
                return ConvertTo-EscapedHtmlText $(if ($linkText) { $linkText } else { "attachment" })
            }

            if ($userRef) {
                # @mention - Confluence resolves this to a live profile link
                # we have no equivalent for, so at minimum keep the
                # person's name visible instead of losing who was
                # mentioned entirely.
                $userKeyAttribute = $userRef.Attributes() | Where-Object { $_.Name.LocalName -eq "userkey" } | Select-Object -First 1
                $usernameAttribute = $userRef.Attributes() | Where-Object { $_.Name.LocalName -eq "username" } | Select-Object -First 1
                $rawId = if ($userKeyAttribute) { $userKeyAttribute.Value } elseif ($usernameAttribute) { $usernameAttribute.Value } else { $null }
                $displayName = if ($rawId -and $script:userDisplayNames.ContainsKey($rawId)) { $script:userDisplayNames[$rawId] } else { $null }
                $shown = if ($displayName) { $displayName } elseif ($linkText) { $linkText } elseif ($rawId) { $rawId } else { "mentioned user" }
                return "@$(ConvertTo-EscapedHtmlText $shown)"
            }

            # Page link: no stable URL until the target's actually
            # migrated. Flag it visibly rather than as an HTML comment:
            # comments vanish silently on copy-paste into a rich text
            # editor, and the whole point is that a person notices this.
            $targetTitleAttribute = if ($pageRef) { $pageRef.Attributes() | Where-Object { $_.Name.LocalName -eq "content-title" } | Select-Object -First 1 }
            $targetTitle = if ($targetTitleAttribute) { $targetTitleAttribute.Value } else { $null }
            $displayText = if ($linkText) { $linkText } elseif ($targetTitle) { $targetTitle } else { "link" }
            # For the flow, a link to another page being imported the same
            # way can be a real link - we already know where that page will
            # be. A page in another space is never one of ours, even if a
            # page here has the same title.
            if ($script:flowMode -and $targetTitle -and $script:pageUrlByTitle.ContainsKey($targetTitle) -and -not (Get-AttributeValue $pageRef "space-key")) {
                return "<a href=`"$(ConvertTo-EscapedHtmlAttr $script:pageUrlByTitle[$targetTitle])`">$displayText</a>"
            }
            if ($targetTitle) {
                return "$displayText <strong>[UNRESOLVED LINK: `"$(ConvertTo-EscapedHtmlText $targetTitle)`"]</strong>"
            }
            return "$displayText <strong>[UNRESOLVED LINK]</strong>"
        }

        "emoticon" {
            # Self-closing - <ac:emoticon ac:name="smile" ac:emoji-fallback="🙂"/>
            # emoji-fallback (when present) is the literal character, best
            # case. Older content without it just gets a Slack/GitHub-style
            # :name:.
            $fallbackAttribute = $childNode.Attributes() | Where-Object { $_.Name.LocalName -eq "emoji-fallback" } | Select-Object -First 1
            if ($fallbackAttribute) {
                return $fallbackAttribute.Value
            }
            $nameAttribute = $childNode.Attributes() | Where-Object { $_.Name.LocalName -eq "name" } | Select-Object -First 1
            if ($nameAttribute) {
                return ":$($nameAttribute.Value):"
            }
            return ""
        }

        "task-list" {
            # A checklist - each <ac:task> gets dispatched through this
            # same switch again (see the "task" case below), then all the
            # resulting <li> items get wrapped in a <ul>.
            $items = ($childNode.Elements() | Where-Object { $_.Name.LocalName -eq "task" } | ForEach-Object { Convert-ElementToHtml $_ }) -join ""
            return "<ul>$items</ul>"
        }

        "task" {
            # One checklist item - shown with a checked/unchecked box
            # character rather than a real HTML checkbox, since a real
            # <input type="checkbox"> is likely to get stripped out when
            # pasted into a rich text editor.
            $statusNode = $childNode.Elements() | Where-Object { $_.Name.LocalName -eq "task-status" } | Select-Object -First 1
            $bodyNode = $childNode.Elements() | Where-Object { $_.Name.LocalName -eq "task-body" } | Select-Object -First 1
            $isComplete = $statusNode -and ($statusNode.Value.Trim().ToLower() -eq "complete")
            $bodyHtml = if ($bodyNode) { (Convert-NodeToHtml $bodyNode).Trim() } else { "" }
            # Built from character codes, not typed literally - this file
            # has no UTF-8 BOM, and a literal checkbox character here
            # would risk getting silently corrupted on a Windows
            # PowerShell 5.1 machine that reads it under the wrong
            # codepage (see repair_garbled_text.ps1 for the full story).
            $checkbox = if ($isComplete) { [char]0x2611 } else { [char]0x2610 }
            return "<li>$checkbox $bodyHtml</li>"
        }

        "ul" {
            $items = ($childNode.Elements() | Where-Object { $_.Name.LocalName -eq "li" } | ForEach-Object { "<li>$(Convert-NodeToHtml $_)</li>" }) -join ""
            return "<ul>$items</ul>"
        }

        "ol" {
            $items = ($childNode.Elements() | Where-Object { $_.Name.LocalName -eq "li" } | ForEach-Object { "<li>$(Convert-NodeToHtml $_)</li>" }) -join ""
            return "<ol>$items</ol>"
        }

        "table" {
            # A real HTML table - unlike the Markdown pipe-table version,
            # multi-paragraph cells just work here without any special
            # handling, real <table> markup has no equivalent problem.
            $tableRows = $childNode.Descendants() | Where-Object { $_.Name.LocalName -eq "tr" }
            $rowIndex = 0
            $rowsHtml = foreach ($tableRow in $tableRows) {
                # First row gets <th> cells same as the Markdown converter's
                # header-row assumption - see that script's comments.
                $cellTag = if ($rowIndex -eq 0) { "th" } else { "td" }
                $tableCells = $tableRow.Elements() | Where-Object { $_.Name.LocalName -in @("th", "td") }
                $cellsHtml = ($tableCells | ForEach-Object { "<$cellTag>$(Convert-NodeToHtml $_)</$cellTag>" }) -join ""
                $rowIndex++
                "<tr>$cellsHtml</tr>"
            }
            return "<table><tbody>" + ($rowsHtml -join "") + "</tbody></table>"
        }

        "image" {
            # Confluence image, either an attachment reference or an
            # external URL - see the comments inside for why each is
            # handled differently.
            $attachmentRef = $childNode.Elements() | Where-Object { $_.Name.LocalName -eq "attachment" } | Select-Object -First 1
            $urlRef = $childNode.Elements() | Where-Object { $_.Name.LocalName -eq "url" } | Select-Object -First 1

            if ($attachmentRef) {
                $filenameAttribute = $attachmentRef.Attributes() | Where-Object { $_.Name.LocalName -eq "filename" } | Select-Object -First 1
                # For the flow the image gets uploaded too, so it can be a
                # real image pointing at where it'll be.
                $uploadName = if ($script:flowMode) { Find-AttachmentFile $attachmentRef } else { $null }
                if ($uploadName) {
                    return "<p><img src=`"$(ConvertTo-EscapedHtmlAttr (Get-FlowFileUrl $uploadName))`" alt=`"$(ConvertTo-EscapedHtmlAttr $filenameAttribute.Value)`"></p>"
                }
                if ($filenameAttribute) {
                    $filename = $filenameAttribute.Value
                    # A pasted <img src="images/..."> can't resolve once it's
                    # in a browser's clipboard - there's no server behind a
                    # relative local path. Point at the real saved-to-disk
                    # name (see confluence_html_to_markdown.ps1 for why that
                    # can differ from the original) and leave a visible
                    # placeholder instead of a broken image.
                    $savedName = if ($script:currentAttachmentMap.ContainsKey($filename)) { $script:currentAttachmentMap[$filename] } else { $filename }
                    $escapedFilename = ConvertTo-EscapedHtmlText $filename
                    $escapedSavedName = ConvertTo-EscapedHtmlText $savedName
                    return "<p><strong>[INSERT IMAGE HERE: `"$escapedFilename`" - find it in the images folder next to this file as `"$escapedSavedName`", then delete this placeholder]</strong></p>"
                }
            }
            elseif ($urlRef) {
                # An external URL image, unlike an attachment, is already a
                # normal absolute web address - it survives copy-paste fine.
                $valueAttribute = $urlRef.Attributes() | Where-Object { $_.Name.LocalName -eq "value" } | Select-Object -First 1
                if ($valueAttribute) {
                    return "<img src=`"$(ConvertTo-EscapedHtmlAttr $valueAttribute.Value)`" alt=`"image`">"
                }
            }
            return ""
        }

        "structured-macro" {
            # Confluence's "macros" - special blocks like code samples or
            # coloured info panels. Only a few kinds get properly
            # translated below; anything else falls through to the visible
            # marker at the bottom.
            $nameAttribute = $childNode.Attributes() | Where-Object { $_.Name.LocalName -eq "name" } | Select-Object -First 1
            $macroName = if ($nameAttribute) { $nameAttribute.Value } else { "unknown" }

            if ($macroName -eq "code") {
                # A code block.
                $bodyNode = $childNode.Elements() | Where-Object { $_.Name.LocalName -eq "plain-text-body" } | Select-Object -First 1
                $codeText = if ($bodyNode) { $bodyNode.Value } else { "" }
                return "<pre><code>$(ConvertTo-EscapedHtmlText $codeText)</code></pre>"
            }

            if ($macroName -in @("info", "note", "warning", "tip")) {
                # A coloured panel - shown as a blockquote with a bold
                # label naming which kind it was.
                $bodyNode = $childNode.Elements() | Where-Object { $_.Name.LocalName -eq "rich-text-body" } | Select-Object -First 1
                $innerHtml = if ($bodyNode) { (Convert-NodeToHtml $bodyNode).Trim() } else { "" }
                return "<blockquote><strong>$($macroName.ToUpper()):</strong> $innerHtml</blockquote>"
            }

            # Same "keep the visible text, flag it" approach as the Markdown
            # converter, just with a visible marker instead of an HTML
            # comment (comments vanish on copy-paste, see "link" above).
            $innerHtml = (Convert-NodeToHtml $childNode).Trim()
            $marker = "<p><strong>[UNRECOGNISED CONFLUENCE MACRO: $(ConvertTo-EscapedHtmlText $macroName)]</strong></p>"
            return $marker + $innerHtml
        }

        default {
            # Unknown tag: recurse into it so we don't lose the text inside
            return Convert-NodeToHtml $childNode
        }
    }
}

function Get-RelatedLinkHtml {
    # One entry in "Related pages": for the flow, a page being imported the
    # same way gets a real link; everything else keeps the visible marker.
    param([string]$Title)
    if ($script:flowMode -and $script:pageUrlByTitle.ContainsKey($Title)) {
        return "<a href=`"$(ConvertTo-EscapedHtmlAttr $script:pageUrlByTitle[$Title])`">$(ConvertTo-EscapedHtmlText $Title)</a>"
    }
    return "[UNRESOLVED LINK: `"$(ConvertTo-EscapedHtmlText $Title)`"]"
}

function Get-RelatedPagesHtml {
    # A lightweight stand-in for Confluence's always-visible page tree -
    # SharePoint has no direct equivalent, so each page gets its own
    # parent/children links instead. Same visible-marker treatment as
    # unresolved in-body links (see the "link" case above): none of these
    # pages have real SharePoint URLs yet, so there's nothing to link to
    # until they're actually migrated.
    param($pageEntry, $childrenByParentId)

    $parentTitle = $pageEntry.parent_title
    $childrenTitles = if ($childrenByParentId.ContainsKey([string]$pageEntry.id)) { $childrenByParentId[[string]$pageEntry.id] } else { @() }

    if (-not $parentTitle -and $childrenTitles.Count -eq 0) {
        # No parent and no children recorded - nothing to show, and
        # nothing extra gets added to the page.
        return ""
    }

    $parts = @("<hr>", "<h2>Related pages</h2>")

    if ($parentTitle) {
        $parts += "<p><strong>Parent page:</strong> $(Get-RelatedLinkHtml $parentTitle)</p>"
    }

    if ($childrenTitles.Count -gt 0) {
        $parts += "<p><strong>Sub-pages:</strong></p>"
        $items = ($childrenTitles | ForEach-Object { "<li>$(Get-RelatedLinkHtml $_)</li>" }) -join ""
        $parts += "<ul>$items</ul>"
    }

    return ($parts -join "")
}

# The overall skeleton every output page gets wrapped in. {0}-{3} get
# filled in per page further down: title, tags line, main body, and the
# related-pages section.
$pageTemplate = @'
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>{0}</title>
</head>
<body>
<p><strong>PAGE TITLE (set this as the SharePoint page name, then delete this line): {0}</strong></p>
{1}
{2}
{3}
</body>
</html>
'@

function Get-TextWebPartId {
    # SharePoint wants an id for the text box holding each page's content.
    # It only has to look like one and not clash on the same page, so it's
    # made from the page id: the same every run, from either script.
    param([string]$PageId)
    $digits = [regex]::Replace($PageId, '\D', '')
    if ($digits.Length -gt 12) { $digits = $digits.Substring($digits.Length - 12) }
    return "00000000-0000-4000-8000-" + $digits.PadLeft(12, '0')
}

function Get-CanvasContent {
    # The page's content the way SharePoint stores it (its "CanvasContent1"
    # field): a list of the boxes ("web parts") on the page, written out as
    # text. Here that's one full-width text box holding the whole page.
    # It's a piece of JSON written as one string, inside the JSON file -
    # that's what SharePoint expects, and why it's built here rather than
    # in the flow. The [ ] are added by hand because Windows PowerShell 5.1
    # can turn a one-item list into just the item when writing JSON.
    param([string]$PageId, [string]$InnerHtml)
    $textWebPart = [ordered]@{
        controlType = 4
        id          = Get-TextWebPartId $PageId
        position    = [ordered]@{ zoneIndex = 1; sectionIndex = 1; controlIndex = 1; sectionFactor = 12; layoutIndex = 1 }
        emphasis    = @{}
        displayMode = 2
        innerHTML   = "<div>$InnerHtml</div>"
        editorType  = "CKEditor"
    }
    return "[" + (ConvertTo-Json -InputObject $textWebPart -Depth 10 -Compress) + "]"
}

function Get-RestPathValue {
    # A server-relative path written the way SharePoint's REST calls take
    # it: percent-encoded, in single quotes.
    param([string]$Path)
    return "'" + (ConvertTo-EncodedUrlPath $Path) + "'"
}

function New-FlowPage {
    # Converts one page again, this time with real images and links (see
    # flowMode), copies the files it needs into the upload folder, and
    # returns its entry for pages.json - including the exact requests the
    # flow sends, so nobody has to build them by hand in Power Automate.
    param($PageEntry, $RootElement, [string]$TagsHtml, [string]$FlowDir)
    $script:flowMode = $true
    $script:currentPage = $PageEntry
    $script:currentFlowFiles.Clear()
    try {
        $flowBodyHtml = Convert-NodeToHtml $RootElement
        $flowRelatedHtml = Get-RelatedPagesHtml $PageEntry $childrenByParentId
    }
    finally {
        $script:flowMode = $false
    }

    if ($script:currentFlowFiles.Count -gt 0) {
        $pageFilesDir = Join-Path $FlowDir ([string]$PageEntry.id)
        New-Item -ItemType Directory -Force -Path $pageFilesDir | Out-Null
        foreach ($uploadName in $script:currentFlowFiles.Keys) {
            Copy-Item -LiteralPath $script:currentFlowFiles[$uploadName] -Destination (Join-Path $pageFilesDir $uploadName) -Force
        }
    }

    $pageUrl = $pageUrlById[[string]$PageEntry.id]
    $templateUrl = "$($script:sitePath)/SitePages/$templatePageName"
    return [ordered]@{
        id        = [string]$PageEntry.id
        title     = $PageEntry.title
        page_url  = $pageUrl
        # Copies the template page to this page's address (replacing it if
        # it's there from an earlier run, so running again is safe).
        copy_uri  = "_api/web/GetFileByServerRelativePath(decodedurl=@a1)/CopyTo(strNewUrl=@a2,bOverWrite=true)" +
                    "?@a1=$(Get-RestPathValue $templateUrl)&@a2=$(Get-RestPathValue $pageUrl)"
        # Looks up the new page's number, which the last three steps need.
        item_uri  = "_api/web/GetFileByServerRelativePath(decodedurl=@a1)/ListItemAllFields?`$select=Id" +
                    "&@a1=$(Get-RestPathValue $pageUrl)"
        # What the "save" step sends: the title, and the page's content.
        save_body = [ordered]@{
            Title          = $PageEntry.title
            CanvasContent1 = Get-CanvasContent ([string]$PageEntry.id) ($TagsHtml + $flowBodyHtml + $flowRelatedHtml)
        }
    }
}

function Save-FlowFiles {
    # pages.json (every page) and pages_test.json (just the first), for the
    # flow to read. Written as UTF-8 with no BOM (an invisible marker
    # Windows PowerShell 5.1 normally puts at the start), since Power
    # Automate's json() can trip over one.
    param([string]$FlowDir, [string]$SiteUrl, $FlowPages)
    $siteUri = [System.Uri]$SiteUrl
    foreach ($fileName in @("pages.json", "pages_test.json")) {
        # Assigned directly, not from an "if": PowerShell unwraps a
        # one-page list taken out of an "if", and pages_test.json (or a
        # run with just one page) would get a page where a list should be.
        $pages = @($FlowPages)
        if ($fileName -eq "pages_test.json") { $pages = @($FlowPages | Select-Object -First 1) }
        $details = [ordered]@{
            site_url      = "$($siteUri.Scheme)://$($siteUri.Authority)$($script:sitePath)"
            template_page = "$($script:sitePath)/SitePages/$templatePageName"
            pages         = $pages
        }
        Set-Utf8NoBomContent -Path (Join-Path $FlowDir $fileName) -Value (ConvertTo-Json -InputObject $details -Depth 10)
    }
}

# Only if a site address was given: work out up front where every page
# will live in SharePoint, so pages can link to each other properly, and
# start a fresh upload folder (an old run's leftovers would get uploaded
# too otherwise).
$flowDir = $null
$flowPages = New-Object System.Collections.ArrayList
$pageUrlById = @{}
if ($siteUrl) {
    $script:sitePath = Get-SitePathFromUrl $siteUrl
    $flowDir = Join-Path $pasteExportDir (Join-Path "power_automate" $importFolder)
    if (Test-Path -LiteralPath $flowDir) { Remove-Item -LiteralPath $flowDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $flowDir | Out-Null
    foreach ($pageEntry in $manifest) { $script:pageByTitle[$pageEntry.title] = $pageEntry }
    $usedNames = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($pageEntry in $sharePointPages) {
        $fileName = Get-PageFileName $pageEntry.title ([string]$pageEntry.id) $usedNames
        $pageUrl = "$($script:sitePath)/SitePages/$importFolder/$fileName"
        $pageUrlById[[string]$pageEntry.id] = $pageUrl
        $script:pageUrlByTitle[$pageEntry.title] = ConvertTo-EncodedUrlPath $pageUrl
    }
}

$totalPages = $sharePointPages.Count
$pageIndex = 0
# Anything that goes wrong on a specific page gets noted here rather than
# stopping the whole run.
$warnings = @()

$script:userDisplayNames = Get-UserDisplayNames -Dir $exportDir

foreach ($pageEntry in $sharePointPages) {
    $pageIndex++
    $htmlPath = Join-Path $exportDir (Join-Path $pageEntry.folder $pageEntry.html_file)
    $destinationFolder = Join-Path $pasteExportDir $pageEntry.folder

    Write-Host "[$pageIndex/$totalPages] $($pageEntry.title)"

    if (-not (Test-Path $htmlPath)) {
        Write-Host "    Skipped: content.html not found at $htmlPath"
        $warnings += "$($pageEntry.title): content.html not found"
        continue
    }

    try {
        New-Item -ItemType Directory -Force -Path $destinationFolder | Out-Null

        $rawHtml = Get-Content $htmlPath -Raw -Encoding UTF8
        $rawHtml = ConvertTo-XmlSafeEntities $rawHtml

        # Build this page's own filename -> saved_as lookup, used above
        # while converting this specific page's images/attachments.
        $script:currentAttachmentMap = Get-AttachmentMap $pageEntry.attachments

        $wrappedHtml = "<root $namespaceDeclarations>$rawHtml</root>"
        $rootElement = [System.Xml.Linq.XElement]::Parse($wrappedHtml)

        $bodyHtml = Convert-NodeToHtml $rootElement
        $relatedPagesHtml = Get-RelatedPagesHtml $pageEntry $childrenByParentId

        $tagsHtml = if ($pageEntry.labels -and $pageEntry.labels.Count -gt 0) {
            "<p><strong>Tags:</strong> $(ConvertTo-EscapedHtmlText ($pageEntry.labels -join ', '))</p>"
        } else { "" }

        $pageHtml = $pageTemplate -f (ConvertTo-EscapedHtmlText $pageEntry.title), $tagsHtml, $bodyHtml, $relatedPagesHtml

        $outputPath = Join-Path $destinationFolder "content.html"
        [System.IO.File]::WriteAllText($outputPath, $pageHtml, (New-Object System.Text.UTF8Encoding($false)))

        # Copy this page's images across too, so you've got them handy
        # next to content.html when it's time to manually add them back
        # in via SharePoint's own image tool.
        $sourceImagesFolder = Join-Path $exportDir (Join-Path $pageEntry.folder "images")
        if (Test-Path $sourceImagesFolder) {
            $destinationImagesFolder = Join-Path $destinationFolder "images"
            Copy-Item -Path $sourceImagesFolder -Destination $destinationImagesFolder -Recurse -Force
        }

        if ($flowDir) {
            [void]$flowPages.Add((New-FlowPage $pageEntry $rootElement $tagsHtml $flowDir))
        }
    }
    catch {
        # Something about converting this one page failed - note it and
        # move on to the next page rather than stopping the whole run.
        Write-Host "    Failed to convert '$($pageEntry.title)':" $_.Exception.Message
        $warnings += "$($pageEntry.title): $($_.Exception.Message)"
    }
}

$convertedCount = $totalPages - $warnings.Count
Write-Host ""
Write-Host "Done. Converted $convertedCount of $totalPages pages."
Write-Host "Output saved to: $pasteExportDir\"
Write-Host ""

if ($flowDir) {
    Save-FlowFiles -FlowDir $flowDir -SiteUrl $siteUrl -FlowPages $flowPages
    Write-Host "Power Automate upload folder: $flowDir\ ($($flowPages.Count) pages)"
    Write-Host "Drag that whole ConfluenceImport folder into your site's Site Assets"
    Write-Host "library in your browser, then follow docs/power-automate.md - try"
    Write-Host "pages_test.json (one page) before pages.json (all of them)."
    Write-Host "Not yet tried against a real SharePoint site, so check that first"
    Write-Host "test page properly before running the rest."
    Write-Host ""
    Write-Host "Or, to do it by hand instead:"
}
Write-Host "For each page: open its content.html in a browser, Ctrl+A, Ctrl+C."
Write-Host "In SharePoint, + New Page > Blank, paste into the text web part."
Write-Host "Use the first line to set the page's real title, then delete it."
Write-Host "Wherever you see '[INSERT IMAGE HERE: ...]', use SharePoint's own"
Write-Host "image tool to add that file from the images folder next to"
Write-Host "content.html, then delete the placeholder text."
Write-Host "Also look out for '[UNRESOLVED LINK: ...]' and '[UNRECOGNISED"
Write-Host "CONFLUENCE MACRO: ...]' markers and fix those up by hand too."

if ($warnings.Count -gt 0) {
    Write-Host "`n$($warnings.Count) page(s) had issues:"
    foreach ($warning in $warnings) {
        Write-Host "  - $warning"
    }
}
