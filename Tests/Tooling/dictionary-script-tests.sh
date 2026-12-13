#!/usr/bin/env bash
# vox-add-dictionary の scripts/dictionary.py を合成データで検査する。
set -euo pipefail

project_root="$(cd "$(dirname "$0")/../.." && pwd)"
script="$project_root/.agents/skills/vox-add-dictionary/scripts/dictionary.py"
temporary_root="$(mktemp -d "${TMPDIR:-/tmp}/vox-dictionary-script-tests.XXXXXX")"
trap 'rm -rf "$temporary_root"' EXIT
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
pass_count=0
pass() { pass_count=$((pass_count + 1)); }
contains() { [[ "$1" == *"$2"* ]] || fail "$3: expected '$2' in: $1"; }
lacks() { [[ "$1" != *"$2"* ]] || fail "$3: unexpected '$2' in: $1"; }
mode_of() { python3 -c 'import os, sys; print(format(os.lstat(sys.argv[1]).st_mode & 0o777, "o"))' "$1"; }

data="$temporary_root/data"
mkdir -p "$data"
cat >"$data/history.jsonl" <<'JSONL'
{"schema_version":1,"raw_text":"ゾルテックでひみつのほんぶんを書く","inserted":true}
{"schema_version":1,"raw_text":"ゾルテックとクワイエルを並べる","inserted":true}
{"schema_version":1,"raw_text":"ゾルテックにクワイエルーを足す","inserted":true}
{"schema_version":1,"raw_text":"クワイエルとピンゴラとピンゴラ、ソロ","inserted":true}
not json
{"schema_version":1,"raw_text":null}
JSONL
printf 'zoltech zoltech Zoltech quiel pingola pingola blorf blorf blorf a\n' >"$data/typed.txt"
printf 'ピンゴラ\tpingola\nクワイエル\tquiel\n' >"$data/dictionary.tsv"

# suggest: 語と件数、長音のまとめ、英字の対応、登録済みの印。本文は出さない。
out="$(python3 "$script" suggest --dir "$data" --typed "$data/typed.txt")"
contains "$out" '| ゾルテック | 3 | zoltech | 3 |' 'suggest counts and maps'
contains "$out" '| クワイエル / クワイエルー | 3 | quiel | 1 | 一部（クワイエル） |' 'suggest merges long vowel'
contains "$out" '| ピンゴラ | 2 | pingola | 2 | 済 |' 'suggest marks registered'
contains "$out" '| blorf | 3 |' 'suggest lists typed words without katakana'
lacks "$out" 'ソロ' 'suggest honours default min-count'
lacks "$out" 'ひみつ' 'suggest hides body text'
lacks "$out" '書く' 'suggest hides body text'
lacks "$out" '| a |' 'suggest drops one-letter words'
pass
out="$(python3 "$script" suggest --dir "$data" --min-count 1)"
contains "$out" '| ソロ | 1 |' 'suggest honours --min-count'
pass
err="$(python3 "$script" suggest --dir "$temporary_root/missing" 2>&1)" && fail 'suggest without history must fail'
lacks "$err" "$temporary_root" 'errors do not print the storage path'
err="$(python3 "$script" suggest --dir "$data" --typed "$temporary_root/none.txt" 2>&1)" \
  && fail 'suggest with a missing --typed file must fail'
lacks "$err" "$temporary_root" 'errors do not print the --typed path'
lacks "$err" 'Traceback' '--typed errors are handled'
pass

