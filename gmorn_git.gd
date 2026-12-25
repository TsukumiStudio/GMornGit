@tool
extends RefCounted

## 選んだブランチの最新を取り込む。早送りだけを行い、手元の変更・コミットは捨てない。
## Editorに依存しないので、使い捨てのリポジトリで検証できる。

const REMOTE := "origin"

static func branches(root: String) -> PackedStringArray:
	var result := PackedStringArray()
	var refs := _git(root, ["for-each-ref", "--format=%(refname)", "refs/remotes/" + REMOTE])
	if refs.code == 0:
		for line: String in refs.out.split("\n", false):
			var name := line.trim_prefix("refs/remotes/%s/" % REMOTE).strip_edges()
			if name != "HEAD":
				result.append(name)
	return result

static func default_branch(root: String) -> String:
	var head := _git(root, ["symbolic-ref", "--short", "refs/remotes/%s/HEAD" % REMOTE])
	return head.out.strip_edges().trim_prefix(REMOTE + "/") if head.code == 0 else "main"

## {ok, message, changed}。`changed` はリポジトリの根からの、中身が変わったパス。
static func update(root: String, branch: String) -> Dictionary:
	var top := _git(root, ["rev-parse", "--show-toplevel"])
	if top.code != 0:
		return _failed("gitのリポジトリが見つかりません", top)
	root = top.out.strip_edges()
	var remote_ref := "refs/remotes/%s/%s" % [REMOTE, branch]
	var fetched := _git(root, ["fetch", "--prune", "--no-recurse-submodules", REMOTE])
	if fetched.code != 0:
		return _failed("最新の情報を取れませんでした", fetched)
	if _git(root, ["rev-parse", "--verify", "--quiet", remote_ref]).code != 0:
		return _failed("ブランチ「%s」がリモートにありません" % branch)
	var current: String = _git(root, ["branch", "--show-current"]).out.strip_edges()
	# どのブランチにも無いコミットから離れると、探し出せなくなる。
	if current.is_empty() and _git(root, ["for-each-ref", "--contains", "HEAD", "refs/heads", "refs/remotes"]).out.strip_edges().is_empty():
		return _failed("今のコミットがどのブランチにも入っていません。先にブランチを作ってください")
	var local_ref := "refs/heads/" + branch
	var has_local: bool = _git(root, ["rev-parse", "--verify", "--quiet", local_ref]).code == 0
	# 切り替えた後で取り込めないと分かると半端に止まるので、先に見る。
	if has_local and not _is_ancestor(root, local_ref, remote_ref) and not _is_ancestor(root, remote_ref, local_ref):
		return _failed("手元の「%s」に、リモートと枝分かれしたコミットがあります。取り込まずに止めました" % branch)
	var synced_before := {}
	for entry: Dictionary in _submodules(root):
		if entry.state == " ":
			synced_before[entry.path] = true
	var before: String = _git(root, ["rev-parse", "HEAD"]).out.strip_edges()
	if current != branch:
		var switched := _git(root, ["switch", branch] if has_local else ["switch", "-c", branch, "--track", "%s/%s" % [REMOTE, branch]])
		if switched.code != 0:
			return _failed("「%s」に切り替えられませんでした。手元の変更は残っています" % branch, switched)
	var merged := _git(root, ["merge", "--ff-only", remote_ref])
	if merged.code != 0:
		return _failed("取り込めませんでした。手元の変更は残っています", merged)
	var left := PackedStringArray()
	var targets := PackedStringArray()
	for entry: Dictionary in _submodules(root):
		if entry.state == "-" or (entry.state == "+" and (synced_before.has(entry.path) or _is_behind(root, entry.path))):
			targets.append(entry.path)
		elif entry.state != " ":
			left.append(entry.path)
	if not targets.is_empty():
		var updated := _git(root, PackedStringArray(["submodule", "update", "--init", "--recursive", "--"]) + targets)
		if updated.code != 0:
			return _failed("本体は最新ですが、サブモジュールを合わせられませんでした", updated)
	var changed: PackedStringArray = _git(root, ["diff", "--name-only", before, "HEAD"]).out.split("\n", false)
	for path: String in targets:
		if not changed.has(path):
			changed.append(path)
	var message := "「%s」はもう最新です" % branch if changed.is_empty() else "「%s」を最新にしました（%d件）" % [branch, changed.size()]
	if not left.is_empty():
		message += "\n作業中のサブモジュールはそのままです: " + ", ".join(left)
	return {"ok": true, "message": message, "changed": changed}

## 設定はEditorがメモリに持ち、古いまま書き戻しうる。アドオンも動いている物は入れ替わらない。
static func needs_restart(changed: PackedStringArray) -> bool:
	for path: String in changed:
		if path.get_file() == "project.godot" or path.begins_with("addons/") or path.contains("/addons/"):
			return true
	return false

static func _failed(message: String, result := {}) -> Dictionary:
	var detail := String(result.get("out", "")).strip_edges()
	return {"ok": false, "message": message if detail.is_empty() else message + "\n\n" + detail, "changed": PackedStringArray()}

static func _is_ancestor(root: String, older: String, newer: String) -> bool:
	return _git(root, ["merge-base", "--is-ancestor", older, newer]).code == 0

## 記録より古いだけで、手元の変更も無いサブモジュールか。
static func _is_behind(root: String, path: String) -> bool:
	var sub := root.path_join(path)
	if not _git(sub, ["status", "--porcelain", "--untracked-files=no"]).out.strip_edges().is_empty():
		return false
	var recorded: String = _git(root, ["rev-parse", "HEAD:" + path]).out.strip_edges()
	if _git(sub, ["cat-file", "-e", recorded + "^{commit}"]).code != 0:
		_git(sub, ["fetch", "-q", REMOTE])
	return _is_ancestor(sub, "HEAD", recorded)

## state は `git submodule status` の先頭1文字（' ' 一致、'+' 記録と違う、'-' 未取得、'U' 衝突）。
static func _submodules(root: String) -> Array[Dictionary]:
	var entries: Array[Dictionary] = []
	for line: String in _git(root, ["submodule", "status"]).out.split("\n", false):
		if line.length() > 42:
			entries.append({"state": line[0], "path": line.substr(42).get_slice(" (", 0).strip_edges()})
	return entries

static func _git(dir: String, args: PackedStringArray) -> Dictionary:
	var output := []
	var code := OS.execute("git", PackedStringArray(["-C", dir, "-c", "core.quotePath=false"]) + args, output, true)
	return {"code": code, "out": "" if output.is_empty() else String(output[0])}
