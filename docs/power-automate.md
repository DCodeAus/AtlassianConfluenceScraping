# Setting Up Power Automate for SharePoint Automation: A First-Time Guide

Real SharePoint page automation (the Microsoft Graph API route) needs an Entra ID app registration, which needs admin rights or an admin's one-time consent - not something every account can get. Power Automate's own SharePoint connector runs under your normal signed-in permissions instead of a separate app registration, so it's worth trying as a way around that wall. Nothing in this guide has been confirmed working against a real tenant yet - this is "how to find out," not a guaranteed fix.

## What you need before starting

1. **A Microsoft 365 account with access to Power Automate.** This is usually already included if you have Microsoft 365 through work - no separate purchase needed for the basic flows this guide uses.
2. **Edit access to the SharePoint site** you want to eventually create pages on - the same access you already use browsing it normally.
3. **Patience for Part 3.** Parts 1 and 2 below are quick and safe. Part 3 (actually creating the pages) is a set-it-up-once flow, but nobody has run it against a real tenant yet - try it on one page first, as it says, and budget time for some back-and-forth.

---

## Part 1: Create a flow and test the connection

This is the actual test of whether this whole approach is even possible for you - if you get blocked here, everything past this point is moot.

### Step 1: Go to Power Automate

Open `make.powerautomate.com` in a browser and sign in with your normal work account. No install needed, it's entirely web-based.

### Step 2: Create a new flow

1. Click **Create** in the left-hand menu.
2. Choose **Instant cloud flow**.
3. Give it a name (e.g. "SharePoint test"), then pick **Manually trigger a flow** as the trigger.
4. Click **Create**.

This gives you a flow with just one step (the manual trigger) that you run on demand by clicking a button - nothing runs automatically yet.

### Step 3: Add the SharePoint action

1. Click **+ New step**.
2. In the search box, type **SharePoint**.
3. From the list of SharePoint actions, pick **Send an HTTP request to SharePoint**. (Not "Get items," not "Create item" - this specific one, since it's the one that lets you call SharePoint's own REST API directly.)

### Step 4: The actual test - signing in

The first time you add this action, it'll ask you to create a **connection** - sign in with your normal work account the same way you would to open SharePoint in a browser.

**This is the real test.** Watch what happens:

- **If it connects cleanly** - no extra prompts, no warnings - you're through the gate that blocks the Entra ID app registration route. Move on to Part 2 below.
- **If you see a "needs admin approval" or similar screen** - this path is blocked the same way the Entra ID route was. See Troubleshooting below.

### Step 5: Fill in a harmless test call

Once connected, fill in the action's fields with something read-only, so this first real test can't accidentally change anything:

| Field | Value |
|---|---|
| Site Address | Your SharePoint site's URL |
| Method | `GET` |
| Uri | `_api/web/title` |

### Step 6: Run it

1. Save the flow (top right).
2. Click **Test** → **Manually** → **Test**, then trigger it (there'll be a "Run flow" button once it's waiting).
3. Once it finishes, click into the run's details and look at what the **Send an HTTP request to SharePoint** step actually returned.

**If it comes back with your site's real title** (not an error), the connector genuinely works under your identity - real progress. If it returns a permission error instead, note the exact error message, that's useful for figuring out what's actually blocked.

---

## Part 2: Confirm it's not a fluke

Before trusting this, try one more read-only call against a different endpoint, just to make sure Part 1 wasn't a one-off:

| Field | Value |
|---|---|
| Site Address | Same site URL |
| Method | `GET` |
| Uri | `_api/web/lists?$filter=Title eq 'Site Pages'` |

Run it the same way. If this also comes back with real data (not an error) about your site's Site Pages library, you're on solid ground to attempt Part 3.

---

## Part 3: Create the pages with a flow

**Not yet tried against a real SharePoint site.** Everything the script produces is checked by the automatic tests, but nobody has run this flow on a real tenant yet. Each stage below says what success looks like - stop at the first one that doesn't match, and [raise an issue](https://github.com/DCodeAus/AtlassianConfluenceScraping/issues) with the exact error text (site address taken out).

The hard part of creating a SharePoint page is its content format. `confluence_sharepoint_paste` builds that for you, so the flow itself is a short loop. For each page it:

- copies a blank page you made by hand
- saves the content into the copy
- publishes it

### Stage 1: Make the upload folder

Run the SharePoint script as usual, but this time answer the new question with your site's address. Copy it from the browser while you're on the site, e.g. `https://contoso.sharepoint.com/sites/Team`:

```
.\confluence_sharepoint_paste.ps1
```
or
```
python confluence_sharepoint_paste.py
```

