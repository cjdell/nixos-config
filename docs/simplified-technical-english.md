# Simplified Technical English — the style for text a human reads

`AGENTS.md` rule 36 points here, and this file owns the topic. The rule: every word you write for a person is Simplified Technical English (ASD-STE100, Issue 9). A reply to a human is prose. So is a doc, `README.md`, or a commit message. A module header, a crate README, and a recipe docstring are prose too.

Apply the rule to what you write from now on. Do not re-write text you did not have to touch. A sweep of the whole tree makes every diff unreadable, and a rewrite can change a claim. Fix the sentences you touch, as you touch them.

## The rules that bite here

| Text | Words per sentence | Voice |
| --- | --- | --- |
| A procedure: what the reader must do | 20 | active, imperative |
| A description: what a thing does, or what happened | 25 | active; the passive only when the agent is unknown or unimportant |

One topic per paragraph, and the topic sentence first. Six sentences maximum in a paragraph. Use a vertical list for a sequence or for complex information. Put the condition first: "If X, do Y."

Use only `can`, `must`, and `will`. `should`, `may`, `might`, `could`, `would`, and `shall` are not approved. These three carry the claim, so do not drop one to make a sentence shorter. Meet a word limit by splitting the sentence, never by deleting content.

Use the imperative, the infinitive, the simple present, the simple past, or the simple future. No progressive form, no `-ing` as a verb, no complex auxiliary. A past participle is allowed only as an adjective, and only from an approved verb. No contractions. Keep the subject, the verb, and the article.

Use active voice. Never invent an agent to escape the passive. If every sentence in a passage needs a subject the source never named, that passage is a procedure in disguise: reclassify it and use the imperative.

Keep a multi-word noun to three words. A cluster of four or more takes a preposition. Do not break a legal two- or three-word cluster into an `of`-chain: "the database query times" is correct, and "the times of the database queries" is heavier and no clearer.

Use one name for one thing, in every file. Spell in American English. Vary the construction: three sentences on the same frame in a row is a violation, not a neutral style choice.

Accuracy outranks vocabulary. A sentence of approved words that states something false is a worse failure than a word the dictionary rejects. Do not turn a hedge into an absolute, or a recommendation into a fact, to gain clarity.

## Words this repo uses wrongly

The dictionary approves about 900 words, each for one part of speech and one meaning. A word-list check passes text the standard rejects, so judge the part of speech, not the string.

- `check` is approved as a noun. "Check the dependencies" uses it as a verb, so it fails. Write "make sure that …", "examine …", or keep the noun: "do a check of …".
- `require` is not an approved verb, so "the required parts" fails. Write "the necessary parts", or "you must have the parts".
- A noun is not a verb unless the dictionary approves it as one. "Gate the request", "park the generation", and "pin the address" are house words, not STE verbs.
- Domain words are exempt as technical nouns and technical verbs: `flake`, `nix`, `borg`, `dnsmasq`, `sops`, a machine name, a unit name. The standard approves these by rule 1.5 and 1.12.

The house voice stays. A date, a measurement, a `Re-verify with:` line, and a pointer to the owning doc are receipts. STE does not remove a receipt.

## What is not prose

- Code, config, and everything inside a fenced block. A fenced block is a transcription of a terminal, and reformatting it falsifies the evidence.
- A command the reader runs, and a table cell with a path, a flag, or a number.
- The shape rules in rule 34. A paragraph is still one line. A line can hold up to six short sentences, so the line limit is not a sentence limit.

The standard writes procedures in uppercase. This repo does not. Keep the repo's casing, and obey the rest.

## Check your own text

`common/check-markdown.nix` (`just check-md`) checks the shape of a `.md` file. It does not check style, so the sentence count is yours to check. This counts words per sentence outside fenced blocks, on one file:

```bash
python3 - "<file>" <<'PY'
import re, sys
p = open(sys.argv[1]).read()
fence = False
for n, l in enumerate(p.split("\n"), 1):
    if re.match(r" *(`{3,}|~{3,})", l):
        fence = not fence
        continue
    if fence or not l.strip():
        continue
    s = re.sub(r"`[^`]*`", " X ", l)
    s = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", s)
    s = re.sub(r"\*\*?", " ", s)
    for sent in re.split(r"[.!?:;](?=\s|$)", s):
        w = re.findall(r"[A-Za-z0-9'’-]+", sent)
        if w and len(w) > 25:
            print(n, len(w), sent[:90])
PY
```

Measured 2026-12-15, over the 78 `.md` files in the tree: 25,754 sentences, 7,414 over 20 words, 5,127 over 25, longest 118. The worst files are `docs/follow-ups.md` (1,100 over 25), `machines/services2/STRATA.md` (433), and `machines/aibox/STRATA.md` (206). That is why no gate enforces this rule today: a gate on a tree that is 20 % non-compliant is a gate everybody ignores. Run the same script over `AGENTS.md`, `README.md`, and the `just/` files: 5,865 sentences, 102 over 25. The instruction files are not exempt either.

The way to make it a gate is the shape `just check-source-size` already uses: a named baseline, and a count that can only go down. Add it to `common/check-markdown.nix` when a finding means something. Record the baseline in that file's header. Until then, you enforce the rule in the sentence you write.

## How the change is applied

Write new text in STE. Fix a sentence when you edit the paragraph that holds it. Do not re-flow a paragraph you did not need to change. Do not open a commit whose only content is a style sweep. The reply you type follows the same rule as a doc. Short sentences, active voice, one topic per paragraph, and no hedging words such as "simply", "just", "please", or "it is worth noting".
