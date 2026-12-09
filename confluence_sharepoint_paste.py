"""
Confluence storage HTML -> paste-ready HTML for SharePoint. Stdlib only.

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
confluence_html_to_markdown.py uses, so run that script first (at least
far enough to get pages classified in the CSV) before this one.

    python confluence_sharepoint_paste.py

Asks which export folder this is for and where to put the paste-ready
.html files, defaulting to confluence_export / confluence_sharepoint_paste
- give it the same export folder name you gave confluence_extractor for
whichever space this is. Set CONFLUENCE_EXPORT_DIR and
CONFLUENCE_PASTE_EXPORT_DIR to fix both in advance for unattended runs.

Then, optionally, your SharePoint site's address. Leave it blank and
nothing else changes. Give it, and the script ALSO builds a
power_automate/ConfluenceImport folder for the Power Automate flow in
docs/power-automate.md: every page ready to upload, with its images and
links already pointing at where they'll live in SharePoint, plus
pages.json (every page) and pages_test.json (just the first one) for the
flow to read. You drag that folder into the site's Site Assets library
in your browser, then run the flow. Set CONFLUENCE_SHAREPOINT_SITE_URL
to answer this in advance.

NOT YET TRIED AGAINST A REAL SHAREPOINT SITE - docs/power-automate.md
says how to test it safely on one page first.
"""

import csv
import json
import os
import re
import shutil
import xml.etree.ElementTree as ET
from urllib.parse import quote, unquote, urlsplit

# Everything the scripts here have in common - the questions, reading an
# export folder, making sense of Confluence's page HTML - lives in
# confluence_common.py, so a fix there fixes every script at once. It has
# to be in the same folder as this one.
try:
    from confluence_common import (
        NAMESPACE_DECLARATIONS, ask_export_dir, build_attachment_map,
        escape_non_xml_entities, find_child_by_local_name, get_attr,
        input_with_help, load_export_manifest, load_user_display_names,
        local_name, normalise_relative_path, suggest_output_dir,
    )
except ImportError:
    print("Can't find confluence_common.py (or it's out of date) - it needs to be")
    print("in the same folder as this script. Download the whole repository")
    print("rather than just this one file.")
    raise SystemExit(1)


# EXPORT_DIR / PASTE_EXPORT_DIR / CLASSIFICATION_PATH are set at the top of
# main() instead of here, since which export to use is asked at runtime
# rather than hardcoded - see the comment there.
EXPORT_DIR = "confluence_export"
PASTE_EXPORT_DIR = "confluence_sharepoint_paste"
CLASSIFICATION_PATH = os.path.join(EXPORT_DIR, "page_destinations.csv")

def escape_html_text(text):
    # elem.text/.tail are plain decoded strings, not HTML-escaped - a
    # literal <, >, or & in the original page text would otherwise be
    # misread as markup once this gets written out as real HTML.
    if not text:
        return ""
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def escape_html_attr(value):
    return escape_html_text(value).replace('"', "&quot;")


# Set once per page (see main()) to that page's manifest "attachments"
# entry, mapping the original Confluence filename to whatever it actually
# got saved as - the image placeholder below points at the right file.
CURRENT_ATTACHMENT_MAP = {}


# Loaded once (see main()) from user_display_names.json - @mentions only
# carry an opaque userkey/username in the storage HTML, this is the
# extractor's best-effort resolution of those to an actual name.
USER_DISPLAY_NAMES = {}

# --- The Power Automate version (only if you give a site address) ---
#
# Each page is converted twice: once for copy-paste (placeholders for
# images and links, as above), and once for the Power Automate flow. For
# the flow we already know exactly where every image and page WILL be in
# SharePoint once uploaded, so they can be real images and real links
# straight away. FLOW_MODE says which of the two is being built right now.
FLOW_MODE = False

# The site's path without the https://name.sharepoint.com part, e.g.
# "/sites/Team" - "" for the tenant's top-level site.
SITE_PATH = ""

