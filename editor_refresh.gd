@tool
extends Node

const IMPORT_WHEN_UNFOCUSED_SETTING := \
	"interface/editor/behavior/import_resources_when_unfocused"
const SAVE_ON_FOCUS_LOSS_SETTING := \
	"interface/editor/behavior/save_on_focus_loss"

const REQUEST := "res://.godot/editor_refresh.request"
const RESULT := "res://.godot/editor_refresh.result"
const MENU := "外部変更を反映"

var _reload_queued := false
var _request_elapsed := 0.0
var refreshing := false
var git_busy := false
var automatic := false


# _enter_tree で止めても、_ready の直前に Godot が _process を有効にする。
func _ready() -> void:
	var interactive := DisplayServer.get_name() != "headless"
	set_process(interactive)
	if not interactive or not automatic:
		return
	var filesystem := EditorInterface.get_resource_filesystem()
	if not filesystem.resources_reload.is_connected(_on_resources_reload):
		filesystem.resources_reload.connect(_on_resources_reload)
	var settings := EditorInterface.get_editor_settings()
	if not bool(settings.get_setting(IMPORT_WHEN_UNFOCUSED_SETTING)):
		settings.set_setting(IMPORT_WHEN_UNFOCUSED_SETTING, true)
	if not bool(settings.get_setting(SAVE_ON_FOCUS_LOSS_SETTING)):
		settings.set_setting(SAVE_ON_FOCUS_LOSS_SETTING, true)


func _exit_tree() -> void:
	set_process(false)
	var filesystem := EditorInterface.get_resource_filesystem()
	if filesystem.resources_reload.is_connected(_on_resources_reload):
		filesystem.resources_reload.disconnect(_on_resources_reload)


func _on_resources_reload(paths: PackedStringArray) -> void:
	if _reload_queued or refreshing or git_busy:
		return
	var scene_changed := false
	for path in paths:
		if path.ends_with(".tscn"):
			scene_changed = true
			break
	if not scene_changed:
		return
	_reload_queued = true

func _process(delta: float) -> void:
	_request_elapsed += delta
	if _request_elapsed >= 0.5:
		_request_elapsed = 0.0
		poll_request()
	if _reload_queued and not git_busy and not refreshing:
		_reload_queued = false
		refresh("")

func poll_request() -> void:
	if refreshing or not FileAccess.file_exists(REQUEST):
		return
	var request_id := FileAccess.get_file_as_string(REQUEST).strip_edges()
	if DirAccess.remove_absolute(REQUEST) != OK:
		return
	refresh(request_id)

func refresh(request_id: String) -> void:
	if refreshing:
		return
	_reload_queued = false
	refreshing = true
	if _blocked(request_id):
		return
	if not request_id.is_empty():
		var filesystem := EditorInterface.get_resource_filesystem()
		while filesystem.is_scanning():
			await get_tree().process_frame
		filesystem.scan()
		while filesystem.is_scanning():
			await get_tree().process_frame
		if _blocked(request_id):
			return
	var scenes := EditorInterface.get_open_scenes()
	for path in scenes:
		# シーンだけを開き直すと継承元・instance・Themeの古いキャッシュが残る。
		if ResourceLoader.load(path, "PackedScene", ResourceLoader.CACHE_MODE_REPLACE_DEEP) == null:
			_finish(request_id, "failed", "シーンを読み込めません: " + path)
			return
		EditorInterface.reload_scene_from_path(path)
	_finish(request_id, "updated", "%d件のシーンを再読込しました。" % scenes.size())

func _blocked(request_id: String) -> bool:
	if git_busy:
		_finish(request_id, "blocked", "Gitの処理中です。完了後に再実行してください。")
		return true
	if EditorInterface.is_playing_scene():
		_finish(request_id, "blocked", "ゲーム実行中のため更新を保留しました。停止後に再実行してください。")
		return true
	var unsaved := EditorInterface.get_unsaved_scenes()
	if not unsaved.is_empty():
		_finish(request_id, "blocked", "未保存の編集を保持しました。保存内容を確認してから再実行してください: " + ", ".join(unsaved))
		return true
	return false

func _finish(request_id: String, status: String, message: String) -> void:
	# 自動反映の結果で外部ツール宛ての応答を上書きしない。
	if not request_id.is_empty():
		var error := _write_result(RESULT, request_id, status, message)
		if error != OK:
			push_warning("再読込の結果を書けません: %s" % error_string(error))
	print(("GMornGit 自動再読込: " if request_id.is_empty() else "Editor Refresh: ") + message)
	refreshing = false


static func _write_result(path: String, request_id: String, status: String, message: String) -> Error:
	var temporary := path + ".tmp"
	var file := FileAccess.open(temporary, FileAccess.WRITE)
	if file == null:
		return FileAccess.get_open_error()
	file.store_string(JSON.stringify({"id": request_id, "status": status, "message": message}))
	file.close()
	return DirAccess.rename_absolute(temporary, path)
