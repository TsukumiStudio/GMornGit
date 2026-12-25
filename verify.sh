#!/bin/sh
# 直下に project.godot を置くと取り込み先の書き出しから外れるため、一時プロジェクトで検証する。
set -eu

addon_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
godot_bin=${GODOT_BIN:-$(command -v godot 2>/dev/null || echo /Applications/Godot.app/Contents/MacOS/Godot)}
work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT

mkdir -p "$work_dir/addons/gmorn_git"
cp "$addon_dir"/*.gd "$addon_dir"/*.tscn "$addon_dir"/plugin.cfg "$work_dir/addons/gmorn_git/"

cat > "$work_dir/project.godot" <<'PROJECT'
config_version=5

[application]

config/name="GMornGit Verify"
config/features=PackedStringArray("4.7")

[editor_plugins]

enabled=PackedStringArray("res://addons/gmorn_git/plugin.cfg")
PROJECT

editor_log="$work_dir/editor.log"
"$godot_bin" --headless --editor --path "$work_dir" --quit > "$editor_log" 2>&1
if grep -E 'SCRIPT ERROR:|Parse Error|Failed to load' "$editor_log"; then
	exit 1
fi

verify_log="$work_dir/verify.log"
"$godot_bin" --headless --path "$work_dir" --script addons/gmorn_git/verify.gd > "$verify_log" 2>&1 || true
cat "$verify_log"
grep -q 'GMORN GIT VERIFY: PASS' "$verify_log"
! grep -q 'SCRIPT ERROR:' "$verify_log"
