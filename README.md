# PRReviewBar

A macOS menu bar app that keeps your GitHub review queue one click away, and opens
[Claude Code](https://claude.com/claude-code) on any pull request in a Terminal window.

<p align="center">
  <img src="docs/review-queue.png" width="460" alt="The PRReviewBar panel with the review queue">
</p>

The menu bar shows how many PRs wait for you. Clicking it opens a panel with three tabs:

- **To review** — open PRs where your review is requested (directly or through a team), grouped by
  repository, plus PRs you already reviewed where every one of your review threads got a reply.
  PRs from authors you star are pinned at the top.
- **My PRs** — your own open PRs with their review decision, CI state, merge conflicts and the number
  of review threads waiting for your answer.
- **Runners** *(optional)* — GitHub or Forgejo Actions jobs running on, or waiting for, one or more
  self-hosted runners, useful when a team shares a few build machines.

<p align="center">
  <img src="docs/my-prs.png" width="400" alt="The My PRs tab">
  &nbsp;
  <img src="docs/runners.png" width="400" alt="The self-hosted runner tab">
</p>

Each PR row has two buttons:

- **✨ Review with Claude** opens Terminal and runs `claude "/code-review <PR URL>"` (the prompt is configurable).
- **Terminal** opens an idle Claude Code session that knows which PR it is about and waits for your instructions.

If a clone named like the repository exists in your projects folder, the session starts there.

It also posts notifications when:

- a review is requested from you,
- all your comments on a PR you reviewed are answered,
- one of your PRs is approved, gets changes requested, fails its checks, or gets new review threads.

## Requirements

- macOS 14 Sonoma or later
- Swift 6 toolchain (Xcode 16 or later) to build
- [GitHub CLI](https://cli.github.com) installed (`brew install gh`) and signed in (`gh auth login`).
  PRReviewBar talks to GitHub only through `gh`, so it never sees or stores your token.
- [Claude Code](https://claude.com/claude-code) on your `PATH`, for the Claude buttons (optional)

## Install

Download the latest release with `gh`, unpack it into `~/Applications` and open it:

```sh
gh release download --repo dniklewicz/PRReviewBar --pattern PRReviewBar.zip --dir /tmp --clobber
ditto -x -k /tmp/PRReviewBar.zip ~/Applications
open ~/Applications/PRReviewBar.app
```

The app is ad-hoc signed, not notarized. Downloaded with `gh` it opens normally; a zip downloaded in a
browser is quarantined, and macOS refuses to open the app until you allow it in System Settings → Privacy &
Security.

Or build it from source, which needs the Swift toolchain:

```sh
git clone https://github.com/dniklewicz/PRReviewBar.git
cd PRReviewBar
./build.sh --install
```

This builds `PRReviewBar.app`, copies it to `~/Applications` and launches it. Without `--install`
the app is left in `build/`.

To start it at login, open the panel, click the gear icon and turn on **Launch at login**.

### Updates

Every few hours the app looks for a newer release on GitHub, through `gh`. By default it installs it and
relaunches; with **Install updates automatically** turned off in Settings, an **Update** button shows in
the panel instead. The update replaces the app where it is, so its folder has to be writable. A build from
source is updated too once a release with a higher version is out.

## Settings

Open the panel, click the gear icon and choose **Settings…** (⌘,).

| Setting | What it does | Default |
| --- | --- | --- |
| Starred authors | GitHub logins, separated by commas or spaces. Their PRs are pinned at the top and marked ⭐ in notifications. | none |
| Projects folder | Where your clones live. `<folder>/<repository name>` becomes the Claude session's working directory when it exists. | `~` |
| Review prompt | First prompt of a review session. `{url}` is replaced with the PR URL. | `/code-review {url}` |
| Self-hosted runners | A list of runners to follow, each a **label** (as `runs-on` names it) and a **scope**: an organization or user account, or a single repository as `owner/repo`. Leave the list empty to hide the tab. | none |
| Forgejo server, access token, login | Optional: a Forgejo server to follow besides GitHub. See [Forgejo](#forgejo). | none |

The runner queues are assembled from the active workflow runs of the repositories whose workflows mention
each label, because listing runners and their jobs needs admin rights. For an organization or user scope
those repositories are found by reading the workflow files on the default branch of each of the account's
repositories you can see, archived ones aside, and cached for six hours; a repository scope is used as is. With one runner the tab is named after its label; with several it is called **Runners** and has a
section per runner.

### Forgejo

The app can follow one Forgejo server besides GitHub: its runners, its pull requests, or both. Without a server set, it
never contacts Forgejo and nothing else changes.

1. On the server, create an access token (Settings → Applications) with **read** access to **repository**, and for pull
   requests also to **issue**. It needs nothing else.
2. In PRReviewBar's settings, enter the server's `https://` address and the token.
3. For pull requests, enter your login on that server. They join the GitHub ones in **To review** and **My PRs**, with
   the same notifications, and each PR is marked with its host's logo. Leave the login empty to follow only runners.
4. For runners, add one, choose **Forgejo**, and give its label and scope. For an owner scope the app looks at every
   repository of the owner that has Actions turned on.

`gh` can't read Forgejo, so a Claude session for such a PR is also told how to get its commits with `git fetch`.
Starred authors and ignored repositories apply to both hosts.

The token is kept in your login keychain. Because the app is ad-hoc signed, macOS may ask after an update whether
PRReviewBar may read it. If the server is on your own network, macOS also asks once for access to the local network.
Tested with Forgejo 17.

## How it works

- Review requests, reviewed PRs and your own PRs come from one GitHub GraphQL query
  (`gh api graphql`), refreshed every 5 minutes, after the Mac wakes, and on ⌘R. One refresh costs about
  60 points of the 5,000-point hourly GraphQL budget.
- The runner queues use the REST API and are refreshed every 2 minutes while they have jobs.
- Settings and what was already notified are kept in the app's `UserDefaults`. Nothing is sent anywhere
  except GitHub, through `gh`, and the Forgejo server, if you set one.
- Claude sessions are started by writing a short `.command` script to a temporary folder and opening it
  in Terminal, which needs no Automation permission. The script deletes itself when it runs.

## Development

```sh
swift build          # debug build
swift test           # unit tests
./build.sh           # release .app in build/
Scripts/make-icns.sh # regenerate Resources/AppIcon.icns from Scripts/make-icon.swift
Scripts/screenshots.sh # regenerate the screenshots in docs/
```

The screenshots show made-up data. Launching the app with `PRREVIEWBAR_DEMO` set fills the panel with it
instead of your GitHub queue, without touching your settings:

```sh
open -n --env PRREVIEWBAR_DEMO=toReview build/PRReviewBar.app   # or mine, runner
```

You can also open `Package.swift` in Xcode. Running the bare executable works, but notifications need the
app bundle that `build.sh` produces.

### Releasing

Set `CFBundleShortVersionString` in `Info.plist` to the new version, always three parts (`1.2.0`, not `1.2`),
commit, then tag and push:

```sh
git tag v1.2.0 && git push origin v1.2.0
```

The release workflow checks that the tag matches the version, builds a universal app with
`./build.sh --universal` and publishes it as `PRReviewBar.zip`, which installed apps pick up.

Issues and pull requests are welcome.

## License

[MIT](LICENSE)

The Forgejo logo is by Caesar Schinas, [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/), shown in one
color. The GitHub mark comes from [Primer Octicons](https://github.com/primer/octicons) (MIT). Both are used only to
show which host a pull request is on.
