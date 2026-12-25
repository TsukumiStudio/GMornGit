@tool
extends EditorPlugin

const GIT := preload("gmorn_git.gd")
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
var _unsaved := PackedStringArray()
var _root := ProjectSettings.globalize_path("res://").trim_suffix("/")

func _enter_tree() -> void:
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
	_refresh_branches()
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
	if _thread != null:
		_thread.wait_to_finish()
		_thread = null
		OS.unset_environment(PROMPT_ENV)
	remove_control_from_container(CONTAINER_TOOLBAR, _toolbar)
	_toolbar.queue_free()

func _refresh_branches() -> void:
	var selected: String = EditorInterface.get_editor_settings().get_project_metadata(
		METADATA_SECTION, METADATA_BRANCH, GIT.default_branch(_root))
	var names := GIT.branches(_root)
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

func _start(confirmed := PackedStringArray()) -> void:
	if _thread != null:
		return
	if EditorInterface.is_playing_scene():
		_show_error("ゲームを止めてから押してください")
		return
	_set_busy(true)
	# 端末から開いたEditorで認証を聞かれると、見えない入力待ちで固まる。
	OS.set_environment(PROMPT_ENV, "0")
	_unsaved = _unsaved_names()
	_thread = Thread.new()
	_thread.start(_work.bind(_branch.get_item_text(_branch.selected), confirmed, _unsaved))

func _work(branch: String, confirmed: PackedStringArray, unsaved: PackedStringArray) -> void:
	_finish.call_deferred(GIT.update(_root, branch, confirmed, unsaved))

func _finish(result: Dictionary) -> void:
	if _thread == null:
		return
	_thread.wait_to_finish()
	_thread = null
	OS.unset_environment(PROMPT_ENV)
	_set_busy(false)
	_refresh_branches()
	if not result.discard.is_empty():
		_confirm(DISCARD_TEXT, result.discard, _start.bind(result.discard))
		return
	if not result.ok:
		var dialog := _show_error(result.message)
		if not result.changed.is_empty():
			dialog.visibility_changed.connect(_restart)
		return
	if result.changed.is_empty():
		EditorInterface.get_editor_toaster().push_toast(result.message)
		return
	EditorInterface.get_editor_settings().set_project_metadata(METADATA_SECTION, METADATA_MESSAGE, result.message)
	# 取り込んでいる間に編集されたものは、まだ破棄の返事をもらっていない。
	var added := PackedStringArray()
	for name: String in _unsaved_names():
		if not _unsaved.has(name):
			added.append(name)
	if added.is_empty():
		_restart()
	else:
		_confirm(RESTART_TEXT, added, _restart)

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
	_pull.text = "最新化中…" if busy else "最新化"

func _confirm(text: String, names: PackedStringArray, accepted: Callable) -> void:
	var body := text + "\n\n" + "\n".join(names.slice(0, LIST_LIMIT))
	if names.size() > LIST_LIMIT:
		body += "\nほか%d件" % (names.size() - LIST_LIMIT)
	var dialog := _show_dialog(DISCARD_DIALOG)
	dialog.dialog_text = body
	dialog.confirmed.connect(accepted)

func _show_error(message: String) -> AcceptDialog:
	var dialog := _show_dialog(ERROR_DIALOG)
	dialog.dialog_text = message
	return dialog

func _show_dialog(scene: PackedScene) -> AcceptDialog:
	var dialog: AcceptDialog = scene.instantiate()
	dialog.visible = false
	EditorInterface.get_base_control().add_child(dialog)
	dialog.popup_centered()
	dialog.visibility_changed.connect(func() -> void:
		if not dialog.visible:
			dialog.queue_free())
	return dialog
