#!/usr/bin/env bash
set -euo pipefail

exec python3 - "$@" <<'PY'
import argparse
from collections import Counter
import html
import os
import re
import sys
import tempfile
import uuid
from pathlib import Path
from urllib.parse import quote, unquote


def fail(message):
    print(f"Errore: {message}", file=sys.stderr)
    raise SystemExit(2)


parser = argparse.ArgumentParser(
    description=(
        "Analizza un log Quarto e propone rinomina sicura dei file in posts/, "
        "aggiornamento dei collegamenti e conversione .md in .qmd."
    )
)
parser.add_argument("log", help="file di log prodotto dal rendering Quarto")
parser.add_argument("--root", default=".", help="radice del progetto (default: .)")
parser.add_argument(
    "--apply",
    action="store_true",
    help="applica le modifiche; senza questa opzione mostra solo l'anteprima",
)
args = parser.parse_args()

root = Path(args.root).resolve()
posts = root / "posts"
log_path = Path(args.log).resolve()

if not root.is_dir():
    fail(f"cartella progetto non trovata: {root}")
if not posts.is_dir():
    fail(f"cartella articoli non trovata: {posts}")
if not log_path.is_file():
    fail(f"file di log non trovato: {log_path}")

try:
    log_text = log_path.read_text(encoding="utf-8", errors="replace")
except OSError as error:
    fail(f"impossibile leggere il log: {error}")

log_text = unquote(html.unescape(log_text)).replace("\\", "/")
log_lines = log_text.splitlines()


def files_below(directory):
    for current, dirs, names in os.walk(directory, followlinks=False):
        dirs[:] = sorted(
            name
            for name in dirs
            if name not in {".git", ".quarto", "_freeze", "site_libs", "node_modules"}
        )
        for name in sorted(names):
            path = Path(current) / name
            if path.is_file() and not path.is_symlink():
                yield path


post_files = list(files_below(posts))
rename_map = {}
diagnostics = []
current_diagnostic = None
warning_pattern = re.compile(
    r"warning: profile-pass skipped (.+?): Error: (.*)"
)
source_location_pattern = re.compile(r"╭─\[\s*(.+?):\d+:\d+\s*\]")
source_line_pattern = re.compile(r"^\s*\d+\s*│\s*(.*)$")

for line in log_lines:
    warning = warning_pattern.search(line)
    if warning:
        current_diagnostic = {
            "path": warning.group(1).strip(),
            "reason": warning.group(2).strip(),
            "source_lines": [],
        }
        diagnostics.append(current_diagnostic)
        continue

    if current_diagnostic is None:
        continue

    location = source_location_pattern.search(line)
    if location:
        current_diagnostic["path"] = location.group(1).strip()
        continue

    source_line = source_line_pattern.search(line)
    if source_line:
        current_diagnostic["source_lines"].append(source_line.group(1))


def project_path(log_path_value):
    normalized = log_path_value.replace("\\", "/")
    marker = "/posts/"
    if marker in normalized:
        relative = normalized.split(marker, 1)[1]
        candidate = posts / relative
    else:
        candidate = Path(log_path_value)
        if not candidate.is_absolute():
            candidate = root / candidate
    return candidate.resolve()


def clean_target_name(source):
    stem, suffix = os.path.splitext(source.name)
    clean_stem = re.sub(r"[^A-Za-z0-9]", "", stem) or "file"
    return source.with_name(clean_stem + suffix)

for diagnostic in diagnostics:
    if "Spaces in link targets" not in diagnostic["reason"]:
        continue

    referring_file = project_path(diagnostic["path"])
    for source_line in diagnostic["source_lines"]:
        for match in re.finditer(r"!?\[[^]]*\]\(([^)]+)\)", source_line):
            target_text = match.group(1).strip().strip("<>")
            target_path = unquote(target_text.split("#", 1)[0].split("?", 1)[0])
            if not any(character.isspace() for character in target_path):
                continue
            candidate = (referring_file.parent / target_path).resolve()
            if not candidate.is_file():
                candidate = (posts / target_path.lstrip("/")).resolve()
            if not candidate.is_file() or not candidate.is_relative_to(posts):
                print(
                    f"Avviso: destinazione con spazi non trovata: {target_text} "
                    f"(citata in {diagnostic['path']})"
                )
                continue
            if candidate not in rename_map:
                rename_map[candidate] = clean_target_name(candidate)

for source in post_files:
    if source.suffix.lower() == ".md" and source not in rename_map:
        rename_map[source] = source.with_suffix(".qmd")

destinations = {}
conflicts = []
sources = set(rename_map)
for source, target in rename_map.items():
    if target in destinations:
        conflicts.append(f"{source} e {destinations[target]} -> {target}")
    destinations[target] = source
    if target.exists() and target not in sources:
        conflicts.append(f"{source} -> {target} (destinazione già esistente)")

