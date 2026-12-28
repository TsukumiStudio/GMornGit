@tool
extends RefCounted

## 選んだブランチの最新を取り込む。手元の変更は確認を経て消すが、コミットは捨てない。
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

## 選んだブランチの最新にし、手元の変更を消す。消すのは `confirmed` に載っているものだけ。
## 載っていない変更があれば何も動かさず `discard` に全件を返す。確認の後に増えた変更を黙って消さないため。
## `unsaved` はEditorに残る未保存の名前。ディスクには無いので、呼ぶ側が開き直して消す。
## 戻り値は {ok, message, changed, discard}。`changed` が空でなければ、失敗でもファイルは動いている。
static func update(root: String, branch: String, confirmed := PackedStringArray(), unsaved := PackedStringArray()) -> Dictionary:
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
	if current.is_empty() and _is_lost_commit(root):
		return _failed("今のコミットがどのブランチにも入っていません。先にブランチを作ってください")
	var local_ref := "refs/heads/" + branch
	var has_local: bool = _git(root, ["rev-parse", "--verify", "--quiet", local_ref]).code == 0
	# 変更を消した後で取り込めないと分かると取り返せないので、先に見る。
	if has_local and not _is_ancestor(root, local_ref, remote_ref) and not _is_ancestor(root, remote_ref, local_ref):
		return _failed("手元の「%s」に、リモートと枝分かれしたコミットがあります。取り込まずに止めました" % branch)

	# gitは1つのブランチを2つの作業フォルダで同時に開けない。
	if current != branch:
		var user := _worktree_using(root, local_ref)
		if not user.is_empty():
			var advice := "最新にするには、そちらのフォルダのプロジェクトを開いてください。" if DirAccess.dir_exists_absolute(user) \
				else "このフォルダは見つかりません。もう使わないなら、git worktree prune で使用中の記録を消せます。"
			return _failed("「%s」は別のフォルダで使用中です。\n%s\n\n%s" % [branch, user, advice])
	var in_the_way := _untracked_in_the_way(root, remote_ref)
	var target := local_ref if has_local and _is_ancestor(root, remote_ref, local_ref) else remote_ref
	var removed := PackedStringArray()
	var kept := PackedStringArray()
	var removed_changes := PackedStringArray()
	for path: String in _removed_submodules(root, target):
		var changes := _changes_inside(root, path)
		if changes.precious:
			kept.append(path)
		else:
			removed.append(path)
			removed_changes.append_array(changes.paths)
	var discard := PackedStringArray()
	for path: String in _local_changes(root) + in_the_way + removed_changes + unsaved:
		if not kept.has(path):
			discard.append(path)
	for path: String in discard:
		if not confirmed.has(path):
			return {"ok": false, "message": "", "changed": PackedStringArray(), "discard": discard}
	var touched := discard.duplicate()
	var before: String = _git(root, ["rev-parse", "HEAD"]).out.strip_edges()
	# 残したまま取り込むと、同じ場所に普通のファイルが入るときにgitが断る。
	# cleanは記録にあるサブモジュールを消さないので、先に索引から外す。索引は次のresetで戻る。
	var tidied := {"code": 0}
	if not removed.is_empty():
		touched.append_array(removed)
		_git(root, PackedStringArray(["--literal-pathspecs", "rm", "--cached", "--force", "--quiet", "--ignore-unmatch", "--"]) + removed)
		tidied = _git(root, PackedStringArray(["--literal-pathspecs", "clean", "-ffdx", "--quiet", "--"]) + removed)
	var reset := _git(root, ["reset", "--hard", "--quiet"])
	if reset.code != 0:
		return _failed("手元の変更を破棄できませんでした", reset, touched)
	if tidied.code != 0:
		return _failed("外されたサブモジュールのフォルダを消せませんでした", tidied, touched)
	if not in_the_way.is_empty():
		var cleaned := _git(root, PackedStringArray(["--literal-pathspecs", "clean", "--force", "--quiet", "--"]) + in_the_way)
		if cleaned.code != 0:
			return _failed("手元の変更を破棄できませんでした", cleaned, touched)
	if current != branch:
		var switched := _git(root, ["switch", branch] if has_local else ["switch", "-c", branch, "--track", "%s/%s" % [REMOTE, branch]])
		if switched.code != 0:
			return _failed("「%s」に切り替えられませんでした" % branch, switched, touched)
	var merged := _git(root, ["merge", "--ff-only", remote_ref])
	for path: String in _git(root, ["diff", "--name-only", "--no-renames", before, "HEAD"]).out.split("\n", false):
		if not touched.has(path):
			touched.append(path)
	if merged.code != 0:
		return _failed("取り込めませんでした", merged, touched)

	var left := PackedStringArray()
	var targets := PackedStringArray()
	var dirty := _changed_paths(root)
	for entry: Dictionary in _submodules(root):
		if entry.state == " " and not dirty.has(entry.path):
			continue
		if entry.state != "-" and _is_lost_commit(root.path_join(entry.path)):
			left.append(entry.path)
			continue
		targets.append(entry.path)
		if not touched.has(entry.path):
			touched.append(entry.path)
	if not targets.is_empty():
		var updated := _git(root, PackedStringArray(["submodule", "update", "--init", "--recursive", "--force", "--"]) + targets)
		if updated.code != 0:
			return _failed("本体は最新ですが、サブモジュールを合わせられませんでした", updated, touched)
	var message := "「%s」はもう最新です" % branch if touched.is_empty() else "「%s」を最新にしました" % branch
	if not left.is_empty():
		message += "\nどのブランチにも無いコミットがあるサブモジュールはそのままです: " + ", ".join(left)
	if not removed.is_empty():
		message += "\n外されたサブモジュールのフォルダを消しました: " + ", ".join(removed)
	if not kept.is_empty():
		message += "\n外されたサブモジュールですが、ほかに無いコミットか別のリポジトリが中にあるので残しました: " + ", ".join(kept)
	return {"ok": true, "message": message, "changed": touched, "discard": PackedStringArray()}

