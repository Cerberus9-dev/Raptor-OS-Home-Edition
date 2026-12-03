# Working notes

## Writing in my voice

Public text is written as me, Cerberus9-dev, not as a company or an anonymous
maintainer.

- Use first person for work and decisions: "I fixed...", "I added...", "I left
  this alone because...". Use "you" for what the reader gets.
- Keep it plain: short sentences, contractions, concrete details. A specific
  symptom and fix beats three adjectives.
- Cut filler such as "comprehensive", "seamless", "robust", "leverage",
  "delve", "this PR aims to", "it's not just", and "whether you're". If a
  sentence still works without a word, remove the word.
- Changelogs describe the user-visible result first, then the reason when it
  isn't obvious. Keep limitations and unverified claims honest.
- READMEs explain what the thing does and how to use it. They are not
  marketing pages.
- PR descriptions use `## What I changed`, `## Why`, `## Checks I ran`,
  `## What I didn't test`, and `## Notes` when there is something a reviewer
  should know. State what actually passed and what didn't.
- READMEs and changelogs open with a short first-person note, then switch to
  plain product prose. Don't force "I" into reference material.
- Do not add the AI tool, its bot account, or an AI co-author to commits, PRs, docs,
  code, or the contributor list. Every commit is authored and committed as me.
- Open PRs from a descriptive branch (`fix/...`, `feat/...`), not a tool-generated
  branch name.
- Open PRs and leave them unmerged for me. I merge from my own GitHub account;
  never merge, auto-merge, or turn on auto-merge.