# add: 無ければテンプレート付きで 0600 で作る。テンプレートは DictionaryStore.swift と同じ文面。
fresh="$temporary_root/fresh"
python3 "$script" add --dir "$fresh" $'ゾルテック\tzoltech' $'ソロ\t' >/dev/null
[[ "$(mode_of "$fresh/dictionary.tsv")" == 600 ]] || fail 'add creates 0600'
[[ "$(mode_of "$fresh")" == 700 ]] || fail 'add creates the directory as 0700'
swift_template="$(perl -0ne 'print $1 if /static let template = """\n(.*?)\n\s*"""/s' \
  "$project_root/Sources/VoxApp/Settings/DictionaryStore.swift" | perl -pe 's/^    //; s/\\t/\t/g')"
[[ -n "$swift_template" ]] || fail 'template not found in DictionaryStore.swift'
expected="$swift_template"$'\n'$'ゾルテック\tzoltech\nソロ\t'
[[ "$(<"$fresh/dictionary.tsv")" == "$expected" ]] || fail 'add writes the same template as the app'
pass

# add: タブ 1 つ、左辺あり、# で始まらない。1 つでも不正なら何も書かない。
before="$(<"$fresh/dictionary.tsv")"
line_separator="$(python3 -c 'print("\u2028", end="")')"
for bad in 'タブなし' $'a\tb\tc' $'\tempty-left' $'#コメント\tx' $'改\n行\tx' $'  \tx' \
  "改${line_separator}行"$'\tx' $'右\t改\r'; do
  if python3 "$script" add --dir "$fresh" $'クワイエル\tquiel' "$bad" 2>/dev/null; then
    fail "add must reject: $bad"
  fi
done
[[ "$(<"$fresh/dictionary.tsv")" == "$before" ]] || fail 'rejected add must not write'
pass

# add: 既存の左辺と、引数どうしの重複は行番号つきで拒否する。
err="$(python3 "$script" add --dir "$fresh" $'ゾルテック\tother' 2>&1)" && fail 'duplicate must fail'
contains "$err" '7 行目' 'duplicate reports the line number'
if python3 "$script" add --dir "$fresh" $'ピンゴラ\ta' $'ピンゴラ\tb' 2>/dev/null; then
  fail 'duplicate arguments must fail'
fi
# 「ガ」と「カ + 結合濁点」は本体（Swift の String）では同じ左辺。
decomposed="$(python3 -c 'print("\u30ab\u3099", end="")')"
if python3 "$script" add --dir "$fresh" $'ガ\ta' "$decomposed"$'\tb' 2>/dev/null; then
  fail 'canonically equal left sides must be duplicates'
fi
[[ "$(<"$fresh/dictionary.tsv")" == "$before" ]] || fail 'duplicate add must not write'
pass

# add: 既存ファイルは末尾に追記するだけ。改行で終わらないファイルは行を分ける。権限は 0600 にする。
kept="$temporary_root/kept"
mkdir -p "$kept"
printf '# 手で書いたメモ\nフー\tfoo\n壊れた行' >"$kept/dictionary.tsv"
chmod 644 "$kept/dictionary.tsv"
exec 3<"$kept/dictionary.tsv"
python3 "$script" add --dir "$kept" $'ピンゴラ\tpingola' >/dev/null
[[ "$(cat <&3)" == $'# 手で書いたメモ\nフー\tfoo\n壊れた行' ]] || fail 'add modified the original inode'
exec 3<&-
[[ "$(<"$kept/dictionary.tsv")" == $'# 手で書いたメモ\nフー\tfoo\n壊れた行\nピンゴラ\tpingola' ]] \
  || fail 'add appends without rewriting other lines'
[[ "$(mode_of "$kept/dictionary.tsv")" == 600 ]] || fail 'add sets 0600 on an existing file'
pass

# 置換直前に失敗しても元の内容を維持し、一時ファイルを残さない。
python3 - "$script" "$kept" 2>"$temporary_root/replace-error" <<'PY'
import os
from pathlib import Path
import runpy
import sys

script, directory = sys.argv[1:]
path = Path(directory) / "dictionary.tsv"
before = path.read_bytes()


def reject_replace(source, destination):
    temporary = Path(source)
    assert temporary.parent == path.parent and Path(destination) == path
    assert temporary.stat().st_mode & 0o777 == 0o600
    assert temporary.read_bytes() == before + b"new\tentry\n"
    raise OSError(5, "synthetic failure")


os.replace = reject_replace
sys.argv = [script, "add", "--dir", directory, "new\tentry"]
try:
    runpy.run_path(script, run_name="__main__")
except SystemExit as error:
    assert error.code == 1
else:
    raise AssertionError("add ignored a failed replacement")
assert path.read_bytes() == before
assert list(path.parent.iterdir()) == [path]
PY
contains "$(<"$temporary_root/replace-error")" 'synthetic failure' 'add reports the replacement failure'
pass

# add: 64KiB を超えるなら書かない。リンクは辿らない。
large="$temporary_root/large"
mkdir -p "$large"
perl -e 'print "#" x 65530, "\n"' >"$large/dictionary.tsv"
if python3 "$script" add --dir "$large" $'ピンゴラ\tpingola' 2>/dev/null; then
  fail 'add must keep the file within 64KiB'
fi
linked="$temporary_root/linked"
mkdir -p "$linked"
ln -s "$kept/dictionary.tsv" "$linked/dictionary.tsv"
if python3 "$script" add --dir "$linked" $'ソロ\tsolo' 2>/dev/null; then
  fail 'add must not follow a symbolic link'
fi
hard="$temporary_root/hard"
mkdir -p "$hard"
ln "$fresh/dictionary.tsv" "$hard/dictionary.tsv"
if python3 "$script" add --dir "$hard" $'ソロ別\tsolo' 2>/dev/null; then
  fail 'add must reject hard links'
fi
rm "$hard/dictionary.tsv"
fifo="$temporary_root/fifo"
mkdir -p "$fifo"
mkfifo "$fifo/dictionary.tsv"
if python3 "$script" list --dir "$fifo" 2>/dev/null; then
  fail 'a FIFO must be rejected without waiting'
fi
pass

# list: 登録済みの行だけを「左 → 右」で。コメントは出さず、壊れた行は行番号で知らせる。
out="$(python3 "$script" list --dir "$kept")"
contains "$out" 'フー → foo' 'list shows entries'
contains "$out" 'ピンゴラ → pingola' 'list shows appended entries'
contains "$out" '3 行目' 'list reports broken lines'
lacks "$out" 'メモ' 'list hides comments'
out="$(python3 "$script" list --dir "$fresh")"
contains "$out" 'ソロ → （削除）' 'list shows empty right side as deletion'
pass

# corrections: 編集前後の短い置換だけを数え、本文・旧形式・挿入・削除・全文置換は出さない。
cat >>"$data/history.jsonl" <<'JSONL'
{"edited":true,"raw_text":"非公開の原文","cleaned_text":"ゾルテックで松尾を確認","inserted_text":"zoltechで末尾を確認"}
{"edited":true,"cleaned_text":"ひみつの松尾を確認","inserted_text":"ひみつの末尾を確認"}
{"edited":false,"cleaned_text":"語の松尾","inserted_text":"語の末尾"}
{"edited":1,"cleaned_text":"語の松尾","inserted_text":"語の末尾"}
{"edited":true,"raw_text":"語の松尾","inserted_text":"語の末尾"}
{"edited":true,"cleaned_text":null,"inserted_text":"語の末尾"}
{"edited":true,"cleaned_text":"語の松尾","inserted_text":null}
{"edited":true,"cleaned_text":"語の松尾","inserted_text":"語の"}
{"edited":true,"cleaned_text":"語の","inserted_text":"語の末尾"}
{"edited":true,"cleaned_text":"全文","inserted_text":"秘密"}
{"edited":true,"cleaned_text":"全文。","inserted_text":"秘密。"}
{"edited":true,"cleaned_text":"文の長い置換","inserted_text":"文のabcdefghijklmnop"}
{"edited":true,"cleaned_text":"文の句点。","inserted_text":"文の句点！"}
{"edited":true,"cleaned_text":"文のガ","inserted_text":"文のカ\u3099"}
[]
JSONL
out="$(python3 "$script" corrections --dir "$data")"
[[ "$out" == $'松尾\t末尾\t2\nゾルテック\tzoltech\t1' ]] || fail 'corrections must print only pairs and counts'
out="$(python3 "$script" corrections --dir "$data" --min-count 2)"
[[ "$out" == $'松尾\t末尾\t2' ]] || fail 'corrections honours --min-count'
pass

# sessions: エージェントへの入力履歴から誤変換の対を出す。音声らしい発話の語の読みが、打鍵でよく打つ語に似ているもの。
sessions="$temporary_root/sessions"
mkdir -p "$sessions"
cat >"$sessions/claude.jsonl" <<'JSONL'
{"display":"えっと、なんか山川でブロフィンとトレスを使う。ちょっとゾルテックも見て","timestamp":1789473600000}
{"display":"えっと、なんか ゾルテック の設定をちょっと直して。ひみつのほんぶん","timestamp":1789473600000}
{"display":"えっと、なんか zoltech をそのまま話した。ちょっと待って","timestamp":1789473600000}
{"display":"yamakawa yamakawa yamakawa yamakawa yamakawa の設定","timestamp":1789473600000}
{"display":"blorfin blorfin blorfin blorfin blorfin を動かす","timestamp":1789473600000}
{"display":"trex trex trex trex trex を入れる","timestamp":1789473600000}
{"display":"zoltech zoltech zoltech zoltech zoltech トレス表示","timestamp":1789473600000}
{"display":"トレス トレス トレス トレス トレス の表示","timestamp":1789473600000}
JSONL
printf '' >"$sessions/codex.jsonl"
printf 'ゾルテック\tzoltech\n' >"$sessions/dictionary.tsv"
out="$(python3 "$script" sessions --dir "$sessions" --claude "$sessions/claude.jsonl" --codex "$sessions/codex.jsonl")"
contains "$out" '| 山川 | yamakawa | 1 | 5 | 一致 |' 'sessions pairs a kanji misrecognition by reading'
contains "$out" '| ブロフィン | blorfin | 1 | 5 | 一致 |' 'sessions joins words split by the tokenizer'
contains "$out" '| ゾルテック | zoltech | 2 | 5 | 一致 | 済 |' 'sessions marks registered pairs'
lacks "$out" '| トレス |' 'sessions skips words that also appear in typed messages'
lacks "$out" '| zoltech | zoltech' 'sessions skips the correct spelling itself'
lacks "$out" 'ひみつ' 'sessions hides body text'
lacks "$out" 'ほんぶん' 'sessions hides body text'
pass
printf '{"display":"えっと、なんか トレクス の件をちょっと","timestamp":1789473600000}\n' >>"$sessions/claude.jsonl"
out="$(python3 "$script" sessions --dir "$sessions" --claude "$sessions/claude.jsonl" --codex "$sessions/codex.jsonl")"
contains "$out" '| トレクス | trex | 1 | 5 | 一致 |' 'sessions reads x as ks'
pass
cat >>"$sessions/claude.jsonl" <<'JSONL'
{"display":"pix pix pix pix pix と zen3.5 zen3.5 zen3.5 zen3.5 zen3.5","timestamp":1789473600000}
{"display":"えっと、なんか ピス で ZN3.5 を動かすのをちょっと","timestamp":1789473600000}
JSONL
out="$(python3 "$script" sessions --dir "$sessions" --claude "$sessions/claude.jsonl" --codex "$sessions/codex.jsonl")"
contains "$out" '| ピス | pix | 1 | 5 | 近い |' 'sessions accepts a short reading close to the spelling'
contains "$out" '| ZN3.5 | zen3.5 | 1 | 5 | 一致 |' 'sessions reads letters and digits by their spelling'
pass
printf '{"display":"えっと、なんか トレ の件をちょっと","timestamp":1789473600000}\n' >>"$sessions/claude.jsonl"
out="$(python3 "$script" sessions --dir "$sessions" --claude "$sessions/claude.jsonl" --codex "$sessions/codex.jsonl" --min-typed 6)"
lacks "$out" 'yamakawa' 'sessions honours --min-typed'
lacks "$out" '| トレ |' 'sessions needs three sounds for a near match'
pass
err="$(python3 "$script" sessions --dir "$sessions" --claude "$temporary_root/none" --codex "$temporary_root/none2" 2>&1)" \
  && fail 'sessions without history must fail'
lacks "$err" "$temporary_root" 'errors do not print the storage path'
pass

printf 'dictionary-script-tests: %d passed\n' "$pass_count"
