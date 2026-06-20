#!/usr/bin/env python3
"""Resolve a model's args_template into a safe argv list — no shell `eval`.

Reads an args_template string (argv[1]) and emits the resolved arguments as a
NUL-separated list on stdout. Substitutes only three placeholders:

    {prompt_file}  -> $PROMPT_FILE   (the spec file path)
    {output_file}  -> $OUTPUT_FILE   (a temp output path, if the CLI writes to a file)
    {prompt_text}  -> contents of $PROMPT_FILE (for CLIs that take the prompt inline)

Tokenization uses shlex (POSIX, quote-aware) but performs NO shell expansion:
no command substitution, no variable expansion, no globbing. Any shell
metacharacter in the template (outside the known placeholders) is rejected, so
a malformed or hostile registry entry cannot run arbitrary shell.

Exit codes: 0 ok · 2 usage · 3 invalid template · 4 prompt-file read error.
"""

import os
import shlex
import sys

PLACEHOLDER_NAMES = ("{prompt_file}", "{output_file}", "{prompt_text}")
DANGEROUS = set(";|&`$<>()\n\r")


def main():
    if len(sys.argv) < 2:
        sys.stderr.write("usage: resolve-args.py <args_template>\n")
        return 2
    template = sys.argv[1]

    # Validate: strip known placeholders, then ensure nothing dangerous remains.
    stripped = template
    for ph in PLACEHOLDER_NAMES:
        stripped = stripped.replace(ph, "")
    bad = sorted({c for c in stripped if c in DANGEROUS})
    if bad:
        sys.stderr.write(
            "error: args_template contains disallowed shell metacharacter(s): %s\n"
            % " ".join(repr(c) for c in bad)
        )
        sys.stderr.write(
            "  Allowed placeholders: {prompt_file} {output_file} {prompt_text}.\n"
            "  No command substitution, pipes, redirection, or variable expansion.\n"
        )
        return 3

    try:
        tokens = shlex.split(template, posix=True)
    except ValueError as exc:
        sys.stderr.write("error: cannot parse args_template: %s\n" % exc)
        return 3

    prompt_file = os.environ.get("PROMPT_FILE", "")
    output_file = os.environ.get("OUTPUT_FILE", "")
    prompt_text = None  # read lazily, only if {prompt_text} is used

    resolved = []
    for tok in tokens:
        if "{prompt_text}" in tok:
            if prompt_text is None:
                try:
                    with open(prompt_file, "r", encoding="utf-8") as fh:
                        prompt_text = fh.read()
                except OSError as exc:
                    sys.stderr.write(
                        "error: cannot read prompt file for {prompt_text}: %s\n" % exc
                    )
                    return 4
            tok = tok.replace("{prompt_text}", prompt_text)
        tok = tok.replace("{prompt_file}", prompt_file)
        tok = tok.replace("{output_file}", output_file)
        resolved.append(tok)

    # NUL-TERMINATE each token (not separate) so a `while read -r -d ''` loop in
    # bash reads the final token too — a trailing separator would be dropped.
    sys.stdout.write("".join(tok + "\0" for tok in resolved))
    return 0


if __name__ == "__main__":
    sys.exit(main())