if conflicts:
    print("Conflitti di nome: nessun file verrà modificato.", file=sys.stderr)
    for conflict in conflicts:
        print(f"  {conflict}", file=sys.stderr)
    raise SystemExit(2)

text_suffixes = {
    ".css", ".csv", ".htm", ".html", ".js", ".json", ".md", ".qmd",
    ".r", ".R", ".toml", ".txt", ".xml", ".yaml", ".yml",
}
excluded_dirs = {".git", ".quarto", "_freeze", "site_libs", "node_modules"}
markdown_pattern = re.compile(r"<em\b[^>]*>(.*?)</em\s*>", re.IGNORECASE | re.DOTALL)
text_changes = {}
link_change_count = 0
em_change_count = 0

for source in files_below(root):
    if source.suffix not in text_suffixes:
        continue
    if source.resolve() == log_path:
        continue
    try:
        original = source.read_text(encoding="utf-8")
    except UnicodeDecodeError:
        print(f"Avviso: file non UTF-8 ignorato: {source.relative_to(root)}")
        continue
    except OSError as error:
        fail(f"impossibile leggere {source}: {error}")

    updated = original

    for old_path, new_path in rename_map.items():
        old_relative = old_path.relative_to(root).as_posix()
        new_relative = new_path.relative_to(root).as_posix()
        old_from_document = os.path.relpath(old_path, source.parent).replace(os.sep, "/")
        new_from_document = os.path.relpath(new_path, source.parent).replace(os.sep, "/")
        variants = {
            old_relative: new_relative,
            "/" + old_relative: "/" + new_relative,
            old_from_document: new_from_document,
            "/" + old_from_document: "/" + new_from_document,
        }
        for old, new in list(variants.items()):
            if old:
                variants[quote(old, safe="/")] = quote(new, safe="/")

        for old in sorted(variants, key=len, reverse=True):
            if old in updated:
                updated = updated.replace(old, variants[old])
                link_change_count += 1

    if source.is_relative_to(posts) and source.suffix.lower() in {".md", ".qmd"}:
        updated, count = markdown_pattern.subn(r"*\1*", updated)
        em_change_count += count

    if updated != original:
        text_changes[rename_map.get(source, source)] = updated

print(f"Log analizzato: {log_path}")
print(f"Diagnostiche dei file: {len(diagnostics)}")
for reason, count in sorted(Counter(d["reason"] for d in diagnostics).items()):
    print(f"  {reason}: {count}")
print(f"File collegati con spazi nel nome da rinominare: {sum(p.suffix.lower() != '.md' for p in rename_map)}")
for source, target in rename_map.items():
    if source.suffix.lower() != ".md":
        print(f"  Rinomina: {source.relative_to(root)} -> {target.relative_to(root)}")
print(f"File .md in posts/ da convertire in .qmd: {sum(p.suffix.lower() == '.md' for p in post_files)}")
print(f"File di testo con collegamenti o enfasi da aggiornare: {len(text_changes)}")
print(f"Collegamenti testuali da aggiornare: {link_change_count}")
print(f"Tag <em> da convertire in Markdown: {em_change_count}")

if not args.apply:
    print("Anteprima soltanto: riesegui con --apply per applicare le modifiche.")
    raise SystemExit(0)

staged = {}
moved = []
try:
    for source in rename_map:
        temporary = source.with_name(f".q2fix-{uuid.uuid4().hex}")
        os.rename(source, temporary)
        staged[source] = temporary

    for source, target in rename_map.items():
        temporary = staged[source]
        if target.exists():
            raise FileExistsError(f"destinazione comparsa durante l'operazione: {target}")
        os.rename(temporary, target)
        moved.append((source, target))

    written = []
    try:
        for target, content in text_changes.items():
            mode = target.stat().st_mode
            with tempfile.NamedTemporaryFile(
                mode="w",
                encoding="utf-8",
                newline="",
                dir=target.parent,
                prefix=".q2fix-",
                delete=False,
            ) as temporary_file:
                temporary_path = Path(temporary_file.name)
                temporary_file.write(content)
                temporary_file.flush()
                os.fsync(temporary_file.fileno())
            os.chmod(temporary_path, mode)
            os.replace(temporary_path, target)
            written.append(target)
    except Exception:
        print(
            "Errore durante l'aggiornamento dei contenuti; "
            "le rinomine già completate restano applicate.",
            file=sys.stderr,
        )
        raise
except Exception as error:
    print(f"Operazione interrotta: {error}", file=sys.stderr)
    raise SystemExit(1)

print("Modifiche applicate.")
PY