# The folder you'll drag into the site's Site Assets library, and the
# folder the flow puts the pages in inside Site Pages. Same name for both,
# so it's easy to find (and to delete everything if a test goes wrong).
# Site Pages gets its own folder so an imported page can never overwrite
# one of the site's own pages, such as Home.aspx.
IMPORT_FOLDER = "ConfluenceImport"

# The blank page you make by hand once, which the flow copies for every
# imported page - copying a real page SharePoint made itself is the most
# reliable way to get a proper modern page without admin rights.
TEMPLATE_PAGE_NAME = "Confluence-import-template.aspx"

# Filled in once per run (see main()): page title -> where that page will
# be in SharePoint, for every page being imported, so links between them
# can be real links. And title -> manifest entry for every page in the
# export, for images one page borrows from another.
PAGE_URL_BY_TITLE = {}
PAGE_BY_TITLE = {}

# Filled in per page while FLOW_MODE is on: the page being converted, and
# the image/attachment files it needs uploaded with it, as
# name-in-the-upload-folder -> where it is in the export.
CURRENT_PAGE = {}
CURRENT_FLOW_FILES = {}


def site_path_from_url(site_url):
    """The site part of whatever SharePoint address was pasted in -
    https://contoso.sharepoint.com/sites/Team/SitePages/Home.aspx gives
    /sites/Team. Sites live under /sites/ or /teams/; anything else is the
    tenant's top-level site, whose path is empty. An address copied from
    the browser has spaces etc. percent-encoded (%20), so that's undone
    here - it's encoded again, once, wherever it's used."""
    path_parts = [unquote(p) for p in urlsplit(site_url.strip()).path.split("/") if p]
    if len(path_parts) >= 2 and path_parts[0].lower() in ("sites", "teams"):
        return "/" + path_parts[0] + "/" + path_parts[1]
    return ""


def encode_url_path(path):
    """A server-relative path made safe for a link or a REST call -
    spaces, accents and so on percent-encoded, the slashes kept."""
    return quote(path, safe="/")


def page_file_name(title, page_id, used_names):
    """The file name a page gets in Site Pages, from its title: letters
    and numbers kept, every run of anything else (spaces, punctuation,
    curly quotes) becomes one hyphen, so it's always safe in a SharePoint
    address. A second page that comes out the same gets its page id added,
    so neither overwrites the other."""
    name = re.sub(r"[^\w]+", "-", title).strip("-_")[:80].strip("-_") or "Page"
    if name.lower() in used_names:
        name = f"{name}-{page_id}"
    used_names.add(name.lower())
    return name + ".aspx"


def find_attachment_file(attachment_ref):
    """For an image or attachment link, which file in the export it means
    - as the name to upload it under - or None if it isn't in this export
    (never saved, or from another space). Usually it's the current page's
    own file; an image "borrowed" from another page in the same space names
    that page. Each file found is remembered in CURRENT_FLOW_FILES so it
    gets copied into the upload folder."""
    filename = get_attr(attachment_ref, "filename")
    if not filename:
        return None
    owner = CURRENT_PAGE
    borrowed_from = find_child_by_local_name(attachment_ref, "page")
    if borrowed_from is not None:
        if get_attr(borrowed_from, "space-key"):
            return None
        owner = PAGE_BY_TITLE.get(get_attr(borrowed_from, "content-title"))
        if owner is None:
            return None
    saved_name = build_attachment_map(owner.get("attachments", [])).get(filename, filename)
    source = os.path.join(EXPORT_DIR, normalise_relative_path(owner["folder"]), "images", saved_name)
    if not os.path.isfile(source):
        return None
    # Two different files with the same name (one the page's own, one
    # borrowed): the borrowed one gets its page id in front, so both fit
    # in the same folder.
    upload_name = saved_name
    if CURRENT_FLOW_FILES.get(upload_name, source) != source:
        upload_name = f"{owner['id']}-{saved_name}"
    CURRENT_FLOW_FILES[upload_name] = source
    return upload_name


def flow_file_url(upload_name):
    """Where an uploaded image/attachment will be once you've dragged the
    ConfluenceImport folder into Site Assets."""
    return encode_url_path(f"{SITE_PATH}/SiteAssets/{IMPORT_FOLDER}/{CURRENT_PAGE['id']}/{upload_name}")


