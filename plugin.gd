@tool
extends EditorPlugin

const GIT := preload("gmorn_git.gd")
const REFRESH := preload("editor_refresh.gd")
const SYNC_DIALOG := preload("submodule_sync_dialog.tscn")
const CHECK_ON_START := "gmorn_git/check_submodules_on_startup"
const AUTO_RELOAD := "gmorn_git/auto_reload_external_changes"
const TOOLBAR := preload("gmorn_git_toolbar.tscn")
const DISCARD_DIALOG := preload("gmorn_git_discard_dialog.tscn")
const ERROR_DIALOG := preload("gmorn_git_error_dialog.tscn")
const METADATA_SECTION := "gmorn_git"
const METADATA_BRANCH := "branch"
const METADATA_MESSAGE := "message"
const DISCARD_TEXT := "手元の変更を破棄します。元には戻せません。"
const RESTART_TEXT := "最新化している間に編集されたものがあります。破棄して開き直します。"
const LIST_LIMIT := 8
const PROMPT_ENV := "GIT_TERMINAL_PROMPT"

var _toolbar: Control
var _branch: OptionButton
var _pull: Button
var _thread: Thread
var _refresh := REFRESH.new()
var _previous_prompt: String
var _had_prompt: bool
var _confirmed := PackedStringArray()
var _dialogs: Array[AcceptDialog] = []
var _root := ProjectSettings.globalize_path("res://").trim_suffix("/")

func _enter_tree() -> void:
	for key: String in [CHECK_ON_START, AUTO_RELOAD]:
		if not ProjectSettings.has_setting(key):
			ProjectSettings.set_setting(key, false)
		ProjectSettings.set_initial_value(key, false)
		ProjectSettings.set_as_basic(key, true)
	get_undo_redo().history_changed.connect(_invalidate_approval)
	get_undo_redo().version_changed.connect(_invalidate_approval)
	_refresh.automatic = ProjectSettings.get_setting(AUTO_RELOAD, false)
	add_child(_refresh)
	add_tool_menu_item(REFRESH.MENU, _refresh.refresh.bind("menu"))
	_toolbar = TOOLBAR.instantiate()
	_branch = _toolbar.get_node("Row/Branch")
	_pull = _toolbar.get_node("Row/Pull")
	_pull.pressed.connect(func() -> void: _start())
	# 長い名前に合わせて広げると、ツールバーの場所を取りすぎる。
	_branch.custom_minimum_size.x *= EditorInterface.get_editor_scale()
	_branch.item_selected.connect(func(index: int) -> void:
		EditorInterface.get_editor_settings().set_project_metadata(METADATA_SECTION, METADATA_BRANCH, _branch.get_item_text(index))
		_show_full_name())
	add_control_to_container(CONTAINER_TOOLBAR, _toolbar)

func _ready() -> void:
	set_process(false)
	if DisplayServer.get_name() != "headless":
		_launch(_startup.bind(_root, ProjectSettings.get_setting(CHECK_ON_START, false)), false)
		_show_last_result.call_deferred()

## 開き直しで消える結果の知らせを、開いた後に出す。
func _show_last_result() -> void:
	var settings := EditorInterface.get_editor_settings()
	var message: String = settings.get_project_metadata(METADATA_SECTION, METADATA_MESSAGE, "")
	if message.is_empty():
		return
	settings.set_project_metadata(METADATA_SECTION, METADATA_MESSAGE, "")
	print("GMornGit: " + message)
	EditorInterface.get_editor_toaster().push_toast(message)

func _exit_tree() -> void:
	set_process(false)
	if _thread != null:
		_join()
	for dialog: AcceptDialog in _dialogs:
		if is_instance_valid(dialog):
			dialog.queue_free()
	_dialogs.clear()
	remove_tool_menu_item(REFRESH.MENU)
	remove_control_from_container(CONTAINER_TOOLBAR, _toolbar)
	_toolbar.queue_free()

func _launch(job: Callable, writing: bool) -> void:
	_refresh.git_busy = writing
	_set_busy(true)
	# 認証の入力待ちで終了時の合流が止まらないようにする。
	_had_prompt = OS.has_environment(PROMPT_ENV)
	_previous_prompt = OS.get_environment(PROMPT_ENV)
	OS.set_environment(PROMPT_ENV, "0")
	_thread = Thread.new()
	if _thread.start(job) != OK:
		_thread = null
		_restore_prompt()
		_unlock()
		_show_error("Gitの処理を開始できませんでした")
		return
	set_process(true)

