extends SceneTree

## ［最新化］の取り込みを、使い捨てのgitリポジトリで見る。

const GIT := preload("res://addons/gmorn_git/gmorn_git.gd")

var _base := ""

func _initialize() -> void:
	call_deferred("_run")

func _run() -> void:
	# サブモジュールをローカルのパスから取るために要る。
	OS.set_environment("GIT_ALLOW_PROTOCOL", "file")
	_base = ProjectSettings.globalize_path("res://.godot/git_verify_%d" % OS.get_process_id())
	var lib := _base.path_join("lib")
	var source := _base.path_join("source")
	var work := _base.path_join("work")
	_repo(lib)
	_commit(lib, "a.txt", "1")
	if OS.get_cmdline_user_args().has("startup"):
		_commit(lib, "a.txt", "2")
		_verify_startup(lib)
		print("GMORN STARTUP TEST: PASS")
		quit(0)
		return
	_repo(source)
	_commit(source, "game.txt", "1")
	_commit(source, "other.txt", "1")
	_git(source, ["submodule", "add", "-q", lib, "addons/lib"])
	_git(source, ["commit", "-qm", "lib"])
	_git(source, ["branch", "release/x"])
	_git(_base, ["clone", "-q", "--recurse-submodules", source, work])
	assert(GIT.branches(work) == PackedStringArray(["main", "release/x"]), "リモートのブランチが並ばない: %s" % [GIT.branches(work)])
	assert(GIT.default_branch(work) == "main", "既定のブランチが違う")

	var result := GIT.update(work, "main")
	assert(result.ok and result.changed.is_empty() and result.message.contains("もう最新"), "変化が無いのに更新扱いにした: %s" % [result])

	# 本体とサブモジュールが進んだ。手元の変更は、確認を経るまで消さない。
	_commit(lib, "a.txt", "2")
	_git(source.path_join("addons/lib"), ["pull", "-q"])
	_git(source, ["add", "addons/lib"])
	_commit(source, "game.txt", "2")
	_commit(source, "新しい 素材.txt", "リモート")
	var sub := work.path_join("addons/lib")
	_write(work.path_join("other.txt"), "手元")
	_write(work.path_join("game.txt"), "手元")
	_git(work, ["add", "game.txt"])
	_write(sub.path_join("a.txt"), "手元")
	_write(work.path_join("新しい 素材.txt"), "手元")
	_write(work.path_join("memo.txt"), "手元")
	var before := _head(work)
	result = GIT.update(work, "main", PackedStringArray(), PackedStringArray(["x.tscn（未保存）"]))
	var expected := PackedStringArray(["addons/lib", "game.txt", "other.txt", "新しい 素材.txt", "x.tscn（未保存）"])
	assert(not result.ok and result.discard == expected, "破棄する変更の一覧が違う: %s" % [result])
	assert(GIT.update(work, "main", PackedStringArray(["game.txt", "other.txt"])).discard.size() == 4, "確認していない変更があるのに進めた")
	assert(_head(work) == before and _read(work, "other.txt") == "手元" and _read(work, "新しい 素材.txt") == "手元"
		and _read(sub, "a.txt") == "手元", "確認の前に手元の変更を消した")
	result = GIT.update(work, "main", expected, PackedStringArray(["x.tscn（未保存）"]))
	assert(result.ok and not result.changed.is_empty(), "破棄して最新にできない: %s" % [result])
	assert(_head(work) == _head(source) and _read(work, "game.txt") == "2" and _read(work, "other.txt") == "1"
		and _read(work, "新しい 素材.txt") == "リモート", "手元の変更が残った")
	assert(_read(sub, "a.txt") == "2", "サブモジュールが記録の版にならない")
	assert(_read(work, "memo.txt") == "手元", "取り込みに関係ない新しいファイルを消した")
	assert(GIT.update(work, "main").changed.is_empty(), "最新なのに開き直しが要ると答えた")

	# 新しいコミットが無くても、手元の変更は破棄できる。
	_write(work.path_join("other.txt"), "手元")
	result = GIT.update(work, "main", PackedStringArray(["other.txt"]))
	assert(result.ok and _read(work, "other.txt") == "1" and result.changed == PackedStringArray(["other.txt"]), "最新のときに変更を破棄できない")

	# サブモジュールのコミットは、ブランチに残らないなら置き去りにしない。
	_commit(sub, "mine.txt", "作業中")
	_git(sub, ["checkout", "-q", "--detach"])
	_commit(sub, "mine.txt", "迷子")
	var mine := _head(sub)
	_commit(source, "game.txt", "3")
	result = GIT.update(work, "main")
	assert(result.ok and _head(sub) == mine and result.message.contains("addons/lib"), "サブモジュールの迷子のコミットから離れた、または知らせない: %s" % [result])
	_git(sub, ["checkout", "-q", "-B", "work"])
	result = GIT.update(work, "main", PackedStringArray(["addons/lib"]))
	assert(result.ok and _read(sub, "a.txt") == "2" and _git(sub, ["rev-parse", "work"]) == mine, "サブモジュールを記録の版へ戻せない、またはコミットを失った: %s" % [result])

	# ほかのブランチへ切り替えて最新にする。
	_git(source, ["switch", "-q", "release/x"])
	_git(source, ["submodule", "update", "-q"])
	_commit(source, "game.txt", "x")
	result = GIT.update(work, "release/x")
	assert(result.ok and _git(work, ["branch", "--show-current"]) == "release/x" and _read(work, "game.txt") == "x", "選んだブランチの最新にならない: %s" % [result])

	# 別の作業フォルダ（worktree）で使用中のブランチは、変更を消す前に止める。
	var tree := _base.path_join("tree")
	_git(work, ["worktree", "add", "-q", tree, "main"])
	_write(work.path_join("other.txt"), "手元")
	before = _head(work)
	result = GIT.update(work, "main", PackedStringArray(["other.txt"]))
	assert(not result.ok and result.changed.is_empty() and _head(work) == before and _read(work, "other.txt") == "手元",
		"使用中で切り替えられないのに、手元の変更を消した: %s" % [result])
	assert(result.message.contains("別のフォルダで使用中") and result.message.contains("/tree\n") and not result.message.contains("fatal"),
		"使用中のフォルダが分からない: %s" % [result])
	DirAccess.rename_absolute(tree, tree + "_moved")
	result = GIT.update(work, "main", PackedStringArray(["other.txt"]))
	assert(not result.ok and result.message.contains("見つかりません") and _read(work, "other.txt") == "手元",
		"使用中のフォルダが無くなったと知らせない: %s" % [result])
	_git(work, ["worktree", "prune"])
	_git(work, ["checkout", "-q", "--", "other.txt"])

	# 枝分かれしたブランチへは切り替えもしない。
	_git(work, ["switch", "-q", "main"])
	_commit(work, "game.txt", "手元のコミット")
	_git(source, ["switch", "-q", "main"])
	_commit(source, "game.txt", "4")
	_git(work, ["switch", "-q", "release/x"])
	_write(work.path_join("other.txt"), "手元")
	before = _git(work, ["rev-parse", "main"])
	result = GIT.update(work, "main", PackedStringArray(["other.txt"]))
	assert(not result.ok and _git(work, ["branch", "--show-current"]) == "release/x" and _git(work, ["rev-parse", "main"]) == before
		and _read(work, "other.txt") == "手元",
		"枝分かれして取り込めないのに、手元のコミットか変更を動かした: %s" % [result])

	# どのブランチにも無いコミットを置き去りにしない。
	_git(work, ["checkout", "-q", "--", "other.txt"])
	_git(work, ["checkout", "-q", "--detach"])
	_commit(work, "game.txt", "迷子")
	before = _head(work)
	assert(not GIT.update(work, "release/x").ok and _head(work) == before, "ブランチに無いコミットから離れた")
	assert(not GIT.update(work, "nothing").ok, "無いブランチを成功扱いした")

	_verify_removed_submodules(lib, source)

	print("GMORN GIT TEST: PASS")
	quit(0)

