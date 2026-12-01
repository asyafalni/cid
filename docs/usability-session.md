# Watching people use cid (roadmap U11)

One hour, three engineers, one at a time. They use cid on a dataset they already
know while you watch and say nothing. What they stumble on goes to the top of the
roadmap's Tier U. This page is everything the person running it needs: who to
ask, what to set up, the six tasks, what to say, and what to write down.

## Who

Three engineers who load or train on data every week and have used Hugging Face's
dataset pages, and if possible one who has used DVC. Not anyone who built cid,
read its docs, or watched a demo of it. A session each, not a group: people copy
each other.

## Before they arrive

- A cid server they can reach, on the build you want judged, holding **a dataset
  they know**, imported with at least two releases (`deploy/import-tags.sh` brings
  a DVC or Git LFS repository in with its tags). The demo's street photos will do
  if nothing real is ready, but a real dataset finds more.
- One file in it you can name for task 1, and one change between its two newest
  releases you know of, for task 2.
- Their machine with `cid` installed and their SSH key known to the server (their
  GitLab key, or one added on the SSH keys page), so the session does not start
  with setup. Check with `cid clone` yourself, from their account if you can.
- The dashboard open on the server's home page, signed in as them.
- A way to record the screen and their voice, with their permission, or a second
  person writing notes. Notes are enough.

## What you say

Read this, and then nothing else that helps:

> We're testing the tool, not you. There are no wrong moves: if something is
> confusing, that's what we're here to find. Please think out loud: say what you're
> looking for, what you expect to happen, and what surprises you. I won't help
> during the tasks, because I won't be there when you use it for real; if you're
> stuck for a while I'll move us on. You can stop at any time.

During the tasks, the only things you may say:

- "What are you looking for?" or "What did you expect there?" when they go quiet.
- "Let's move on." after about five minutes stuck on one task.
- Nothing else. Not "it's under Browse", not "nearly".

## The six tasks

Hand each over on a card, one at a time. The words are deliberately not cid's
(no "release", "compare", "subset"), so they show whether people find the words.

1. **Find one thing.** "There's a file called `<name>` somewhere on this server.
   Open it and tell me what's in it." (Do not name the dataset: since 2026-12-01 the
   search dialog finds a file by its path across datasets.) *Watch:* whether they
   open search (`/` or Ctrl K) or hunt dataset by dataset, the Files group, Browse
   or Files, the drawer.
2. **What's new.** "Something changed in this dataset recently. Tell me what." *Watch:*
   whether they find the release history and compare, and whether they read the
   change correctly.
3. **Get part of it.** "Put only the `<split or class>` part of it on your machine,
   so you could train on it." *Watch:* "Use this", the subset picker, whether the
   copied command works as pasted, how long the download takes.
4. **Is it any good?** "Would you trust these labels for training? Why?" *Watch:*
   Health, the class balance, overlays in Browse, the item drawer.
5. **Give it to someone else.** "A colleague needs this in their Python notebook
   with no setup. What do you send them?" *Watch:* the `datasets` and AI agent tabs,
   tokens, whether they reach for a clone instead.
6. **Say what it is for.** (Someone who produces data, on a file dataset of theirs.)
   "Someone new opens this dataset tomorrow. Make sure they know what it is for and
   what they may do with it." *Watch:* whether they find that the card is a
   `CARD.md` they push (the empty card says so on a file dataset's page), the
   `## Purpose` and `## License` headings, and whether the licence then shows on the
   home page's License filter.

Ten minutes each at most. If they finish early, ask "Is there anything you'd want
to do with this dataset that you couldn't?"

## What to write down

For each task, on one line each:

| | |
|---|---|
| Done? | yes, with help, or no |
| Time | to done, or to "let's move on" |
| First place they looked | the tab, box or button they went to first |
| Wrong turns | each place they went that did not help, in order |
| Words that failed | any label, button or message they misread or skipped |
| What they said | their words, verbatim, when surprised, pleased or annoyed |

After the tasks, three questions, their answers verbatim:

1. "What was the hardest part?"
2. "What would you miss, compared with how you work now?"
3. "Would you use this for your own datasets? Why or why not?"

## Afterwards

Within a day, while it is fresh:

- For each stumble seen **twice or more**, write one line in `docs/roadmap.md`,
  Tier U, at the top: what they tried, what happened, and the person's own words.
- A stumble seen once goes in a list below it, to watch for in the next session.
- Do not fix anything between the three sessions: the second and third person
  show whether the first one's stumble was theirs or the tool's.
- Delete recordings once the notes are written, unless the person agreed to keep
  them.