def convert_node_to_html(elem):
    """Walks an element's children in document order (text + child
    elements), dispatching each child to its HTML equivalent. Real HTML
    elements nest on their own, unlike the Markdown converter there's no
    need to track list depth by hand."""
    parts = []
    if elem.text:
        parts.append(escape_html_text(elem.text))

    for child in list(elem):
        parts.append(convert_element_to_html(child))
        if child.tail:
            parts.append(escape_html_text(child.tail))

    return "".join(parts)


def convert_element_to_html(elem):
    tag = local_name(elem.tag)

    if tag in ("h1", "h2", "h3", "h4", "h5", "h6"):
        return f"<{tag}>{convert_node_to_html(elem)}</{tag}>"

    if tag == "p":
        return f"<p>{convert_node_to_html(elem)}</p>"

    if tag == "br":
        return "<br>"

    if tag in ("strong", "b"):
        return f"<strong>{convert_node_to_html(elem)}</strong>"

    if tag in ("em", "i"):
        return f"<em>{convert_node_to_html(elem)}</em>"

    if tag == "code":
        return f"<code>{convert_node_to_html(elem)}</code>"

    if tag == "a":
        href = get_attr(elem, "href")
        link_text = convert_node_to_html(elem)
        if href:
            return f'<a href="{escape_html_attr(href)}">{link_text}</a>'
        return link_text

    if tag == "link":
        # <ac:link> covers three different reference types depending on
        # which ri: child it wraps - page, attachment, or user.
        page_ref = find_child_by_local_name(elem, "page")
        attachment_ref = find_child_by_local_name(elem, "attachment")
        user_ref = find_child_by_local_name(elem, "user")
        link_text = convert_node_to_html(elem).strip()

        if attachment_ref is not None:
            # Link to a downloadable attachment (not an <ac:image> embed) -
            # same problem as images: a pasted <a href="images/..."> can't
            # resolve once it's in a browser's clipboard, so this needs the
            # same visible placeholder treatment rather than a real link.
            filename = get_attr(attachment_ref, "filename")
            saved_name = CURRENT_ATTACHMENT_MAP.get(filename, filename) if filename else None
            display_text = link_text or filename or "attachment"
            # For the flow the file gets uploaded too, so this can be a
            # real link to where it'll be.
            upload_name = find_attachment_file(attachment_ref) if FLOW_MODE else None
            if upload_name:
                return f'<a href="{escape_html_attr(flow_file_url(upload_name))}">{escape_html_text(display_text)}</a>'
            if filename:
                return (
                    f"{escape_html_text(display_text)} <strong>[ATTACH FILE HERE: "
                    f'"{escape_html_text(filename)}" - find it in the images folder next to this file '
                    f'as "{escape_html_text(saved_name)}", then delete this placeholder]</strong>'
                )
            return escape_html_text(display_text)

        if user_ref is not None:
            # @mention - Confluence resolves this to a live profile link we
            # have no equivalent for, so at minimum keep the person's name
            # visible instead of losing who was mentioned entirely.
            raw_id = get_attr(user_ref, "userkey") or get_attr(user_ref, "username")
            display_name = USER_DISPLAY_NAMES.get(raw_id) if raw_id else None
            return f"@{escape_html_text(display_name or link_text or raw_id or 'mentioned user')}"

        # Page link: no stable URL until the target's actually migrated.
        # Flag it visibly rather than as an HTML comment: comments vanish
        # silently on copy-paste into a rich text editor, and the whole
        # point is that a person notices this.
        target_title = get_attr(page_ref, "content-title") if page_ref is not None else None
        display_text = link_text or target_title or "link"
        # For the flow, a link to another page being imported the same way
        # can be a real link - we already know where that page will be.
        # A page in another space is never one of ours, even if a page
        # here has the same title.
        target_url = PAGE_URL_BY_TITLE.get(target_title) if FLOW_MODE and target_title else None
        if target_url and not get_attr(page_ref, "space-key"):
            return f'<a href="{escape_html_attr(target_url)}">{display_text}</a>'
        if target_title:
            return f'{display_text} <strong>[UNRESOLVED LINK: "{escape_html_text(target_title)}"]</strong>'
        return f"{display_text} <strong>[UNRESOLVED LINK]</strong>"

    if tag == "emoticon":
        fallback = get_attr(elem, "emoji-fallback")
        if fallback:
            return fallback
        name = get_attr(elem, "name")
        return f":{name}:" if name else ""

    if tag == "task-list":
        items = "".join(
            convert_element_to_html(task_item) for task_item in elem if local_name(task_item.tag) == "task"
        )
        return f"<ul>{items}</ul>"

    if tag == "task":
        status_node = find_child_by_local_name(elem, "task-status")
        body_node = find_child_by_local_name(elem, "task-body")
        is_complete = status_node is not None and (status_node.text or "").strip().lower() == "complete"
        body_html = convert_node_to_html(body_node).strip() if body_node is not None else ""
        checkbox = "☑" if is_complete else "☐"
        return f"<li>{checkbox} {body_html}</li>"

    if tag == "ul":
        items = "".join(
            f"<li>{convert_node_to_html(list_item)}</li>" for list_item in elem if local_name(list_item.tag) == "li"
        )
        return f"<ul>{items}</ul>"

    if tag == "ol":
        items = "".join(
            f"<li>{convert_node_to_html(list_item)}</li>" for list_item in elem if local_name(list_item.tag) == "li"
        )
        return f"<ol>{items}</ol>"

    if tag == "table":
        rows_html = []
        table_rows = [e for e in elem.iter() if local_name(e.tag) == "tr"]
        for row_index, table_row in enumerate(table_rows):
            # First row gets <th> cells same as the Markdown converter's
            # header-row assumption - see that script's comments.
            cell_tag = "th" if row_index == 0 else "td"
            table_cells = [c for c in table_row if local_name(c.tag) in ("th", "td")]
            cells_html = "".join(f"<{cell_tag}>{convert_node_to_html(c)}</{cell_tag}>" for c in table_cells)
            rows_html.append(f"<tr>{cells_html}</tr>")
        return "<table><tbody>" + "".join(rows_html) + "</tbody></table>"

    if tag == "image":
        attachment_ref = find_child_by_local_name(elem, "attachment")
        url_ref = find_child_by_local_name(elem, "url")

        if attachment_ref is not None:
            filename = get_attr(attachment_ref, "filename")
            # For the flow the image gets uploaded too, so it can be a
            # real image pointing at where it'll be.
            upload_name = find_attachment_file(attachment_ref) if FLOW_MODE else None
            if upload_name:
                return f'<p><img src="{escape_html_attr(flow_file_url(upload_name))}" alt="{escape_html_attr(filename)}"></p>'
            if filename:
                # A pasted <img src="images/..."> can't resolve once it's in
                # a browser's clipboard - there's no server behind a
                # relative local path. Point at the real saved-to-disk name
                # (see confluence_html_to_markdown.py for why that can
                # differ from the original) and leave a visible placeholder
                # instead of a broken image.
                saved_name = CURRENT_ATTACHMENT_MAP.get(filename, filename)
                return (
                    "<p><strong>[INSERT IMAGE HERE: "
                    f'"{escape_html_text(filename)}" - find it in the images folder '
                    f'next to this file as "{escape_html_text(saved_name)}", then delete '
                    "this placeholder]</strong></p>"
                )
        elif url_ref is not None:
            # An external URL image, unlike an attachment, is already a
            # normal absolute web address - it survives copy-paste fine.
            value = get_attr(url_ref, "value")
            if value:
                return f'<img src="{escape_html_attr(value)}" alt="image">'
        return ""

    if tag == "structured-macro":
        macro_name = get_attr(elem, "name") or "unknown"

        if macro_name == "code":
            body_node = find_child_by_local_name(elem, "plain-text-body")
            code_text = (body_node.text or "") if body_node is not None else ""
            return f"<pre><code>{escape_html_text(code_text)}</code></pre>"

        if macro_name in ("info", "note", "warning", "tip"):
            body_node = find_child_by_local_name(elem, "rich-text-body")
            inner_html = convert_node_to_html(body_node).strip() if body_node is not None else ""
            return f"<blockquote><strong>{macro_name.upper()}:</strong> {inner_html}</blockquote>"

        # Same "keep the visible text, flag it" approach as the Markdown
        # converter, just with a visible marker instead of an HTML comment
        # (comments vanish on copy-paste, see the "link" case above).
        inner_html = convert_node_to_html(elem).strip()
        marker = f"<p><strong>[UNRECOGNISED CONFLUENCE MACRO: {escape_html_text(macro_name)}]</strong></p>"
        return marker + inner_html

    # Unknown tag: recurse into it so we don't lose the text inside
    return convert_node_to_html(elem)


