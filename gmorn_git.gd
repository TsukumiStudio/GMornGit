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

static func inspect(root: String) -> Dictionary:
	var found := {"behind": {}, "stale": {}}
	var top := _git(root, ["rev-parse", "--show-toplevel", "--show-prefix"])
	if top.code != 0 or top.out.split("\n", false).size() != 1:
		return found
	root = top.out.strip_edges()
	for entry: Dictionary in _submodules(root):
		if entry.state not in ["-", "+"]:
			continue
		var path: String = entry.path
		var recorded := _git(root, ["rev-parse", "--verify", "HEAD:" + path])
		if recorded.code != 0 or _git(root, ["--literal-pathspecs", "diff", "--cached", "--quiet", "HEAD", "--", path]).code != 0:
			continue
		var dir := root.path_join(path)
		var revision: String = recorded.out.strip_edges()
		if not _can_checkout(root, entry):
			continue
		if entry.state == "-" or _is_behind(dir, revision):
			found.behind[path] = revision
	var removed := _removed_submodules(root, "HEAD", true)
	for path: String in removed:
		var changes := _changes_inside(root, path, true)
		if not changes.precious and changes.paths.is_empty():
			found.stale[path] = removed[path]
	return found

static func _can_checkout(root: String, entry: Dictionary) -> bool:
	if entry.state == "U":
		return false
	var path: String = entry.path
	if entry.state == "-":
		# 未初期化でも同じ場所に別の作業フォルダが置かれていることがある。
		var dir := root.path_join(path)
		if FileAccess.file_exists(dir):
			return false
		return not DirAccess.dir_exists_absolute(dir) or (DirAccess.get_files_at(dir).is_empty() and DirAccess.get_directories_at(dir).is_empty())
	return not _module_dir(root, path).is_empty() and not _changes_inside(root, path).precious

static func _is_behind(dir: String, recorded: String) -> bool:
	var status := _git(dir, ["status", "--porcelain", "--ignore-submodules=none", "--untracked-files=all"])
	if status.code != 0 or not status.out.is_empty():
		return false
	if _git(dir, ["cat-file", "-e", recorded + "^{commit}"]).code != 0:
		_git(dir, ["fetch", "-q", "--no-recurse-submodules", REMOTE])
	return _is_ancestor(dir, "HEAD", recorded)

static func sync_confirmed(root: String, confirmed: Dictionary) -> PackedStringArray:
	# 確認を開いた後の編集や、別の版に対する承認の使い回しを避ける。
	var current := inspect(root)
	var errors := PackedStringArray()
	for path: String in current.stale:
		var module: String = current.stale[path]
		if module.is_empty() or confirmed.stale.get(path) != module:
			continue
		if OS.move_to_trash(root.path_join(path)) != OK:
			errors.append("ゴミ箱へ移せませんでした: " + path)
		elif OS.move_to_trash(module) != OK:
			errors.append("ゴミ箱へ移せませんでした: " + module)
	var targets := PackedStringArray()
	for path: String in current.behind:
		if confirmed.behind.get(path) == current.behind[path]:
			targets.append(path)
	if not targets.is_empty():
		var result := _update_submodules(root, targets, false)
		if result.code != 0:
			errors.append("記録の版へ合わせられませんでした: " + result.out.strip_edges())
	return errors

static func _update_submodules(root: String, targets: PackedStringArray, discard: bool) -> Dictionary:
	var args := PackedStringArray(["--literal-pathspecs", "submodule", "update", "--init", "--recursive", "--checkout"])
	if discard:
		args.append("--force")
	args.append("--")
	return _git(root, args + targets)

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
	# 外されたサブモジュールのフォルダ自体は利用者の変更ではないので、中に変更があるときだけ、その中身を確認する。
	var discard := PackedStringArray()
	for path: String in _local_changes(root) + in_the_way + removed_changes + unsaved:
		if not kept.has(path) and not removed.has(path) and not discard.has(path):
			discard.append(path)
	for path: String in discard:
		if not confirmed.has(path):
			return {"ok": false, "message": "", "changed": PackedStringArray(), "discard": discard}
	var touched := discard + removed
	var before: String = _git(root, ["rev-parse", "HEAD"]).out.strip_edges()
	# 残したまま取り込むと、同じ場所に普通のファイルが入るときにgitが断る。
	# cleanは記録にあるサブモジュールを消さないので、先に索引から外す。索引は次のresetで戻る。
	var tidied := {"code": 0}
	if not removed.is_empty():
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
	var discard_targets := PackedStringArray()
	var dirty := _changed_paths(root)
	for entry: Dictionary in _submodules(root):
		if entry.state == " " and not dirty.has(entry.path):
			continue
		if not _can_checkout(root, entry):
			left.append(entry.path)
			continue
		# 確認していない場所で、取り込み中に増えた変更を強制的に消さない。
		if discard.has(entry.path):
			discard_targets.append(entry.path)
		else:
			targets.append(entry.path)
		if not touched.has(entry.path):
			touched.append(entry.path)
	for force: bool in [false, true]:
		var paths := discard_targets if force else targets
		if paths.is_empty():
			continue
		var updated := _update_submodules(root, paths, force)
		if updated.code != 0:
			return _failed("本体は最新ですが、サブモジュールを合わせられませんでした", updated, touched)
	var message := "「%s」はもう最新です" % branch if touched.is_empty() else "「%s」を最新にしました" % branch
	if not left.is_empty():
		message += "\n安全に切り替えられないサブモジュールはそのままです: " + ", ".join(left)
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
static func _removed_submodules(root: String, target: String, untracked_only := false) -> Dictionary:
	var tree := _git(root, ["ls-tree", "-r", target])
	var index := _git(root, ["ls-files", "--stage"])
	if tree.code != 0 or index.code != 0:
		return {}
	var recorded := _gitlinks(tree.out)
	var candidates := _gitlinks(index.out)
	if untracked_only:
		recorded.append_array(candidates)
		candidates = PackedStringArray()
	# 中にリポジトリがある未追跡のフォルダは、末尾に / が付いて1行で出る。
	for path: String in _git(root, ["ls-files", "--others", "--exclude-standard"]).out.split("\n", false):
		if path.ends_with("/"):
			candidates.append(path.trim_suffix("/"))
	var result := {}
	for path: String in candidates:
		if recorded.has(path):
			continue
		var module := _module_dir(root, path)
		if not module.is_empty():
			result[path] = module
	return result

