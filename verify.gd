extends SceneTree

## ［最新化］の取り込みを、使い捨てのgitリポジトリで見る。

const GIT := preload("res://addons/gmorn_git/gmorn_git.gd")

var _base := ""

func _initialize() -> void:
	call_deferred("_run")

func _run() -> void:
	# サブモジュールをローカルのパスから取るために要る。
	OS.set_environment("GIT_ALLOW_PROTOCOL", "file")
	_base = OS.get_temp_dir().path_join("gmorn_git_verify_%d" % Time.get_ticks_usec())
	var lib := _base.path_join("lib")
	var source := _base.path_join("source")
	var work := _base.path_join("work")
	_repo(lib)
	_commit(lib, "a.txt", "1")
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

	# 本体とサブモジュールが進み、ぶつからない手元の変更がある。
	_commit(lib, "a.txt", "2")
	_git(source.path_join("addons/lib"), ["pull", "-q"])
	_git(source, ["add", "addons/lib"])
	_commit(source, "game.txt", "2")
	_write(work.path_join("other.txt"), "手元")
	result = GIT.update(work, "main")
	assert(result.ok, result.message)
	assert(_read(work, "game.txt") == "2" and _head(work) == _head(source), "最新にならない")
	assert(_read(work, "addons/lib/a.txt") == "2", "サブモジュールが記録の版にならない")
	assert(_read(work, "other.txt") == "手元", "手元の変更を消した")
	assert(GIT.needs_restart(result.changed), "アドオンが変わったのに開き直しを勧めない")
	assert(not GIT.needs_restart(PackedStringArray(["scripts/a.gd"])) and GIT.needs_restart(PackedStringArray(["project.godot"])),
		"開き直しが要る変更の見分けが違う")

	# 手元の変更とぶつかる。
	_commit(source, "other.txt", "3")
	var before := _head(work)
	result = GIT.update(work, "main")
	assert(not result.ok and _head(work) == before and _read(work, "other.txt") == "手元", "ぶつかる手元の変更を上書きした")
	_git(work, ["checkout", "-q", "--", "other.txt"])

	# 作業中のサブモジュールは、親が進んでも触らない。
	var sub := work.path_join("addons/lib")
	_commit(sub, "mine.txt", "作業中")
	var mine := _head(sub)
	_commit(lib, "a.txt", "3")
	_git(source.path_join("addons/lib"), ["pull", "-q"])
	_git(source, ["add", "addons/lib"])
	_commit(source, "game.txt", "3")
	result = GIT.update(work, "main")
	assert(result.ok and _head(sub) == mine and result.message.contains("addons/lib"), "作業中のサブモジュールを動かした、または知らせない: %s" % [result])
	_git(sub, ["checkout", "-q", "--detach", "origin/main"])

	# ほかのブランチへ切り替えて最新にする。
	_git(source, ["switch", "-q", "release/x"])
	_git(source, ["submodule", "update", "-q"])
	_commit(source, "game.txt", "x")
	result = GIT.update(work, "release/x")
	assert(result.ok and _git(work, ["branch", "--show-current"]) == "release/x" and _read(work, "game.txt") == "x", "選んだブランチの最新にならない: %s" % [result])

	# 枝分かれしたブランチへは切り替えもしない。
	_git(work, ["switch", "-q", "main"])
	_commit(work, "game.txt", "手元のコミット")
	_git(source, ["switch", "-q", "main"])
	_commit(source, "game.txt", "4")
	_git(work, ["switch", "-q", "release/x"])
	before = _git(work, ["rev-parse", "main"])
	result = GIT.update(work, "main")
	assert(not result.ok and _git(work, ["branch", "--show-current"]) == "release/x" and _git(work, ["rev-parse", "main"]) == before,
		"枝分かれした手元のコミットを動かした: %s" % [result])

	# どのブランチにも無いコミットを置き去りにしない。
	_git(work, ["checkout", "-q", "--detach"])
	_commit(work, "game.txt", "迷子")
	before = _head(work)
	assert(not GIT.update(work, "release/x").ok and _head(work) == before, "ブランチに無いコミットから離れた")
	assert(not GIT.update(work, "nothing").ok, "無いブランチを成功扱いした")

	OS.move_to_trash(_base)
	print("GMORN GIT VERIFY: PASS")
	quit(0)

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