def load_classification():
    """Returns a dict of page id -> normalised destination, or None if the
    CSV doesn't exist yet (caller should tell the user to run the Markdown
    converter first, that's what creates and fills it in)."""
    if not os.path.exists(CLASSIFICATION_PATH):
        return None

    with open(CLASSIFICATION_PATH, "r", newline="", encoding="utf-8-sig") as f:
        rows = list(csv.DictReader(f))

    return {row["id"]: re.sub(r"\s", "", row["destination"]).lower() for row in rows}


PAGE_TEMPLATE = """<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<title>{title}</title>
</head>
<body>
<p><strong>PAGE TITLE (set this as the SharePoint page name, then delete this line): {title}</strong></p>
{tags}
{body}
{related_pages}
</body>
</html>
"""


def build_children_by_parent_id(manifest):
    children_by_parent_id = {}
    for page_entry in manifest:
        parent_id = page_entry.get("parent_id")
        if parent_id:
            children_by_parent_id.setdefault(str(parent_id), []).append(page_entry["title"])
    return children_by_parent_id


def build_related_pages_html(page_entry, children_by_parent_id):
    """A lightweight stand-in for Confluence's always-visible page tree -
    SharePoint has no direct equivalent, so each page gets its own
    parent/children links instead. Same visible-marker treatment as
    unresolved in-body links (see the "link" case above): none of these
    pages have real SharePoint URLs yet, so there's nothing to link to
    until they're actually migrated."""
    parent_title = page_entry.get("parent_title")
    children_titles = children_by_parent_id.get(page_entry["id"], [])

    if not parent_title and not children_titles:
        return ""

    def related_link(title):
        # For the flow, a page being imported the same way gets a real
        # link; everything else keeps the visible marker.
        url = PAGE_URL_BY_TITLE.get(title) if FLOW_MODE else None
        if url:
            return f'<a href="{escape_html_attr(url)}">{escape_html_text(title)}</a>'
        return f'[UNRESOLVED LINK: "{escape_html_text(title)}"]'

    parts = ["<hr>", "<h2>Related pages</h2>"]

    if parent_title:
        parts.append(f"<p><strong>Parent page:</strong> {related_link(parent_title)}</p>")

    if children_titles:
        parts.append("<p><strong>Sub-pages:</strong></p>")
        items = "".join(f"<li>{related_link(title)}</li>" for title in children_titles)
        parts.append(f"<ul>{items}</ul>")

    return "".join(parts)