You still get the copy-paste files, exactly as before. You also get `power_automate\ConfluenceImport\` inside the output folder, which holds:

- `pages.json`: every page, with its title and content ready to save
- `pages_test.json`: the same, but just the first page, for trying this out
- one folder per page (named after its page id) with the images and attachments it uses

In those pages, images are real images and links between imported pages are real links. They already point at where everything will be once it's uploaded. Anything that can't be linked keeps the same `[UNRESOLVED LINK: ...]` / `[INSERT IMAGE HERE: ...]` markers as the copy-paste files: links to pages that aren't going to SharePoint, and images from another space or never saved.

### Stage 2: Get SharePoint ready (once)

All in the browser, with your normal access.

1. **Upload the folder.** Go to your site, then **Settings (gear) → Site contents → Site Assets**. Drag the whole `ConfluenceImport` folder in, so you end up with `Site Assets/ConfluenceImport/pages.json` and the page folders next to it.
2. **Make a folder for the pages.** In **Site contents → Site Pages**, choose **+ New → Folder** and call it exactly `ConfluenceImport`. The imported pages go in here, so they can never overwrite one of the site's existing pages, such as its home page.
3. **Make the template page.** **+ New → Page → Blank**, name it exactly `Confluence-import-template`, leave it empty, and **Publish**. It must be in Site Pages itself, not inside the `ConfluenceImport` folder. The flow copies this page for every imported page.

**Success looks like:** `Site Pages` shows a `ConfluenceImport` folder and a `Confluence-import-template` page, and `Site Assets/ConfluenceImport` has `pages.json` in it.

### Stage 3: Build the flow

Create a new **Instant cloud flow** with **Manually trigger a flow** (Part 1, Step 2 has the clicks). Give the steps below the exact names shown. The expressions refer to steps by name, with spaces turned into underscores. Rename a step with its **...** menu.

**Trigger: ask which file to use.** On the trigger, **+ Add an input → Text**, called `File`. When you run the flow you'll type `pages_test.json` or `pages.json` here.

**Step `Get pages file`.** SharePoint action **Get file content using path**:

| Field | Value |
|---|---|
| Site Address | your site |
| File Path | use the folder icon to browse to `Site Assets/ConfluenceImport/pages_test.json`, then replace `pages_test.json` at the end with the trigger's **File** value |
| Infer Content Type | Yes |

**Step `Pages`.** **Data Operation → Compose**, Inputs set to this expression (the **fx** button):

```
json(body('Get_pages_file'))
```

This is the one step most likely to need adjusting. "Get file content" doesn't always hand the file back in the same form. If the test run in Stage 4 fails here:

- The error says `json` **expects a string**: the file has already been read as JSON, so use just `body('Get_pages_file')`.
- The output shows `$content-type` and `$content`: the file came back encoded, so use `json(base64ToString(body('Get_pages_file')?['$content']))`.

**Step `For each page`.** **Control → Apply to each**, over this expression:

```
outputs('Pages')?['pages']
```

In its **Settings**, turn **Concurrency control** on and set it to **1**, so pages are made one at a time. SharePoint slows down or rejects lots of changes made at once.

Inside the loop, add these five **Send an HTTP request to SharePoint** steps, in this order. Every one uses your site as **Site Address**, plus this header:

| Header | Value |
|---|---|
| `Accept` | `application/json;odata=nometadata` |

| Step name | Method | Uri (all expressions) | Extra |
|---|---|---|---|
| `Copy template` | `POST` | `items('For_each_page')?['copy_uri']` | |
| `Find page` | `GET` | `items('For_each_page')?['item_uri']` | |
| `Check out` | `POST` | `_api/sitepages/pages(@{body('Find_page')?['Id']})/checkoutpage` | |
| `Save content` | `POST` | `_api/sitepages/pages(@{body('Find_page')?['Id']})/savepage` | Header `Content-Type`: `application/json;odata=nometadata`. **Body**: expression `items('For_each_page')?['save_body']` |
| `Publish` | `POST` | `_api/sitepages/pages(@{body('Find_page')?['Id']})/publish` | |

Here's what each one does:

1. **Copy template** makes the new page, a copy of your template, at the address the script chose. If the page is already there from an earlier run, it's replaced.
2. **Find page** looks up the new page's number.
3. **Check out**, **Save content** and **Publish** are how SharePoint's own editor saves a page: open it for editing, save the title and content, publish.

Save the flow.

### Stage 4: Try one page

Run the flow (**Test → Manually**) and type `pages_test.json` for **File**.

**Success looks like:** every step shows a green tick, and **Site Pages → ConfluenceImport** has one new page. Open it and check:

- the title is the Confluence page's title
- headings, lists and tables look right, and so do code blocks (they show as plain preformatted text)
- **images show up.** This is the part most likely to differ from tenant to tenant. If SharePoint has stripped them, the files are still in Site Assets, so add them with SharePoint's own image tool and [raise an issue](https://github.com/DCodeAus/AtlassianConfluenceScraping/issues) so the script can be changed.
- links to other imported pages point at `.../SitePages/ConfluenceImport/...`. They only work once those pages exist, after Stage 5.

If a step fails, open it in the run history. **Outputs** shows SharePoint's own error message, and Troubleshooting below covers the likely ones.

### Stage 5: Run everything

Run the flow again with `pages.json`. It takes a few seconds per page. Each page is five requests to SharePoint, and Power Automate has a daily limit on requests that depends on your licence. With hundreds of pages a run may stop partway, or slow right down. If it does, run it again the next day.

Running it again is safe: each page is replaced, not duplicated. To skip pages already done, change the loop's input to skip that many first. For example, this starts at the 201st page:

```
skip(outputs('Pages')?['pages'], 200)
```

**Careful:** a re-run replaces pages, including any you've edited by hand since. Finish the import before tidying pages up.

### Cleaning up

Once you're happy, you can delete `Site Assets/ConfluenceImport/pages.json` and `pages_test.json`. Keep the page folders, because the pages' images live there. Also delete the `Confluence-import-template` page, and the flow itself. To undo a test completely, delete the `ConfluenceImport` folder in Site Pages.

---

## Troubleshooting

**"Needs admin approval" at Step 4 of Part 1**
This path's blocked the same way the Entra ID route was. Whoever administers your Microsoft 365 tenant would need to approve the Power Automate connector's access, which may or may not be a smaller ask than the original Entra ID app registration - worth asking, since Power Automate is often already broadly used and pre-approved in a tenant even when custom app registrations aren't.

**Part 1 works, but `Copy template` fails with "Access denied"**
Reading (`GET`) and writing (`POST`) can be gated separately - some accounts can read more than they can change. Check with whoever manages the site whether you have "Edit" / "Contribute" or higher there, not just "Read".

**`Copy template` fails with "File Not Found" or "does not exist"**
- Check the template page is named exactly `Confluence-import-template`.
- Check it's in Site Pages itself, not in a folder.
- Check you made the `ConfluenceImport` folder in Site Pages (Stage 2).
- Check you gave the script the right site. `pages.json`'s `site_url` and `template_page` say what it used.

**`Copy template` fails with an error about `@a1` or a parameter**
SharePoint didn't accept the request in the form the script wrote it. Raise an issue with the error text.

**`Check out` fails because the page is checked out to someone**
Someone has that page open for editing, maybe you in another tab. Close it (or discard the checkout from Site Pages) and run again.

**`Save content` fails with a 400 error**
SharePoint didn't like the page content. Raise an issue with the error text. It helps to compare with a page SharePoint made itself: make a page by hand, then read its stored content back with a `GET` to `_api/sitepages/pages(<its number>)?$select=CanvasContent1`.

**The page saves, but looks empty or wrong**
Same as above: compare with a hand-made page's `CanvasContent1` and raise an issue with what you see.

**The run stops partway with "Rate limit" / 429 errors**
SharePoint or Power Automate is asking you to slow down. The flow already retries each request a few times by itself. If it still stops, wait a while (or until tomorrow), then carry on with the `skip(...)` trick in Stage 5.

**None of this seems worth the effort**
That's a completely reasonable conclusion. The `confluence_sharepoint_paste` copy-paste workflow already documented in [Getting pages into SharePoint](sharepoint.md) works today, with no tenant-specific fiddling - Power Automate is only worth pursuing if you're migrating enough pages that automating page creation specifically would save real time over that.

---

## Quick reference

| Task | Where |
|---|---|
| Create a flow | `make.powerautomate.com` → Create → Instant cloud flow |
| The actual gate-test | Adding a connection to "Send an HTTP request to SharePoint" |
| Safe read-only test | `GET` to `_api/web/title` |
| Make the upload folder | `confluence_sharepoint_paste` with your site address → `power_automate/ConfluenceImport` |
| Upload it | Drag `ConfluenceImport` into Site Assets |
| One-time setup | `ConfluenceImport` folder + `Confluence-import-template` page in Site Pages |
| Try one page | Run the flow with `pages_test.json` |
| Do the rest | Run the flow with `pages.json` (safe to re-run) |
