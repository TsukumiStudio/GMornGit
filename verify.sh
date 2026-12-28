#!/bin/sh
# 直下に project.godot を置くと取り込み先の書き出しから外れるため、一時プロジェクトで検証する。
set -eu

addon_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
godot_bin=${GODOT_BIN:-$(command -v godot 2>/dev/null || echo /Applications/Godot.app/Contents/MacOS/Godot)}
work_dir=$(mktemp -d)
export HOME="$work_dir/.home" XDG_CONFIG_HOME="$work_dir/.config" XDG_DATA_HOME="$work_dir/.data" XDG_CACHE_HOME="$work_dir/.cache"
mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_CACHE_HOME"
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
if grep -E 'ERROR:|Parse Error|Failed to load' "$editor_log"; then
	exit 1
fi

verify_log="$work_dir/verify.log"
startup_log="$work_dir/startup.log"
"$godot_bin" --headless --path "$work_dir" --script addons/gmorn_git/verify.gd -- startup > "$startup_log" 2>&1 &
startup_pid=$!
failed=0
"$godot_bin" --headless --path "$work_dir" --script addons/gmorn_git/verify.gd > "$verify_log" 2>&1 || failed=1
wait "$startup_pid" || failed=1
cat "$verify_log" "$startup_log"
test "$failed" = 0
grep -q 'GMORN GIT TEST: PASS' "$verify_log"
grep -q 'GMORN STARTUP TEST: PASS' "$startup_log"
if grep -E 'ERROR:|WARNING:|Failed to load' "$verify_log" "$startup_log"; then
	exit 1
fi

addon_copy="$work_dir/addons/gmorn_git"
sed 's/script="plugin.gd"/script="verify_editor.gd"/' "$addon_copy/plugin.cfg" > "$addon_copy/plugin.cfg.tmp"
mv "$addon_copy/plugin.cfg.tmp" "$addon_copy/plugin.cfg"
printf '%s\n' '[gd_scene format=3]' '' '[node name="VerifyScene" type="Node"]' > "$work_dir/verify_scene.tscn"
"$godot_bin" --headless --editor --path "$work_dir" --quit-after 600 > "$editor_log" 2>&1 || { cat "$editor_log"; exit 1; }
if ! grep -q 'GMORN EXPLICIT REFRESH VERIFY: PASS' "$editor_log" ||
	grep -E 'ERROR:|WARNING:|Failed to load' "$editor_log"; then
	cat "$editor_log"
	exit 1
fi
printf '%s\n' 'GMORN EXPLICIT REFRESH VERIFY: PASS'