SITE_URL_HELP = [
    "Only needed for the Power Automate flow (docs/power-automate.md),",
    "which creates the SharePoint pages for you instead of copy-paste.",
    "Open the SharePoint site the pages are going to in your browser and",
    "copy the address - e.g. https://contoso.sharepoint.com/sites/Team",
    "(the address of any page on that site works too).",
    "Leave blank to just make the copy-paste files, as before.",
]


def ask_site_url():
    """The SharePoint site's address, or "" to skip the Power Automate
    files. CONFLUENCE_SHAREPOINT_SITE_URL answers it in advance. Asked
    again until it's blank or looks like a web address, so a typo here
    doesn't quietly build links that point nowhere."""
    answer = os.environ.get("CONFLUENCE_SHAREPOINT_SITE_URL")
    while True:
        if answer is None:
            try:
                answer = input_with_help("SharePoint site address for Power Automate (blank to skip): ", SITE_URL_HELP)
            except EOFError:
                answer = ""
        answer = answer.strip().strip('"').strip("'")
        if not answer or re.match(r"https?://[^/]+", answer, re.IGNORECASE):
            return answer
        print("That doesn't look like a web address - it should start with https://")
        answer = None


def text_web_part_id(page_id):
    """SharePoint wants an id for the text box holding each page's
    content. It only has to look like one and not clash on the same page,
    so it's made from the page id: the same every run, from either
    script."""
    digits = re.sub(r"\D", "", page_id)[-12:].zfill(12)
    return f"00000000-0000-4000-8000-{digits}"