## リモートで外されたサブモジュールは、フォルダも残さない。
func _verify_removed_submodules(lib: String, source: String) -> void:
	var tidy := _base.path_join("tidy")
	var addons := tidy.path_join("addons")
	var outer := _base.path_join("outer")
	_repo(outer)
	_commit(outer, "b.txt", "1")
	_git(outer, ["submodule", "add", "-q", lib, "inner"])
	_git(outer, ["commit", "-qm", "inner"])
	for name: String in ["old", "clean", "dirty", "lost", "holder", "vendor"]:
		_git(source, ["submodule", "add", "-q", lib, "addons/" + name])
	for name: String in ["nest", "nest_lost"]:
		_git(source, ["submodule", "add", "-q", outer, "addons/" + name])
	_git(source, ["commit", "-qm", "addons"])
	_git(_base, ["clone", "-q", "--recurse-submodules", source, tidy])

	# 似ているが、外されたサブモジュールではないもの。
	_git(addons, ["clone", "-q", lib, "mine"])
	_git(addons.path_join("lib"), ["worktree", "add", "-q", "../lib_tree"])
	DirAccess.make_dir_absolute(addons.path_join("plain"))
	_write(addons.path_join("plain/memo.txt"), "手元")

	# 前の版の最新化で残ったフォルダも、もう最新のときに消す。
	_git(source, ["rm", "-q", "addons/old"])
	_git(source, ["commit", "-qm", "old"])
	_git(tidy, ["pull", "-q"])
	assert(FileAccess.file_exists(addons.path_join("old/a.txt")), "前の版で残った形を作れていない")
	# 利用者は何も変えていないので、破棄の確認は出さない。
	var result := GIT.update(tidy, "main")
	assert(result.ok and not DirAccess.dir_exists_absolute(addons.path_join("old")) and result.changed == PackedStringArray(["addons/old"])
		and result.message.contains("消しました: addons/old"), "残っていたフォルダを消さない、または知らせない: %s" % [result])
	assert(GIT.update(tidy, "main").changed.is_empty(), "消した後も開き直しが要ると答えた")

	# 中の変更は確認してから消す。取り戻せないコミットと別のリポジトリは消さない。
	_write(addons.path_join("dirty/a.txt"), "手元")
	_write(addons.path_join("dirty/new.txt"), "手元")
	_write(addons.path_join("nest/inner/new.txt"), "手元")
	for path: String in ["lost", "nest_lost/inner"]:
		_git(addons.path_join(path), ["checkout", "-q", "--detach"])
		_commit(addons.path_join(path), "mine.txt", "迷子")
	_git(addons.path_join("holder"), ["clone", "-q", lib, "mine"])
	for name: String in ["clean", "dirty", "lost", "holder", "vendor", "nest", "nest_lost"]:
		_git(source, ["rm", "-q", "addons/" + name])
	DirAccess.make_dir_recursive_absolute(source.path_join("addons/vendor"))
	_commit(source, "addons/vendor/a.txt", "直接")
	result = GIT.update(tidy, "main")
	var asked: PackedStringArray = result.discard
	for path: String in ["addons/dirty/a.txt", "addons/dirty/new.txt", "addons/nest/inner/new.txt"]:
		assert(asked.has(path), "外されたサブモジュールの中の変更を確認しない: %s が無い %s" % [path, asked])
	assert(asked == PackedStringArray(["addons/dirty/a.txt", "addons/dirty/new.txt", "addons/nest/inner", "addons/nest/inner/new.txt"]),
		"手元の変更ではないものを破棄の一覧に混ぜた: %s" % [asked])
	assert(not result.ok and _read(addons, "dirty/new.txt") == "手元" and FileAccess.file_exists(addons.path_join("clean/a.txt")),
		"確認の前にフォルダを消した")
	result = GIT.update(tidy, "main", asked)
	assert(result.ok and _head(tidy) == _head(source), "サブモジュールが外された版を取り込めない: %s" % [result])
	for name: String in ["clean", "dirty", "nest"]:
		assert(not DirAccess.dir_exists_absolute(addons.path_join(name)), "外されたサブモジュールが残った: " + name)
	assert(_read(addons, "vendor/a.txt") == "直接", "サブモジュールの場所に入ったファイルを取り込めない")
	for path: String in ["lost/mine.txt", "nest_lost/inner/mine.txt", "holder/mine/a.txt"]:
		assert(FileAccess.file_exists(addons.path_join(path)), "取り戻せないものを消した: " + path)
	for name: String in ["lost", "nest_lost", "holder"]:
		assert(result.message.get_slice("残しました: ", 1).contains("addons/" + name), "残したことを知らせない: %s" % [result])
	for path: String in ["mine/a.txt", "lib_tree/a.txt", "plain/memo.txt", "lib/a.txt"]:
		assert(FileAccess.file_exists(addons.path_join(path)), "関係ないフォルダを消した: " + path)
	assert(GIT.update(tidy, "main").changed.is_empty(), "残したフォルダのせいで、毎回開き直しが要ると答えた")

	# 取り込みで外されるものも、中に変更が無ければ、別の版を開いていても確認しない。
	_git(source, ["submodule", "add", "-q", lib, "addons/moved"])
	_git(source, ["commit", "-qm", "moved"])
	_git(tidy, ["pull", "-q"])
	_git(tidy, ["submodule", "update", "-q", "--init", "addons/moved"])
	_git(addons.path_join("moved"), ["checkout", "-q", "--detach", "HEAD^"])
	_git(source, ["rm", "-q", "addons/moved"])
	_git(source, ["commit", "-qm", "unmoved"])
	result = GIT.update(tidy, "main")
	assert(result.ok and _head(tidy) == _head(source) and not DirAccess.dir_exists_absolute(addons.path_join("moved"))
		and result.message.contains("消しました: addons/moved"), "変更が無いのに、外されたサブモジュールの破棄を確認した: %s" % [result])

