@tool
extends EditorPlugin

const GIT := preload("gmorn_git.gd")
const TOOLBAR := preload("gmorn_git_toolbar.tscn")
const RESTART_DIALOG := preload("gmorn_git_restart_dialog.tscn")
const ERROR_DIALOG := preload("gmorn_git_error_dialog.tscn")
const METADATA_SECTION := "gmorn_git"
const METADATA_BRANCH := "branch"
const PROMPT_ENV := "GIT_TERMINAL_PROMPT"

var _toolbar: Control
var _branch: OptionButton
var _pull: Button
var _thread: Thread
var _root := ProjectSettings.globalize_path("res://").trim_suffix("/")

func _enter_tree() -> void:
	_toolbar = TOOLBAR.instantiate()
	_branch = _toolbar.get_node("Row/Branch")
	_pull = _toolbar.get_node("Row/Pull")
	_pull.pressed.connect(_start)
	_branch.item_selected.connect(func(index: int) -> void:
		EditorInterface.get_editor_settings().set_project_metadata(METADATA_SECTION, METADATA_BRANCH, _branch.get_item_text(index)))
	add_control_to_container(CONTAINER_TOOLBAR, _toolbar)
	_refresh_branches()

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

func _start() -> void:
	if _thread != null:
		return
	if EditorInterface.is_playing_scene():
		_show_error("ゲームを止めてから押してください")
		return
	# 未保存のまま取り込むと、次の保存で取り込んだ中身を上書きする。
	var unsaved := EditorInterface.get_unsaved_scenes()
	if not unsaved.is_empty():
		_show_error("保存していないシーンがあります。保存してから押してください\n\n" + "\n".join(unsaved))
		return
	_set_busy(true)
	# 端末から開いたEditorで認証を聞かれると、見えない入力待ちで固まる。
	OS.set_environment(PROMPT_ENV, "0")
	_thread = Thread.new()
	_thread.start(_work.bind(_branch.get_item_text(_branch.selected)))

func _work(branch: String) -> void:
	_finish.call_deferred(GIT.update(_root, branch))

func _finish(result: Dictionary) -> void:
	if _thread == null:
		return
	_thread.wait_to_finish()
	_thread = null
	OS.unset_environment(PROMPT_ENV)
	_set_busy(false)
	_refresh_branches()
	EditorInterface.get_resource_filesystem().scan()
	if not result.ok:
		_show_error(result.message)
		return
	print("GMornGit: " + result.message)
	EditorInterface.get_editor_toaster().push_toast(result.message)
	if GIT.needs_restart(result.changed):
		var dialog := _show_dialog(RESTART_DIALOG)
		# 保存してから開き直すと、メモリに残る古い内容で取り込んだファイルを上書きする。
		dialog.confirmed.connect(func() -> void: EditorInterface.restart_editor(false))

func _set_busy(busy: bool) -> void:
	_pull.disabled = busy
	_branch.disabled = busy
	_pull.text = "最新化中…" if busy else "最新化"

func _show_error(message: String) -> void:
	_show_dialog(ERROR_DIALOG).dialog_text = message

func _show_dialog(scene: PackedScene) -> AcceptDialog:
	var dialog: AcceptDialog = scene.instantiate()
	dialog.visible = false
	dialog.visibility_changed.connect(func() -> void:
		if not dialog.visible:
			dialog.queue_free())
	EditorInterface.get_base_control().add_child(dialog)
	dialog.popup_centered()
	return dialog