def build_canvas_content(page_id, inner_html):
    """The page's content the way SharePoint stores it (its "CanvasContent1"
    field): a list of the boxes ("web parts") on the page, written out as
    text. Here that's one full-width text box holding the whole page. It's
    a piece of JSON written as one string, inside the JSON file - that's
    what SharePoint expects, and why it's built here rather than in the
    flow."""
    text_web_part = {
        "controlType": 4,
        "id": text_web_part_id(page_id),
        "position": {"zoneIndex": 1, "sectionIndex": 1, "controlIndex": 1, "sectionFactor": 12, "layoutIndex": 1},
        "emphasis": {},
        "displayMode": 2,
        "innerHTML": f"<div>{inner_html}</div>",
        "editorType": "CKEditor",
    }
    return json.dumps([text_web_part], ensure_ascii=False, separators=(",", ":"))


def rest_path_value(path):
    """A server-relative path written the way SharePoint's REST calls take
    it: percent-encoded, in single quotes."""
    return "'" + encode_url_path(path) + "'"


def build_flow_page(page_entry, root_element, children_by_parent_id, tags_html, flow_dir):
    """Converts one page again, this time with real images and links (see
    FLOW_MODE), copies the files it needs into the upload folder, and
    returns its entry for pages.json - including the exact requests the
    flow sends, so nobody has to build them by hand in Power Automate."""
    global FLOW_MODE, CURRENT_PAGE, CURRENT_FLOW_FILES
    FLOW_MODE, CURRENT_PAGE, CURRENT_FLOW_FILES = True, page_entry, {}
    try:
        body_html = convert_node_to_html(root_element)
        related_pages_html = build_related_pages_html(page_entry, children_by_parent_id)
    finally:
        FLOW_MODE = False

    if CURRENT_FLOW_FILES:
        page_files_dir = os.path.join(flow_dir, page_entry["id"])
        os.makedirs(page_files_dir, exist_ok=True)
        for upload_name, source in CURRENT_FLOW_FILES.items():
            shutil.copyfile(source, os.path.join(page_files_dir, upload_name))

    page_url = page_entry["sharepoint_url"]
    template_url = f"{SITE_PATH}/SitePages/{TEMPLATE_PAGE_NAME}"
    return {
        "id": page_entry["id"],
        "title": page_entry["title"],
        "page_url": page_url,
        # Copies the template page to this page's address (replacing it if
        # it's there from an earlier run, so running again is safe).
        "copy_uri": (
            "_api/web/GetFileByServerRelativePath(decodedurl=@a1)/CopyTo(strNewUrl=@a2,bOverWrite=true)"
            f"?@a1={rest_path_value(template_url)}&@a2={rest_path_value(page_url)}"
        ),
        # Looks up the new page's number, which the last three steps need.
        "item_uri": (
            "_api/web/GetFileByServerRelativePath(decodedurl=@a1)/ListItemAllFields?$select=Id"
            f"&@a1={rest_path_value(page_url)}"
        ),
        # What the "save" step sends: the title, and the page's content.
        "save_body": {
            "Title": page_entry["title"],
            "CanvasContent1": build_canvas_content(page_entry["id"], tags_html + body_html + related_pages_html),
        },
    }