## 利用者が自分でcloneしたものや、サブモジュールから作った別の作業フォルダ（worktree）と見分ける。
static func _module_dir(root: String, path: String) -> String:
	var sub := _git(root.path_join(path),
		["rev-parse", "--path-format=absolute", "--show-toplevel", "--git-dir", "--git-common-dir"])
	var parent := _git(root, ["rev-parse", "--absolute-git-dir"])
	if sub.code != 0 or parent.code != 0:
		return ""
	var dirs: PackedStringArray = sub.out.split("\n", false)
	if dirs.size() != 3 or dirs[0] != root.path_join(path) or dirs[1] != dirs[2]:
		return ""
	return dirs[1] if dirs[1].begins_with(parent.out.strip_edges() + "/modules/") else ""

## サブモジュールのフォルダごと消すと失われるもの。`paths` は確認すれば消してよい変更と新しいファイル。
## `precious` なら、確認しても消してはいけないコミットかリポジトリが中にある。
static func _changes_inside(root: String, path: String, trash_module := false) -> Dictionary:
	var dir := root.path_join(path)
	var result := {"precious": _is_lost_commit(dir), "paths": PackedStringArray()}
	# 起動時は管理領域も移す。手元の枝や退避、別の作業ツリーの参照を切らない。
	if trash_module:
		var staged := _git(dir, ["diff", "--cached", "--quiet", "HEAD"])
		var local := _git(dir, ["rev-list", "-1", "--all", "--not", "--remotes"])
		var trees := _git(dir, ["worktree", "list", "--porcelain"])
		if staged.code != 0 or local.code != 0 or not local.out.is_empty() or trees.code != 0 or trees.out.count("worktree ") != 1:
			result.precious = true
	var diff := _git(dir, ["diff", "--name-only", "--no-renames", "--ignore-submodules=none", "HEAD"])
	var others := _git(dir, ["ls-files", "--others"])
	var index := _git(dir, ["ls-files", "--stage"])
	if diff.code != 0 or others.code != 0 or index.code != 0:
		result.precious = true
		return result
	# 除外設定のファイルも一緒に消えるので、一覧に出す。
	for file: String in diff.out.split("\n", false) + others.out.split("\n", false):
		if file.ends_with("/"):
			result.precious = true
		result.paths.append(path.path_join(file))
	for nested: String in _gitlinks(index.out):
		if not _module_dir(dir, nested).is_empty():
			var inside := _changes_inside(dir, nested, trash_module)
			result.precious = result.precious or inside.precious
			for file: String in inside.paths:
				result.paths.append(path.path_join(file))
		elif FileAccess.file_exists(dir.path_join(nested).path_join(".git")) or DirAccess.dir_exists_absolute(dir.path_join(nested).path_join(".git")):
			result.precious = true
	return result

static func _gitlinks(text: String) -> PackedStringArray:
	var result := PackedStringArray()
	for line: String in text.split("\n", false):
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
	var refs := _git(root, ["for-each-ref", "--contains", "HEAD", "refs/heads", "refs/remotes", "refs/tags"])
	return refs.code != 0 or refs.out.strip_edges().is_empty()

static func _is_ancestor(root: String, older: String, newer: String) -> bool:
	return _git(root, ["merge-base", "--is-ancestor", older, newer]).code == 0

## state は `git submodule status` の先頭1文字（' ' 一致、'+' 記録と違う、'-' 未取得、'U' 衝突）。
static func _submodules(root: String) -> Array[Dictionary]:
	var entries: Array[Dictionary] = []
	var status := _git(root, ["submodule", "status"])
	if status.code != 0:
		return entries
	for line: String in status.out.split("\n", false):
		if line.is_empty() or line[0] not in [" ", "+", "-", "U"]:
			continue
		var start := line.find(" ", 1) + 1
		if start <= 1 or start >= line.length():
			continue
		# パス自体に括弧があっても、末尾の版の説明だけを外す。
		var path := line.substr(start)
		if line[0] in [" ", "+"] and path.ends_with(")") and path.contains(" ("):
			path = path.left(path.rfind(" ("))
		entries.append({"state": line[0], "path": path})
	return entries

static func _git(dir: String, args: PackedStringArray) -> Dictionary:
	var output := []
	var code := OS.execute("git", PackedStringArray(["-C", dir, "-c", "core.quotePath=false", "-c", "submodule.recurse=false"]) + args, output, true)
	return {"code": code, "out": "" if output.is_empty() else String(output[0])}