func _restore_prompt() -> void:
	if _had_prompt:
		OS.set_environment(PROMPT_ENV, _previous_prompt)
	else:
		OS.unset_environment(PROMPT_ENV)

func _join() -> Dictionary:
	var result: Dictionary = _thread.wait_to_finish()
	_thread = null
	_restore_prompt()
	return result

func _process(_delta: float) -> void:
	if _thread == null or _thread.is_alive():
		return
	set_process(false)
	var result := _join()
	if result.has("branches"):
		_refresh_branches(result.branches, result.default_branch)
	if result.has("update"):
		_finish(result.update)
		return
	_unlock()
	if result.has("sync_errors"):
		EditorInterface.get_resource_filesystem().scan()
		if not result.sync_errors.is_empty():
			_show_error("\n".join(result.sync_errors))
	elif result.has("found"):
		_offer_sync(result.found)

static func _startup(root: String, check: bool) -> Dictionary:
	var result := {"branches": GIT.branches(root), "default_branch": GIT.default_branch(root)}
	if check:
		result.found = GIT.inspect(root)
	return result

static func _update(root: String, branch: String, confirmed: PackedStringArray, unsaved: PackedStringArray) -> Dictionary:
	var update := GIT.update(root, branch, confirmed, unsaved)
	var result := _startup(root, false)
	result.update = update
	return result

static func _sync(root: String, found: Dictionary) -> Dictionary:
	return {"sync_errors": GIT.sync_confirmed(root, found)}

func _offer_sync(found: Dictionary) -> void:
	var parts := PackedStringArray()
	if not found.stale.is_empty():
		parts.append("リポジトリから外れたサブモジュールの残り（ゴミ箱へ移す）:\n  " + "\n  ".join(found.stale.keys()))
	if not found.behind.is_empty():
		parts.append("記録より古い・未取得のサブモジュール（記録の版へ合わせる）:\n  " + "\n  ".join(found.behind.keys()))
	if parts.is_empty():
		return
	var dialog := _show_dialog(SYNC_DIALOG)
	dialog.get_node("Body").text = "\n\n".join(parts)
	dialog.confirmed.connect(func() -> void:
		if _can_write():
			_launch(_sync.bind(_root, found), true))

func _refresh_branches(names: PackedStringArray, fallback: String) -> void:
	var selected: String = EditorInterface.get_editor_settings().get_project_metadata(
		METADATA_SECTION, METADATA_BRANCH, fallback)
	# リモートから消えたブランチを黙って別のものへ替えると、意図しない版へ切り替わる。
	if not names.has(selected):
		names.append(selected)
	_branch.clear()
	for name: String in names:
		_branch.add_item(name)
		if name == selected:
			_branch.select(_branch.item_count - 1)
	_show_full_name()

func _show_full_name() -> void:
	_branch.tooltip_text = "取り込むブランチ: " + _branch.get_item_text(_branch.selected)

func _can_write() -> bool:
	if _thread != null or _refresh.git_busy:
		return false
	if _refresh.refreshing:
		_show_error("外部変更の反映が終わってから押してください")
		return false
	if EditorInterface.is_playing_scene():
		_show_error("ゲームを止めてから押してください")
		return false
	return true

func _unlock() -> void:
	_refresh.git_busy = false
	_set_busy(false)

func _start(confirmed := PackedStringArray()) -> void:
	if not _can_write():
		return
	_confirmed = confirmed
	if not confirmed.is_empty():
		for editor: ScriptEditorBase in EditorInterface.get_script_editor().get_open_script_editors():
			var text := editor.get_base_editor() as TextEdit
			if text != null and not text.text_changed.is_connected(_invalidate_approval):
				text.text_changed.connect(_invalidate_approval)
	_launch(_update.bind(_root, _branch.get_item_text(_branch.selected), confirmed, _unsaved_names()), true)

func _invalidate_approval() -> void:
	# 同じパスをさらに編集すると、名前だけでは確認時の内容と区別できない。
	_confirmed = PackedStringArray()