def write_flow_files(flow_dir, site_url, flow_pages):
    """pages.json (every page) and pages_test.json (just the first), for
    the flow to read. Written as UTF-8 with no BOM (an invisible marker
    some programs put at the start), since Power Automate's json() can
    trip over one."""
    parts = urlsplit(site_url)
    details = {
        "site_url": f"{parts.scheme}://{parts.netloc}{SITE_PATH}",
        "template_page": f"{SITE_PATH}/SitePages/{TEMPLATE_PAGE_NAME}",
    }
    for file_name, pages in (("pages.json", flow_pages), ("pages_test.json", flow_pages[:1])):
        with open(os.path.join(flow_dir, file_name), "w", encoding="utf-8", newline="\n") as f:
            json.dump({**details, "pages": pages}, f, ensure_ascii=False, indent=2)


def main():
    global EXPORT_DIR, PASTE_EXPORT_DIR, CLASSIFICATION_PATH

    # Asked every run rather than hardcoded, so pasting a second space's
    # export just means answering this differently - give it the exact
    # same name you gave the extractor for that space. Set
    # CONFLUENCE_EXPORT_DIR for unattended runs.
    EXPORT_DIR = ask_export_dir(
        "Export folder (blank for 'confluence_export'): ",
        [
            "Which extraction this is for - the exact folder name you gave",
            "(or accepted the default for) when running",
            "confluence_extractor.py/.ps1 for this space.",
            "Leave blank for: confluence_export",
        ],
    )

    # Suggest a matching output folder name, same idea as
    # confluence_html_to_markdown.py, so a second space's paste-ready
    # HTML doesn't land in (and overwrite) the first one's.
    suggested_paste_export_dir = suggest_output_dir(EXPORT_DIR, "confluence_sharepoint_paste")

    PASTE_EXPORT_DIR = os.environ.get("CONFLUENCE_PASTE_EXPORT_DIR") or input_with_help(
        f"Output folder (blank for '{suggested_paste_export_dir}'): ",
        [
            "Where the paste-ready .html files should go.",
            f"Leave blank for: {suggested_paste_export_dir}",
        ],
    ).strip() or suggested_paste_export_dir

    site_url = ask_site_url()

    CLASSIFICATION_PATH = os.path.join(EXPORT_DIR, "page_destinations.csv")

    manifest, manifest_path = load_export_manifest(EXPORT_DIR)

    for page_entry in manifest:
        page_entry["id"] = str(page_entry["id"])

    classification_lookup = load_classification()
    if classification_lookup is None:
        print(f"Can't find {CLASSIFICATION_PATH}.")
        print("Run confluence_html_to_markdown.py first, at least far enough")
        print("to get pages classified as azure or sharepoint in that CSV.")
        return

    sharepoint_pages = [p for p in manifest if classification_lookup.get(p["id"]) == "sharepoint"]

    if not sharepoint_pages:
        print("No pages classified 'sharepoint' in the CSV yet, nothing to do.")
        return

    global USER_DISPLAY_NAMES
    USER_DISPLAY_NAMES = load_user_display_names(EXPORT_DIR)

    # Built from the full manifest, not just the sharepoint-classified
    # subset, since a page's children (or parent) might be headed to Azure
    # or still sitting unsorted - we still want to show their titles.
    children_by_parent_id = build_children_by_parent_id(manifest)

    total_pages = len(sharepoint_pages)
    warnings = []

    # Only if a site address was given: work out up front where every page
    # will live in SharePoint, so pages can link to each other properly,
    # and start a fresh upload folder (an old run's leftovers would get
    # uploaded too otherwise).
    global SITE_PATH, PAGE_URL_BY_TITLE, PAGE_BY_TITLE
    flow_dir = None
    flow_pages = []
    if site_url:
        SITE_PATH = site_path_from_url(site_url)
        flow_dir = os.path.join(PASTE_EXPORT_DIR, "power_automate", IMPORT_FOLDER)
        if os.path.isdir(flow_dir):
            shutil.rmtree(flow_dir)
        os.makedirs(flow_dir)
        PAGE_BY_TITLE = {p["title"]: p for p in manifest}
        used_names = set()
        for page_entry in sharepoint_pages:
            file_name = page_file_name(page_entry["title"], page_entry["id"], used_names)
            page_entry["sharepoint_url"] = f"{SITE_PATH}/SitePages/{IMPORT_FOLDER}/{file_name}"
            PAGE_URL_BY_TITLE[page_entry["title"]] = encode_url_path(page_entry["sharepoint_url"])

    for page_index, page_entry in enumerate(sharepoint_pages, start=1):
        relative_folder = normalise_relative_path(page_entry["folder"])
        html_path = os.path.join(EXPORT_DIR, relative_folder, page_entry["html_file"])
        destination_folder = os.path.join(PASTE_EXPORT_DIR, relative_folder)

        print(f"[{page_index}/{total_pages}] {page_entry['title']}")

        if not os.path.exists(html_path):
            print(f"    Skipped: content.html not found at {html_path}")
            warnings.append(f"{page_entry['title']}: content.html not found")
            continue

        try:
            os.makedirs(destination_folder, exist_ok=True)

            with open(html_path, "r", encoding="utf-8") as f:
                raw_html = f.read()

            raw_html = escape_non_xml_entities(raw_html)

            global CURRENT_ATTACHMENT_MAP
            CURRENT_ATTACHMENT_MAP = build_attachment_map(page_entry.get("attachments", []))

            wrapped_html = f"<root {NAMESPACE_DECLARATIONS}>{raw_html}</root>"
            root_element = ET.fromstring(wrapped_html)

            body_html = convert_node_to_html(root_element)
            related_pages_html = build_related_pages_html(page_entry, children_by_parent_id)

            labels = page_entry.get("labels") or []
            tags_html = f"<p><strong>Tags:</strong> {escape_html_text(', '.join(labels))}</p>" if labels else ""

            page_html = PAGE_TEMPLATE.format(
                title=escape_html_text(page_entry["title"]),
                tags=tags_html,
                body=body_html,
                related_pages=related_pages_html,
            )

            output_path = os.path.join(destination_folder, "content.html")
            with open(output_path, "w", encoding="utf-8") as f:
                f.write(page_html)

            source_images_folder = os.path.join(EXPORT_DIR, relative_folder, "images")
            if os.path.isdir(source_images_folder):
                destination_images_folder = os.path.join(destination_folder, "images")
                shutil.copytree(source_images_folder, destination_images_folder, dirs_exist_ok=True)

            if flow_dir:
                flow_pages.append(build_flow_page(page_entry, root_element, children_by_parent_id, tags_html, flow_dir))

        except Exception as e:
            print(f"    Failed to convert '{page_entry['title']}': {e}")
            warnings.append(f"{page_entry['title']}: {e}")

    converted_count = total_pages - len(warnings)
    print(f"\nDone. Converted {converted_count} of {total_pages} pages.")
    print(f"Output saved to: {PASTE_EXPORT_DIR}/")
    print()

    if flow_dir:
        write_flow_files(flow_dir, site_url, flow_pages)
        print(f"Power Automate upload folder: {flow_dir}/ ({len(flow_pages)} pages)")
        print("Drag that whole ConfluenceImport folder into your site's Site Assets")
        print("library in your browser, then follow docs/power-automate.md - try")
        print("pages_test.json (one page) before pages.json (all of them).")
        print("Not yet tried against a real SharePoint site, so check that first")
        print("test page properly before running the rest.")
        print()
        print("Or, to do it by hand instead:")
    print("For each page: open its content.html in a browser, Ctrl+A, Ctrl+C.")
    print("In SharePoint, + New Page > Blank, paste into the text web part.")
    print("Use the first line to set the page's real title, then delete it.")
    print("Wherever you see '[INSERT IMAGE HERE: ...]', use SharePoint's own")
    print("image tool to add that file from the images/ folder next to")
    print("content.html, then delete the placeholder text.")
    print("Also look out for '[UNRESOLVED LINK: ...]' and '[UNRECOGNISED")
    print("CONFLUENCE MACRO: ...]' markers and fix those up by hand too.")

    if warnings:
        print(f"\n{len(warnings)} page(s) had issues:")
        for warning in warnings:
            print(f"  - {warning}")


if __name__ == "__main__":
    main()