func _verify_startup(lib: String) -> void:
	var root := _base.path_join("startup")
	_repo(root)
	for path: String in ["old (lib)", "missing", "dirty", "ahead", "fork", "late", "gone", "unique", "local"]:
		_git(root, ["submodule", "add", "-q", lib, path])
	_git(root, ["commit", "-qm", "追加"])
	_git(root, ["rm", "--cached", "gone", "unique", "local"])
	_git(root, ["commit", "-qm", "登録を解除"])
	_git(root, ["clone", "-q", lib, "personal"])
	_git(root, ["submodule", "deinit", "--", "missing"])
	for path: String in ["old (lib)", "dirty", "fork", "late"]:
		_git(root.path_join(path), ["checkout", "-q", "--detach", "HEAD^"])
	_write(root.path_join("dirty/a.txt"), "編集中")
	_git(root.path_join("unique"), ["checkout", "-q", "--detach"])
	for path: String in ["unique", "local", "ahead", "fork"]:
		_commit(root.path_join(path), "mine.txt", "手元だけ")
	_git(root.path_join("fork"), ["branch", "side"])
	var found: Dictionary = GIT.inspect(root)
	assert(found.stale.keys() == ["gone"], "外されたもの以外か、手元だけのコミットを片付けようとした: %s" % [found])
	assert(found.behind.keys() == ["late", "missing", "old (lib)"], "古い・未取得だけを選べない: %s" % [found])
	assert(_read(root, "old (lib)/a.txt") == "1" and _read(root, "gone/a.txt") == "2", "確認前に片付けた")
	_write(root.path_join("late/new.txt"), "確認後")
	var errors: PackedStringArray = GIT.sync_confirmed(root, found)
	assert(errors.is_empty(), "片付けられない: %s" % [errors])
	assert(not DirAccess.dir_exists_absolute(root.path_join("gone")) and not DirAccess.dir_exists_absolute(root.path_join(".git/modules/gone")), "外れたフォルダか管理領域が残った")
	assert(_head(root.path_join("old (lib)")) == _head(lib) and _head(root.path_join("missing")) == _head(lib), "記録に合わせられない")
	assert(_read(root, "dirty/a.txt") == "編集中" and _read(root, "late/a.txt") == "1" and _read(root, "personal/a.txt") == "2", "作業中か個人のフォルダを動かした")
	for path: String in ["unique", "local", "ahead", "fork"]:
		assert(_read(root.path_join(path), "mine.txt") == "手元だけ", "手元のコミットを動かした: " + path)

func _repo(dir: String) -> void:
	DirAccess.make_dir_recursive_absolute(dir)
	_git(dir, ["init", "-q", "-b", "main"])

func _commit(dir: String, file: String, text: String) -> void:
	_write(dir.path_join(file), text)
	_git(dir, ["add", file])
	_git(dir, ["commit", "-qm", text])

func _head(dir: String) -> String:
	return _git(dir, ["rev-parse", "HEAD"])

func _read(dir: String, file: String) -> String:
	return FileAccess.get_file_as_string(dir.path_join(file))

func _write(path: String, text: String) -> void:
	var file := FileAccess.open(path, FileAccess.WRITE)
	file.store_string(text)
	file.close()

func _git(dir: String, args: Array) -> String:
	var output := []
	var code := OS.execute("git", PackedStringArray(["-C", dir, "-c", "user.name=test", "-c", "user.email=test@example.com"])
		+ PackedStringArray(args), output, true)
	assert(code == 0, "git %s に失敗: %s" % [" ".join(args), output])
	return String(output[0]).strip_edges()