static func _failed(message: String, result := {}, changed := PackedStringArray()) -> Dictionary:
	var detail := String(result.get("out", "")).strip_edges()
	return {"ok": false, "message": message if detail.is_empty() else message + "\n\n" + detail,
		"changed": changed, "discard": PackedStringArray()}

static func _changed_paths(root: String) -> PackedStringArray:
	return _git(root, ["diff", "--name-only", "--no-renames", "HEAD"]).out.split("\n", false)

## 最新化で消える、追跡中のファイルとサブモジュールの変更。
static func _local_changes(root: String) -> PackedStringArray:
	var submodules := {}
	for entry: Dictionary in _submodules(root):
		submodules[entry.path] = entry.state
	var result := PackedStringArray()
	for path: String in _changed_paths(root):
		if submodules.get(path, "-") == "-" or not _is_lost_commit(root.path_join(path)):
			result.append(path)
	return result

## まだgitに入れていない新しいファイルは残す。取り込む中身と同じ場所にあるものだけは、どけないと取り込めない。
static func _untracked_in_the_way(root: String, remote_ref: String) -> PackedStringArray:
	var untracked: PackedStringArray = _git(root, ["ls-files", "--others", "--exclude-standard"]).out.split("\n", false)
	var result := PackedStringArray()
	if untracked.is_empty():
		return result
	var incoming := {}
	for path: String in _git(root, ["ls-tree", "-r", "--name-only", remote_ref]).out.split("\n", false):
		incoming[path] = true
	for path: String in untracked:
		if incoming.has(path):
			result.append(path)
	return result

## `target` の記録に無いのに、フォルダが残っているサブモジュール。前の最新化で残ったものも含む。
static func _removed_submodules(root: String, target: String) -> PackedStringArray:
	var recorded := _gitlinks(root, ["ls-tree", "-r", target])
	var candidates := _gitlinks(root, ["ls-files", "--stage"])
	# 中にリポジトリがある未追跡のフォルダは、末尾に / が付いて1行で出る。
	for path: String in _git(root, ["ls-files", "--others", "--exclude-standard"]).out.split("\n", false):
		if path.ends_with("/"):
			candidates.append(path.trim_suffix("/"))
	var result := PackedStringArray()
	for path: String in candidates:
		if not recorded.has(path) and _is_own_submodule(root, path):
			result.append(path)
	return result

## 利用者が自分でcloneしたものや、サブモジュールから作った別の作業フォルダ（worktree）と見分ける。
static func _is_own_submodule(root: String, path: String) -> bool:
	var dirs: PackedStringArray = _git(root.path_join(path),
		["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"]).out.split("\n", false)
	var git_dir: String = _git(root, ["rev-parse", "--path-format=absolute", "--git-dir"]).out.strip_edges()
	return dirs.size() == 3 and dirs[0] == root.path_join(path) and dirs[1] == dirs[2] and dirs[1].begins_with(git_dir + "/modules/")

## サブモジュールのフォルダごと消すと失われるもの。`paths` は確認すれば消してよい変更と新しいファイル。
## `precious` なら、確認しても消してはいけないコミットかリポジトリが中にある。
static func _changes_inside(root: String, path: String) -> Dictionary:
	var dir := root.path_join(path)
	var result := {"precious": _is_lost_commit(dir), "paths": PackedStringArray()}
	# 除外設定のファイルも一緒に消えるので、一覧に出す。
	for file: String in _changed_paths(dir) + _git(dir, ["ls-files", "--others"]).out.split("\n", false):
		if file.ends_with("/"):
			result.precious = true
		result.paths.append(path.path_join(file))
	for nested: String in _gitlinks(dir, ["ls-files", "--stage"]):
		if _is_own_submodule(dir, nested):
			var inside := _changes_inside(dir, nested)
			result.precious = result.precious or inside.precious
			for file: String in inside.paths:
				result.paths.append(path.path_join(file))
		elif FileAccess.file_exists(dir.path_join(nested).path_join(".git")) or DirAccess.dir_exists_absolute(dir.path_join(nested).path_join(".git")):
			result.precious = true
	return result

## `args` の一覧のうち、サブモジュールとして記録されたパス。
static func _gitlinks(root: String, args: PackedStringArray) -> PackedStringArray:
	var result := PackedStringArray()
	for line: String in _git(root, args).out.split("\n", false):
		if line.begins_with("160000 "):
			result.append(line.get_slice("\t", 1))
	return result

## そのブランチを開いている作業フォルダ（worktree）。無ければ空。
static func _worktree_using(root: String, local_ref: String) -> String:
	var path := ""
	for line: String in _git(root, ["worktree", "list", "--porcelain"]).out.split("\n", false):
		if line.begins_with("worktree "):
			path = line.trim_prefix("worktree ").strip_edges()
		elif line.strip_edges() == "branch " + local_ref:
			return path
	return ""

static func _is_lost_commit(root: String) -> bool:
	return _git(root, ["for-each-ref", "--contains", "HEAD", "refs/heads", "refs/remotes", "refs/tags"]).out.strip_edges().is_empty()

static func _is_ancestor(root: String, older: String, newer: String) -> bool:
	return _git(root, ["merge-base", "--is-ancestor", older, newer]).code == 0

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