func _finish(result: Dictionary) -> void:
	if not result.discard.is_empty():
		_unlock()
		_confirm(DISCARD_TEXT, result.discard, _start.bind(result.discard))
		return
	if not result.ok:
		var dialog := _show_error(result.message)
		if result.changed.is_empty():
			_unlock()
		else:
			# 一部だけ取り込めた場合も、失敗の通知は破棄への同意にならない。
			# 隠している途中は元のダイアログがまだ親を占有している。
			dialog.visibility_changed.connect(_restart_after_error, CONNECT_ONE_SHOT | CONNECT_DEFERRED)
		return
	if result.changed.is_empty():
		_unlock()
		EditorInterface.get_editor_toaster().push_toast(result.message)
		return
	_check_restart(_confirmed, result.message)

func _restart_after_error() -> void:
	_check_restart(_confirmed, "")

static func _unconfirmed(names: PackedStringArray, confirmed: PackedStringArray) -> PackedStringArray:
	# 名前のないシーンは同じ表示名が複数並ぶ。
	var pending := names.duplicate()
	for name: String in confirmed:
		var index := pending.find(name)
		if index >= 0:
			pending.remove_at(index)
	return pending

func _check_restart(confirmed: PackedStringArray, message: String) -> void:
	if EditorInterface.is_playing_scene():
		_unlock()
		_show_error("ゲーム実行中のため開き直しを保留しました")
		return
	var added := _unconfirmed(_unsaved_names(), confirmed)
	if not added.is_empty():
		var dialog := _confirm(RESTART_TEXT, added, _check_restart.bind(confirmed + added, message))
		dialog.canceled.connect(_unlock)
		return
	if not message.is_empty():
		EditorInterface.get_editor_settings().set_project_metadata(METADATA_SECTION, METADATA_MESSAGE, message)
	_restart()

## 保存すると、メモリに残る古い内容で取り込んだファイルを上書きする。
## 未保存が残ったまま開き直すと、Godotが「保存しますか？」で止めるので、先に手放す。
func _restart() -> void:
	for path: String in EditorInterface.get_unsaved_scenes():
		if FileAccess.file_exists(path):
			EditorInterface.reload_scene_from_path(path)
		elif not path.is_empty():
			EditorInterface.open_scene_from_path(path)
			EditorInterface.close_scene()
	# 名前のないシーンはパスで選べないので、手前のタブから閉じていく。
	while EditorInterface.get_unsaved_scenes().has(""):
		if EditorInterface.close_scene() != OK:
			break
	for path: String in EditorInterface.get_script_editor().get_unsaved_files():
		EditorInterface.get_script_editor().close_file(path)
	EditorInterface.restart_editor.call_deferred(false)

func _unsaved_names() -> PackedStringArray:
	var names := PackedStringArray()
	for path: String in EditorInterface.get_unsaved_scenes() + EditorInterface.get_script_editor().get_unsaved_files():
		names.append((path.trim_prefix("res://") if not path.is_empty() else "名前のないシーン") + "（未保存）")
	return names

func _set_busy(busy: bool) -> void:
	_pull.disabled = busy
	_branch.disabled = busy
	_pull.text = "最新化中…" if busy and _refresh.git_busy else "最新化"

func _confirm(text: String, names: PackedStringArray, accepted: Callable) -> AcceptDialog:
	var body := text + "\n\n" + "\n".join(names.slice(0, LIST_LIMIT))
	if names.size() > LIST_LIMIT:
		body += "\nほか%d件" % (names.size() - LIST_LIMIT)
	var dialog := _show_dialog(DISCARD_DIALOG)
	dialog.dialog_text = body
	dialog.confirmed.connect(accepted)
	return dialog

func _show_error(message: String) -> AcceptDialog:
	var dialog := _show_dialog(ERROR_DIALOG)
	dialog.dialog_text = message
	return dialog

func _show_dialog(scene: PackedScene) -> AcceptDialog:
	var dialog: AcceptDialog = scene.instantiate()
	_dialogs.append(dialog)
	dialog.visible = false
	EditorInterface.get_base_control().add_child(dialog)
	dialog.popup_centered()
	dialog.visibility_changed.connect(func() -> void:
		if not dialog.visible:
			_dialogs.erase(dialog)
			dialog.queue_free())
	return dialog
