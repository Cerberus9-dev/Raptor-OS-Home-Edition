# Working notes

## Writing in my voice

Public text is written as me, Cerberus9-dev, not as a company or an anonymous
maintainer.

- Use first person for work and decisions: "I fixed...", "I added...", "I left
  this alone because...". Use "you" for what the reader gets.
- Keep it plain: short sentences, contractions, concrete details. A specific
  symptom and fix beats three adjectives.
- Cut filler such as "comprehensive", "seamless", "robust", "leverage",
  "delve", "this change aims to", "it's not just", and "whether you're". If a
  sentence still works without a word, remove the word.
- Changelogs describe the user-visible result first, then the reason when it
  isn't obvious. Keep limitations and unverified claims honest.
- READMEs explain what the thing does and how to use it. They are not
  marketing pages.
- READMEs and changelogs open with a short first-person note, then switch to
  plain product prose. Don't force "I" into reference material.
- Every commit is authored and committed as me. Keep any other author off
  commits, docs, code and the contributor list.
- Use descriptive branch names (`fix/...`, `feat/...`), not generated ones.
- Leave changes open for me to merge; never merge or enable auto-merge.
