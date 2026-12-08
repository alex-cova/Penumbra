# GitHub live smoke test

Run on a disposable installation of Umbra's GitHub App with test identities. Record results in [progress](PROGRESS.md) under their own heading, apart from fixture results: pass, fail or not run for each line, with the date and the build's commit. Never paste a token, device code or private repository name into the record.

## Build

```bash
UMBRA_GITHUB_CLIENT_ID=<public client ID> UMBRA_GITHUB_APP_SLUG=<slug> Scripts/build-app.sh
codesign --verify --deep --strict <built app>
```

## Setup

- Two test accounts, A and B.
- A private repository owned by A with the App installed for **selected** repositories, and a second private repository left unselected.
- A repository whose owner has no installation.

## Accounts and Keychain

1. Sign in as A, then add B. Both are listed in Settings ▸ GitHub.
2. Quit and relaunch. Both accounts return with no Keychain prompt and no new sign-in.
3. In a folder with a GitHub remote, switch the sidebar account between A and B. Details never show one account's result under the other.
4. Sign out B, relaunch, and confirm B stays signed out. Sign B in again.
5. After the access token expires (or after revoking the authorization on GitHub), refresh the sidebar. Expect either a silent refresh or "Sign in again in GitHub settings".

## Repository and app access

6. Selected private repository: name, default branch, visibility, "App access: Installed".
7. Unselected private repository: an explanation with **Configure Installation…** that opens the right page. Check a personal and an organization installation.
8. Owner without an installation: **Install GitHub App…** opens the installation page.
9. `git remote add` and `git push -u` in the terminal: the remote list updates and the chosen remote stays chosen.
10. Repeat step 9 in a linked worktree.
11. Turn the network off and refresh: an offline message with **Try Again**, which works once the network is back.

## Browse and clone

Needs **Contents: read** on the App, approved on each installation.

- With no folder open, File ▸ Clone from GitHub… lists owners and repositories, including private ones.
- Open a text file: the tab is read-only. A file over 1 MiB, a symbolic link and a submodule are refused with a reason.
- Open an empty repository: it says so, and Clone still works.
- Clone over HTTPS and over SSH. The new window starts on the account used to browse.

## Publish

Needs **Administration: read and write** on the App. Use disposable names and delete the repositories on GitHub afterwards.

- Publish a local repository with commits to the test user, private. Check the visibility on GitHub, the pushed branch and its upstream, over HTTPS and over SSH.
- Publish to an organization, public.
- Repeat with an installation limited to selected repositories, and note what the sidebar says about the new repository.
- Use the name of an existing non-empty repository: nothing is pushed.
- Turn the network off after the repository appears and before the push ends, then **Resume**. No second repository is created.
- A repository with a hook asks for trust first; declining creates nothing on GitHub.

## Accessibility and appearance

12. With VoiceOver, walk Settings ▸ GitHub, the sign-in sheet and the sidebar. Every control has a name; progress and errors are announced.
13. Do the same with the keyboard only. Focus returns where it started after the sheet closes.
14. Check the three surfaces in a light and a dark theme.
